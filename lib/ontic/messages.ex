defmodule Ontic.Messages do
  @moduledoc """
  Routes agent messages and replies through each recipient's session inbox.

  A message between the owner's own agents goes at once, in either domain, and
  one that crosses leaves a line in the ledger
  (ontic.domains.req.cross_domain_notice). A message that an older build held
  for the owner still goes on or stays, as they answer (`deliver_approved/1`).

  A recipient resolves as a session id, then a project thread's id
  (`Ontic.Threads`: its live session, else a start in that thread), then a
  worker's ticket, then an agent's slug, id or name, then a project's lead by
  the project's slug or its own title (`Ontic.Projects.Lead.called/1`). A name
  that finds two of these is refused with the ids the sender may see. A message
  sent here that names none of them then tries an open thread's stored title, in any
  case, among the threads the sender's domain sees (`status.threads` lists
  the same), and a name nothing visible matches answers one sentence
  whether or not a thread in the other domain bears it. A message from
  another machine resolves by no title but a lead's. A chat session of a
  project thread that ended continues in that thread, never in its PM's
  canonical chat. A message into a settled thread brings it back into the
  lists (`Ontic.Threads.message_in/1`).

  A recipient on another of the owner's machines is named `<machine>/<to>`
  (`peer/triage-pm`, `peer/<session id>`), and only so: a bare name
  always resolves here (ontic.tools.remote_messages). Such a message waits
  in `Ontic.Fleet.Outbox` until that machine takes it, and arrives there
  through `receive_remote/1` with the sender's machine and name. The
  other machine says when its recipient sits in the other domain, and the
  message goes again under that domain's key.
  """

  import Ecto.Query, only: [dynamic: 2, from: 2]
  require Logger

  alias Ontic.{
    Agents,
    Bw,
    Domains,
    Ledger,
    Pending,
    Repo,
    Runtime,
    Threads,
    Workers
  }

  alias Ontic.Agents.Icon
  alias Ontic.Agents.Agent
  alias Ontic.Agents.Presence
  alias Ontic.Agents.Rest
  alias Ontic.Domains.{Crossing, ProfileDomain}
  alias Ontic.Fleet.{Outbox, Served}
  alias Ontic.Helpers.Away
  alias Ontic.Holds.Hold
  alias Ontic.Messages.{Chief, Files, OneDomain, Relay, ToOperator}
  alias Ontic.Projects.{Lead, Project, Shared}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Onward, Thread}
  alias Ontic.Tools.Context
  alias Ontic.Workers.Mail

  @personal_project "a personal project"
  @loop_threshold 25
  # How alike a name has to be to be told as one that was meant.
  @alike 0.8
  @no_personal_files "A file from a personal chat does not go to an agent that works in work. Send text only."
  @ended_error {:error, "That session has ended and cannot take messages."}

  @doc """
  Resolves a recipient and delivers one peer message, with a copy of each file that
  `paths` names (ontic.tools.message_files).
  """
  def send(caller, to, text, via, paths \\ []) do
    with_files(caller, paths, &route(caller, to, text, via, true, &1))
  end

  defp with_files(caller, paths, send) do
    with {:ok, files} <- Files.keep(caller, paths),
         {:ok, answer} <- send.(files) do
      {:ok, if(note = Files.note(files), do: Map.put(answer, :files, note), else: answer)}
    end
  end

  @doc """
  Delivers the message a `:cross_domain` hold kept, once the owner allowed it:
  from the hold's sender session to its recipient, as `send/4` would with no
  notice, so the sender never sends it again.
  """
  @spec deliver_approved(Hold.t()) :: {:ok, map()} | {:error, :sender_ended | String.t()}
  def deliver_approved(%Hold{kind: :cross_domain, payload: payload} = hold) do
    case Repo.get(Session, payload["sender_session_id"]) do
      %Session{status: status} = sender when status != :ended ->
        deliver_approved_from(sender, payload)

      %Session{status: :ended, end_reason: reason} = sender
      when reason in [:idle, :host_restarted, :restarted, :quota] ->
        deliver_approved_from(sender, payload)

      _ ->
        withdraw_remote(hold, "The sending session ended.")
        {:error, :sender_ended}
    end
  end

  defp deliver_approved_from(sender, payload) do
    caller = Context.for_session(sender)

    case address(payload["to"]) do
      {:remote, instance, ref} ->
        approved_remote(caller, instance, ref, payload)

      _here ->
        route(caller, payload["to"], payload["text"], payload["via"], payload, [])
    end
  end

  @doc """
  The owner denied a cross-domain message. One to another machine waits
  parked in the outbox: it fails as denied and its body is cleared, so
  the thread reads Not delivered and the row stops counting toward the
  machine's 100.
  """
  @spec deny_remote(Hold.t()) :: :ok
  def deny_remote(%Hold{kind: :cross_domain, payload: payload}) do
    with {:remote, instance, ref} <- address(payload["to"]),
         %Outbox{} = row <-
           Outbox.parked(payload["sender_session_id"], instance, ref, payload) do
      Outbox.failed!(row, Outbox.denied())
    else
      _ -> :ok
    end
  end

  # The peer may have been removed since the hold opened. Match the stored
  # address and message ID without consulting the current peers.
  @doc false
  def withdraw_remote(
        %Hold{payload: %{"message_id" => id} = payload, session_id: sender},
        receipt
      )
      when is_binary(id) do
    with [instance, _] <- String.split(payload["to"], "/", parts: 2),
         %Outbox{sender_session_id: ^sender} = row <- Outbox.get(instance, id) do
      Outbox.failed!(row, receipt)
    end
  end

  def withdraw_remote(%Hold{payload: %{"message_id" => nil}}, _receipt), do: :ok
  def withdraw_remote(legacy, _receipt), do: deny_remote(legacy)

  # The message waits parked in the outbox; it goes on now in the domain
  # the owner allowed. One that expired meanwhile is queued again.
  defp approved_remote(caller, instance, ref, payload) do
    domain = if payload["target_domain"] == "work", do: :work, else: :personal

    case Outbox.parked(caller.session.id, instance, ref, payload) do
      %Outbox{} = row ->
        Outbox.switch!(row, domain)
        {:ok, %{message_id: row.message_id, delivery: "queued"}}

      nil ->
        send_remote(caller, instance, ref, payload["text"], payload["via"], [], domain)
    end
  end

  defp route(caller, to, text, via, notice?, files) do
    case address(to) do
      {:remote, instance, ref} -> send_remote(caller, instance, ref, text, via, files)
      {:here, to} -> route_here(caller, to, text, via, notice?, files)
    end
  end

  defp route_here(caller, to, text, via, notice?, files) do
    if is_binary(text) and String.trim(text) != "" do
      sender = caller.session.id

      result =
        :global.trans(
          {{__MODULE__, sender}, self()},
          fn ->
            with {:ok, requested, guessed} <- find(to, Context.read_scope(caller)),
                 nil <- moved(requested, to) do
              from = %{session_id: sender, via: via}

              authorize = fn target ->
                with :ok <- notice?(notice?, caller.session, target, via),
                     do: files_may_go(files, caller.session, target)
              end

              text = Files.with_paths(text, files)

              from
              |> deliver(requested, text, new_message_id(), titles(caller), caller, authorize)
              |> noted(guessed)
            else
              {:gone, machine, id} -> {:passed_on, go_on(caller, machine, id, text, via, files)}
              {:moving, machine} -> {:error, moving(machine)}
              {:error, _why} = error -> error
            end
          end,
          [node()],
          :infinity
        )

      case result do
        {:passed_on, answer} ->
          answer

        {:ok, answer} ->
          if id = answer.to.session do
            crossed(caller.session, Repo.get(Session, id), via)
            check_loop(caller, answer.to)
          end

          {:ok, answer}

        error ->
          error
      end
    else
      {:error, "text is required."}
    end
  end

  # Where a thread went that moved to another machine (ontic.runtime.session.req.wake_follows).
  # The owner can open the old copy again, and its own session id then still reaches it.
  defp moved(%Session{status: status, id: id}, id) when status != :ended, do: nil
  defp moved(%Session{kind: :chat, thread_id: id}, _to) when is_binary(id), do: place(id)
  defp moved({:start, _agent, id}, _to) when is_binary(id), do: place(id)
  defp moved(_here, _to), do: nil

  defp place(id), do: Onward.where({:thread, id})

  defp moving(machine), do: "That thread is moving to #{machine}. Send it again in a few minutes."

  defp go_on(caller, machine, id, text, via, files) do
    if machine?(machine),
      do: send_remote(caller, machine, id, text, via, files),
      else: {:error, "That thread moved to #{machine}, and this machine has no link to it."}
  end

  @doc "Queues a wake for a thread that moved to another machine (`Ontic.Threads.Onward`)."
  @spec pass_on(map()) :: {:ok, Outbox.t()} | {:error, String.t()}
  def pass_on(%{target_instance: machine} = attrs) do
    if machine?(machine),
      do: enqueue_remote(attrs),
      else: {:error, "This machine has no link to #{machine}."}
  end

  defp notice?(payload, _sender, target, _via) when is_map(payload) do
    cond do
      payload["target_project"] != personal_project(target) ->
        {:error, "The recipient changed projects. Send a new message."}

      payload["target_domain"] && payload["target_domain"] != to_string(target_domain(target)) ->
        {:error, "The recipient changed domains. Send a new message."}

      payload["target_agent_id"] && payload["target_agent_id"] != target_agent(target) ->
        {:error, "The receiving session ended. Send a new message."}

      true ->
        :ok
    end
  end

  defp notice?(true, _sender, _target, _via), do: :ok

  # Text may cross into work, a file of a personal chat never does.
  defp files_may_go([], _sender, _target), do: :ok

  defp files_may_go(_files, sender, target) do
    if personal?(sender) and not personal?(target),
      do: {:error, @no_personal_files},
      else: :ok
  end

  defp personal?(%Session{} = session),
    do:
      session_domain(session) == :personal or personal_project(session) != nil or
        personal_worker?(session)

  defp personal?(target),
    do:
      target_domain(target) == :personal or personal_project(target) != nil or
        personal_worker?(target)

  # The owner's own agents reach each other in either domain at once. A message
  # that crosses leaves one line in the ledger.
  defp crossed(%Session{} = sender, target, via) do
    from = session_domain(sender)
    into = target_domain(target)

    if from != into,
      do: log_cross_domain(sender, target_names(target, :owner).owner, via, from, into)

    :ok
  end

  defp log_cross_domain(%Session{} = sender, label, via, from, into) do
    :telemetry.execute(
      [:ontic, :autonomy, :cross_domain_allow],
      %{count: 1},
      %{
        session_id: sender.id,
        agent_id: sender.agent_id,
        via: via,
        from: from,
        into: into
      }
    )

    actor = {:agent, sender.agent_id, sender.id, 1}

    try do
      _ =
        Ledger.transact(
          actor,
          "Cross-domain #{via} (#{from} -> #{into}) to #{label}",
          fn _ -> {:ok, :ok} end,
          screen_reason: false
        )

      :ok
    rescue
      _ -> :ok
    end
  end

  @doc "The domain a session runs in: the one stored at launch, else the one it reads in."
  @spec session_domain(Session.t()) :: :work | :personal
  def session_domain(%Session{domain: domain}) when domain in [:work, :personal], do: domain
  def session_domain(%Session{} = session), do: Domains.reads(session)

  # A work profile can carry a personal project's data. A session keeps
  # that boundary even when its thread has since moved.
  @doc "The personal project a message crosses, including a live thread’s new home."
  def personal_project(%Session{} = row) do
    personal_id(row.project_id) || thread_project(row.thread_id)
  end

  def personal_project({at, worker}) when at in [:waits, :stopped],
    do: personal_id(worker.project_id)

  def personal_project({:start, agent, nil}), do: personal_id(agent.project_id)
  def personal_project({:start, _, thread_id}), do: thread_project(thread_id)

  defp thread_project(nil), do: nil

  defp thread_project(id) do
    thread = Threads.get(id)
    thread && personal_id(thread.project_id)
  end

  @doc false
  def personal_sender?(%Session{} = session), do: not is_nil(personal_project(session))

  defp personal_id(nil), do: nil

  defp personal_id(id) do
    if is_nil(Ontic.Projects.get(id, as: {:agent, :work})), do: id
  end

  defp target_domain(%Session{} = session), do: session_domain(session)

  defp target_domain({at, worker}) when at in [:waits, :stopped],
    do: worker_domain(worker) || :work

  defp target_domain({:start, agent, nil}) do
    version = Agents.current_version(agent)
    start_domain(agent.id, agent.project_id, version)
  end

  defp target_domain({:start, agent, thread_id}) do
    case Threads.get(thread_id) do
      %Thread{} = thread -> start_domain(thread.agent_id, thread.project_id, thread)
      nil -> target_domain({:start, agent, nil})
    end
  end

  defp start_domain(agent_id, project_id, %{harness: harness, profile: profile}) do
    Domains.reads(%{
      kind: :chat,
      agent_id: agent_id,
      project_id: project_id,
      harness: harness,
      profile: profile
    })
  end

  defp target_id(%Session{id: id}), do: id
  defp target_id({:start, _agent, _thread_id}), do: nil

  defp target_agent(%Session{agent_id: id}), do: id
  defp target_agent({at, _worker}) when at in [:waits, :stopped], do: nil
  defp target_agent({:start, %Agent{id: id}, _thread_id}), do: id

  defp sender_name(%Session{kind: :worker, ticket_ref: ref}) when is_binary(ref),
    do: "the #{ref} worker"

  defp sender_name(%Session{kind: :chat} = session), do: target_names(session, :owner).owner
  defp sender_name(%Session{agent_id: id}), do: agent_name(id)

  defp target_names(%Session{kind: :chat, thread_id: id, agent_id: agent_id}, domain),
    do: chat_names(id, agent_name(agent_id), domain)

  defp target_names({at, %{ticket_ref: ref}}, _domain) when at in [:waits, :stopped],
    do: %{owner: ref, sender: ref}

  defp target_names({:start, %Agent{name: name}, id}, domain), do: chat_names(id, name, domain)

  defp target_names(%Session{} = session, _domain) do
    name = sender_name(session)
    %{owner: name, sender: name}
  end

  # Permission to send a message does not grant access to the thread title.
  defp chat_names(id, fallback, scope) do
    thread = Threads.get(id)

    # System replies can wait in the inbox across a profile or thread domain change.
    sender =
      if scope == :hold,
        do: Inbox.shown_name(fallback),
        else: Inbox.chat_name(thread, fallback, scope)

    %{owner: Inbox.chat_name(thread, fallback, :owner), sender: sender}
  end

  defp agent_name(id) do
    case Agents.get(id) do
      %Agent{name: name} -> name
      _ -> "an agent"
    end
  end

  # What an agent writes to another one. A notice of Ontic's has a session too, and
  # nobody there asked anything.
  @asks ["messages.send", "messages.reply", "workers.message", "thread.open"]

  @doc """
  Answers the agent whose message this turn read: the one that started the turn or
  one that wrote while it ran. When several did, `to` names one of them, and without
  it the reply goes to the one that wrote last and the answer says so. A `to` that
  names none of them goes where `send/5` would take it.
  """
  @spec reply(Context.t(), String.t(), String.t() | nil, [String.t()]) ::
          {:ok, map()} | {:error, String.t()}
  def reply(caller, text, to \\ nil, paths \\ []) do
    senders =
      case Runtime.info(caller.session.id) do
        %{current_turn: %{} = turn} -> askers(turn, caller.session.id)
        _no_turn -> []
      end

    case {senders, to} do
      {[], nil} ->
        {:error, "This turn did not come from an agent. Use messages_send with a name."}

      {[sender], nil} ->
        reply_to(caller, sender, text, paths)

      {senders, nil} ->
        last = List.last(senders)

        caller
        |> reply_to(last, text, paths)
        |> noted(
          "Several agents wrote in this turn, so this went to the last one, #{last.name || "an agent"} (#{sender_address(last)})."
        )

      {senders, to} ->
        case Enum.find(senders, &(sender_address(&1) == to)) do
          nil -> send(caller, to, text, "messages.reply", paths)
          sender -> reply_to(caller, sender, text, paths)
        end
    end
  end

  # Says beside the answer why a message went where it went.
  defp noted({:ok, answer}, "" <> note),
    do: {:ok, Map.update(answer, :note, note, &(note <> " " <> &1))}

  defp noted(answer, _note), do: answer

  defp askers(turn, own) do
    read = Map.get(turn, :senders, [])

    case Enum.filter(read, &(&1.via in @asks and &1.session_id != own)) do
      [] -> Enum.take(read, 1)
      asked -> Enum.uniq_by(asked, &{&1.instance, &1.session_id})
    end
  end

  defp sender_address(%{instance: nil, session_id: id}), do: id
  defp sender_address(%{instance: instance, session_id: id}), do: "#{instance}/#{id}"

  defp reply_to(caller, %{instance: nil, session_id: id}, text, paths),
    do: send(caller, id, text, "messages.reply", paths)

  defp reply_to(caller, %{instance: instance, session_id: id}, text, paths) do
    with_files(
      caller,
      paths,
      &send_remote(caller, instance, id, text, "messages.reply", &1)
    )
  end

  ## Other machines (ontic.tools.remote_messages)

  @machine ~r/\A[a-z0-9][a-z0-9-]*\z/
  @remote_vias ["messages.send", "messages.reply"]
  @long Outbox.max_body()

  # `<machine>/<to>` names a recipient on another of the owner's machines when
  # this machine knows that machine: a peer in peers.json, or one that
  # reads this machine with its own key. Anything else, slashes included,
  # resolves here, and this machine's own name is stripped.
  defp address(to) when is_binary(to) do
    with [instance, ref] <- String.split(to, "/", parts: 2),
         true <- ref != "" and Regex.match?(@machine, instance) do
      cond do
        instance == Ontic.Instances.name() -> {:here, ref}
        machine?(instance) -> {:remote, instance, ref}
        true -> {:here, to}
      end
    else
      _ -> {:here, to}
    end
  end

  defp address(to), do: {:here, to}

  @doc "Whether this machine knows the machine `name`, so that a message can go there."
  @spec linked?(String.t()) :: boolean()
  def linked?(name), do: machine?(name)

  defp machine?(name) do
    peer? =
      case Ontic.Instances.read_peers() do
        {:ok, %{peers: peers}} -> Enum.any?(peers, &(&1.name == name))
        {:error, _why} -> false
      end

    peer? or File.exists?(Ontic.Fleet.Peer.key_path(name))
  end

  defp send_remote(caller, instance, ref, text, via, files, domain \\ nil)

  # The outbox takes no text this long, so it goes as a file. A file has rules of its own.
  defp send_remote(caller, instance, ref, text, via, files, domain)
       when is_binary(text) and byte_size(text) > @long do
    with {:ok, short, file} <- Files.long(caller.session, text, files) do
      case send_remote(caller, instance, ref, short, via, files ++ [file], domain) do
        {:ok, answer} ->
          {:ok,
           Map.update!(
             answer,
             :message,
             &"#{&1} It is long, so its text goes as a file. #{Files.note([file])}"
           )}

        {:error, why} ->
          {:error, "A message over 64 KiB goes as a file. #{why}"}
      end
    end
  end

  defp send_remote(caller, instance, ref, text, via, files, domain) do
    session = caller.session
    # Under a work key a personal file could reach a work agent there.
    domain =
      domain ||
        if(files != [] and personal?(session), do: :personal, else: target_domain(session))

    if is_binary(text) and String.trim(text) != "" do
      message_id = Map.get(caller, :message_id) || new_message_id()

      attrs = %{
        message_id: message_id,
        sender_session_id: session.id,
        sender_agent_id: session.agent_id,
        # Older releases send this value verbatim after a rollback.
        sender_name: Inbox.shown_name(caller.agent.name),
        sender_domain: domain,
        target_instance: instance,
        target_ref: ref,
        via: via,
        body: text,
        files: if(files != [], do: files)
      }

      with {:ok, _row} <- enqueue_remote(attrs) do
        {:ok,
         %{
           message_id: message_id,
           to: %{agent: ref, machine: instance},
           delivery: "queued",
           message:
             "It reaches #{ref} on #{instance} when that machine takes it, within 24 hours."
         }}
      end
    else
      {:error, "text is required."}
    end
  end

  @doc """
  Queues `text`, how the helper `session` ended, for the session `to` on the machine `instance`
  that asked it (`Ontic.Helpers.Guest`). The other machine takes a message `id` once.
  """
  @spec answer_asker(Session.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def answer_asker(%Session{} = session, instance, to, text, id) do
    caller = %{session: session, agent: Agents.get(session.agent_id), message_id: id}
    send_remote(caller, instance, to, text, "messages.send", [], session_domain(session))
  end

  defp enqueue_remote(attrs) do
    case Outbox.pull_policy(attrs.target_instance) do
      {:unavailable, []} ->
        {:error, "Ontic could not read a valid peers.json. Check the file and try again."}

      {:disabled, []} ->
        {:error, closed(attrs.target_instance)}

      {:configured, []} ->
        {:error,
         "This machine and #{attrs.target_instance} share no domain, so no message goes there."}

      {_mode, allowed} ->
        with {:ok, domain} <- OneDomain.leave(attrs, allowed),
             do: Outbox.enqueue(%{attrs | sender_domain: domain})
    end
  end

  # Why no message goes to `instance`, and what the sender can ask for.
  defp closed(instance) do
    owner = Ontic.Identity.display_name()

    # A second entry with the name is refused too, and the first one counts.
    why =
      with {:ok, %{peers: peers, refused: refused}} <- Ontic.Instances.read_peers(),
           false <- Enum.any?(peers, &(&1.name == instance)),
           {_name, why} <- List.keyfind(refused, instance, 0) do
        why
      else
        _switched_off -> nil
      end

    case why do
      why when is_binary(why) ->
        "The entry for #{instance} in this machine's peers.json #{why}, so the message was not sent. Ask #{owner} to correct the entry, then send it again."

      nil ->
        "This machine's connection to #{instance} is switched off, so the message was not sent. Ask #{owner} to switch it on in Settings, Instances, then send it again."
    end
  end

  @doc """
  Takes one message from an agent on another machine, here: from
  `POST /peer/v1/agent/messages/deliver`, or from what this machine's
  peer process pulled from that machine's outbox. `instance` and
  `domain` come from the verified key or channel, never from the message.
  `to` resolves here only. A message id already taken from that machine
  answers what it did the first time.

  Answers the session it reached and its name, `{:cross_domain, domain,
  target_name}` when the recipient sits in the other domain (the sender's
  machine sends it again under that domain), or why it was refused.
  """
  @spec receive_remote(map()) ::
          {:ok,
           %{session_id: String.t() | nil, target_name: String.t() | nil, delivery: String.t()}}
          | {:cross_domain, :work | :personal, String.t()}
          | {:error, String.t() | :moving}
  def receive_remote(%{via: "swarm", to: "swarm:" <> _, domain: domain} = message)
      when domain in [:work, :personal],
      do: Ontic.Swarms.Linked.received(message)

  # It comes under the link's domain, with nothing but its text and whose it is.
  def receive_remote(%{from_chief: true, instance: instance} = message) do
    with :ok <- Chief.takes(instance, message[:files]),
         do: message |> bare() |> Map.merge(%{by_chief: true, whose: Chief}) |> receive_remote()
  end

  # A personal agent's goes to the Operator here and to nobody else.
  def receive_remote(%{to_operator: true, instance: instance, to: to} = message) do
    with :ok <- ToOperator.takes(instance, message[:files]),
         {:ok, slug} <- operators(to),
         do: message |> bare() |> Map.merge(%{to: slug, whose: ToOperator}) |> receive_remote()
  end

  def receive_remote(%{instance: instance, domain: domain} = message)
      when domain in [:work, :personal] do
    whose = message[:whose]

    with {:ok, text} <- remote_text(message[:text]),
         {:ok, message_id} <- remote_id(message[:message_id]),
         {:ok, sid} <- remote_session(message[:sender_session_id]),
         {:ok, to} <- remote_to(message[:to]) do
      personal = if domain == :personal, do: message[:personal_sender_name]

      from = %{
        session_id: sid,
        via: if(message[:via] in @remote_vias, do: message[:via], else: "messages.send"),
        instance: instance,
        name: personal || message[:sender_name],
        # Older personal senders did not distinguish the two labels.
        work_sender_name: if(domain == :work or is_binary(personal), do: message[:sender_name])
      }

      text = if whose, do: whose.introduced(text, instance), else: text

      sender = %{
        instance: instance,
        session_id: sid,
        ref: text_or_nil(message[:sender_ref]),
        via: from.via
      }

      :global.trans(
        {{__MODULE__, :remote, instance, sid}, self()},
        fn ->
          case received(instance, sid, message_id, domain) do
            nil ->
              files? = message[:files] not in [nil, []]

              land = fn ->
                Files.land(instance, message_id, message[:files], {domain, sid})
              end

              answer =
                cond do
                  # It waits with its council, and the parent reads one message for all.
                  seat = Away.seated(instance, message_id, seat_text(text, land)) ->
                    with {:ok, row} <- seat,
                         do:
                           {:ok,
                            %{
                              session_id: row.parent_session_id,
                              target_name: "council",
                              delivery: "queued"
                            }}

                  chat = closed_chief(instance, domain, to) ->
                    chief? = message[:by_chief] == true
                    receive_for_chief(from, sender, chief?, chat, text, message_id, files?)

                  writer = closed_writer(instance, domain, to, sid) ->
                    receive_for_writer(from, writer, text, message_id, files?)

                  whose != nil ->
                    receive_new(from, domain, to, text, message_id, land, files?)

                  true ->
                    Relay.pass_on(sender, domain, to, text, message_id, land) ||
                      receive_new(from, domain, to, text, message_id, land, files?)
                end

              if done?(answer) do
                Files.landed(instance, message_id)
                Away.heard(instance, message_id)
              end

              answer

            answer ->
              {:ok, answer}
          end
        end,
        [node()],
        :infinity
      )
    end
  end

  defp seat_text(text, land),
    do: fn -> with({:ok, files} <- land.(), do: {:ok, Files.with_paths(text, files)}) end

  defp bare(message) do
    message
    |> Map.take([:instance, :message_id, :to, :text, :via, :sender_session_id, :sender_name])
    |> Map.put(:domain, :work)
  end

  # What `to` names, when that is the Operator here: its slug, or the session that got the first
  # message. An agent of the owner's own can stand under its slug.
  defp operators("" <> to) do
    to = if ToOperator.address?(to), do: Ontic.Operator.slug(), else: to

    with {:ok, target} <- exact(to),
         "" <> _ = id <- target_agent(at_last(target)),
         true <- Ontic.Operator.operator?(Agents.get(id)),
         do: {:ok, to},
         else: (_another -> {:error, nobody(to)})
  end

  defp operators(to), do: remote_to(to)

  # A refused message does not come again under its id, unless it goes to the other domain.
  defp done?({:ok, _taken}), do: true
  defp done?({:error, why}), do: is_binary(why)
  defp done?({:cross_domain, _domain, _name}), do: false

  defp text_or_nil(text), do: if(is_binary(text) and text != "", do: text)

  # A chat of the chief of staff here, when a link for work alone is closed to it. Another chief
  # of staff may write there, and an agent that it wrote to may answer.
  defp closed_chief(instance, :work, to) do
    with {_mode, [:work]} <- Outbox.pull_policy(instance),
         {:ok, chat} <- exact(Chief.slug(to)),
         true <- Chief.chat?(chat) and reach(at_last(chat), :work) == :closed do
      chat
    else
      _other -> nil
    end
  end

  defp closed_chief(_instance, _domain, _to), do: nil

  defp receive_for_chief(from, sender, chief?, chat, text, message_id, files?) do
    caller = remote_caller(from, :work, "The chief of staff")
    may_reach = &if(Chief.chat?(&1), do: :ok, else: {:error, Chief.no_answer()})

    with true <- chief? or Chief.answers?(sender, target_id(chat)),
         :ok <- takes_files(files?, "The chief of staff"),
         nil <- moved(chat, target_id(chat)),
         {:ok, answer} <- deliver(from, chat, text, message_id, :work, caller, may_reach) do
      check_remote_loop(answer.to, from)

      {:ok,
       %{
         session_id: answer.to.session,
         target_name: told_name(answer.to.agent, answer.to.session, from.instance),
         delivery: answer.delivery
       }}
    else
      {:error, _why} = error -> error
      _closed_or_moved -> {:error, Chief.no_answer()}
    end
  end

  # A session here that a link for work alone is closed to, and that wrote to the Operator there:
  # the one that got it may answer in it.
  defp closed_writer(instance, :work, to, sid) do
    with {_mode, [:work]} <- Outbox.pull_policy(instance),
         true <- ToOperator.wrote?(to, instance, sid),
         {:ok, %Session{} = writer} <- exact(to),
         :closed <- reach(at_last(writer), :work) do
      writer
    else
      _other -> nil
    end
  end

  defp closed_writer(_instance, _domain, _to, _sid), do: nil

  # The other machine hears the name that crossed with the message, and no reason with a title
  # or a ticket in it.
  defp receive_for_writer(from, writer, text, message_id, files?) do
    name = agent_name(writer.agent_id)
    caller = remote_caller(from, :personal, name)
    same = &if(target_agent(&1) == writer.agent_id, do: :ok, else: {:error, nobody(writer.id)})

    with :ok <- takes_files(files?, name),
         false <- ended_worker?(at_last(writer)),
         nil <- moved(writer, writer.id),
         {:ok, answer} <- deliver(from, writer, text, message_id, :work, caller, same) do
      check_remote_loop(answer.to, from)
      {:ok, %{session_id: answer.to.session, target_name: name, delivery: answer.delivery}}
    else
      {:error, why} when files? -> {:error, why}
      _closed_or_moved -> {:error, ToOperator.no_answer()}
    end
  end

  defp remote_caller(from, domain, to) do
    actor = {:remote_agent, from.instance, "agent", from.session_id, domain}
    %{actor: actor, scope: Bw.scope(actor), to: to}
  end

  defp receive_new(from, domain, to, text, message_id, land, files?) do
    caller = remote_caller(from, domain, to)
    may_reach = &may_reach(from.instance, domain, to, &1)

    with {:ok, requested} <- resolve_for(from.instance, domain, to, files?) do
      case moved(requested, to) do
        nil ->
          with {:ok, files} <- land.(),
               text = Files.with_paths(text, files),
               {:ok, answer} <-
                 deliver(from, requested, text, message_id, domain, caller, may_reach) do
            # One that waits for a session has no pair yet.
            if answer.to.session, do: check_remote_loop(answer.to, from)

            {:ok,
             %{
               session_id: answer.to.session,
               target_name: told_name(answer.to.agent, answer.to.session, from.instance),
               delivery: answer.delivery
             }}
          end

        place ->
          with :ok <- may_reach.(requested),
               do: follow(place, requested, from, text, message_id)
      end
    end
  end

  # Who got it, without the name of an agent whose own project that machine may not see. Its
  # thread is of a project there, so it goes by that.
  defp told_name(name, nil, _instance), do: name

  defp told_name(name, session_id, instance) do
    only = Served.only_domain(instance)
    session = only && Repo.get(Session, session_id)

    with %Session{agent_id: "" <> _ = agent, thread_id: "" <> _ = id} <- session,
         false <- Chief.chat?(session),
         true <- agent in Shared.unnamed(only, [agent]),
         %Thread{project_id: "" <> _ = project} = thread <- Threads.get(id),
         do: Threads.label(thread, Repo.get!(Project, project).name),
         else: (_named -> name)
  end

  # A link with one domain hears the same of nobody and of a closed one, and it hears it before
  # a file lands. What it does not see takes no name from what it does.
  defp resolve_for(instance, domain, to, files?) do
    with {:error, why} <- found_for(instance, domain, to, files?) do
      {:error, if(why == nobody(to), do: why <> nearest_for(instance, domain, to), else: why)}
    end
  end

  # The names that have every word of `to`, for a sender that may read the threads here. Only
  # those of a project it sees, so nothing tells of another. It has to send again: nothing is
  # guessed.
  defp nearest_for(instance, domain, to) do
    if Ontic.UUID.cast_text(to) == :error and Ontic.Instances.may_ask_here?(instance) do
      only = Served.only_domain(instance)
      shared = Shared.with_link(only)

      seen? = fn
        %{project: nil} -> false
        one when only != nil -> open?(one, only, shared)
        one -> domain == :personal or one.project.domain == :work
      end

      (chat_agents() ++ open_threads(true))
      |> Enum.filter(&(fits?(&1, to) and seen?.(&1)))
      |> Enum.map(&%{&1 | to: "#{Ontic.Instances.name()}/#{&1.to}"})
      |> nearest(to)
    else
      ""
    end
  end

  defp found_for(instance, domain, to, files?) do
    case Outbox.pull_policy(instance) do
      {:configured, [_only]} = policy ->
        with {:ok, requested} <- resolve_open(to, domain),
             target = at_last(requested),
             :ok <- in_reach(policy, domain, to, target),
             :ok <- takes_files(files? and reach(target, domain) == :opened, to),
             do: {:ok, requested}

      {:configured, []} ->
        {:error, nobody(to)}

      _both_or_unlisted ->
        resolve(to, {:linked, domain})
    end
  end

  defp resolve_open(to, domain) do
    with {:ok, target} = found <- exact(to),
         true <- reach(at_last(target), domain) != :closed do
      found
    else
      _none_or_closed ->
        shared = Shared.with_link(domain)

        case candidates(to, &open?(&1, domain, shared)) do
          {[], _closed} -> {:error, nobody(to)}
          {seen, _closed} -> seen |> Enum.map(&%{&1 | words: &1.place || &1.words}) |> only(to)
        end
    end
  end

  # An agent of the link's domain can lead a closed project, whose name then finds nobody.
  defp open?(candidate, domain, shared) do
    project = candidate.project

    with true <-
           project == nil or project.domain == domain or
             Shared.open?(shared, :project, project.id),
         {:ok, target} <- target(candidate),
         do: reach(at_last(target), domain) != :closed,
         else: (_closed -> false)
  end

  @doc """
  The leads here that an agent of `domain` on the machine `instance` may write to, for one that
  may not read the threads here: each project's slug, and the lead's name and id.
  """
  @spec leads_for(String.t(), domain :: :work | :personal) :: [
          %{project: String.t(), name: String.t(), to: String.t()}
        ]
  def leads_for(instance, domain) do
    only = Served.only_domain(instance)
    shared = Shared.with_link(only)

    for project <- Ontic.Projects.list(as: :owner),
        chat = Lead.chat(project),
        candidate = lead_candidate({project, chat}),
        if(only, do: open?(candidate, only, shared), else: project.domain == domain),
        do: %{project: project.slug, name: heard(chat, project, only), to: chat.slug}
  end

  # A lead thread with no title goes by its agent, whose name a link with one domain may not hear.
  defp heard(%{target: {:thread, id}}, project, only) when only != nil,
    do: id |> Threads.get() |> Threads.label(project.name)

  defp heard(chat, _project, _only), do: chat.name

  @doc "The Operator's slug when a message over a link for `only` gets to it, else nil. A link for both gets to it."
  @spec operator_for(:work | :personal | nil) :: String.t() | nil
  def operator_for(only) do
    with "" <> _ = slug <- Ontic.Operator.handle(),
         true <- only == nil or reaches?(slug, only),
         do: slug,
         else: (_closed -> nil)
  end

  defp reaches?(slug, only) do
    with {:ok, target} <- exact(slug), do: reach(at_last(target), only) == :own
  end

  @doc "Whether a message of `session` to the Operator there may leave over a link for `allowed`."
  @spec to_operator?(Session.t(), [:work | :personal]) :: boolean()
  def to_operator?(%Session{} = session, [only]) do
    message = %{via: "messages.send", target_ref: Ontic.Operator.slug()}

    OneDomain.reach(session, session_domain(session), only) != :closed or
      Chief.writes?(session, message, only) or ToOperator.writes?(session, message, only)
  end

  def to_operator?(%Session{}, allowed), do: allowed != []

  defp at_last(requested), do: requested |> waiting() |> effective_target()

  defp takes_files(false, _to), do: :ok

  defp takes_files(true, to),
    do: {:error, "#{to} takes no files over this link. Send text only."}

  defp reach(target, domain), do: OneDomain.reach(target, target_domain(target), domain)

  defp nobody(to), do: "No agent or session goes by #{to}."

  # The sender's machine tries again by itself.
  defp follow({:moving, _machine}, _requested, _from, _text, _id), do: {:error, :moving}

  # A wake of Ontic's own goes on under its id. An agent is told where to write.
  defp follow(place, requested, _from, text, "msg-wake-" <> _ = id) do
    thread =
      case requested do
        %Session{thread_id: id} -> id
        {:start, _agent, id} -> id
      end

    with :ok <- Onward.pass_on(place, {:thread, thread}, text, %{via: "watches"}, id),
         do: {:ok, %{session_id: nil, target_name: nil, delivery: "queued"}}
  end

  defp follow({:gone, machine, to}, _requested, from, _text, _id),
    do: {:error, went(from.instance, machine, to)}

  # The sender's machine may be the one it went to.
  defp went(machine, machine, id), do: "That thread moved to your machine. Write to #{id}."
  defp went(_from, machine, id), do: "That thread moved to #{machine}. Write to #{machine}/#{id}."

  # Resolve replacements without waking them. A moved thread keeps its key
  # even when a different agent takes it over.
  defp effective_target(%Session{kind: :chat, status: :ended} = row) do
    case live_chat(row) do
      nil -> resume_target(row)
      current -> wake_target(current)
    end
  end

  defp effective_target(%Session{kind: :worker, status: :ended, ticket_ref: ref} = row)
       when is_binary(ref) do
    case live_worker(ref) do
      nil -> worker_target(row)
      current -> wake_target(current)
    end
  end

  defp effective_target(target), do: wake_target(target)

  defp wake_target(%Session{kind: :chat, status: status} = row)
       when status in [:idle, :starting], do: resume_target(row)

  defp wake_target(%Session{kind: :worker, status: status} = row)
       when status in [:idle, :starting], do: worker_target(row)

  defp wake_target(target), do: target

  defp worker_target(row) do
    case Runtime.message_resume_domain(row, Agents.get(row.agent_id), nil) do
      nil -> row
      domain -> %{row | domain: domain}
    end
  end

  # A retry with the fresh chat's key must not be rejected against the old row.
  defp resume_target(row) do
    thread = Threads.get(row.thread_id)
    {:start, agent, _} = fresh = fresh_target(row, thread)

    case Runtime.message_resume_domain(row, agent, thread) do
      nil -> fresh
      domain -> %{row | domain: domain}
    end
  end

  defp live_chat(%Session{} = row), do: live_chat(chat_key(row))

  defp live_chat(address) do
    case Runtime.lookup(address) do
      nil ->
        key =
          case address do
            {:thread, id} -> dynamic([s], s.thread_id == ^id)
            {:chat, id} -> dynamic([s], s.agent_id == ^id and is_nil(s.thread_id))
          end

        Repo.one(
          from s in Session,
            where: s.kind == :chat and s.status != :ended,
            where: ^key,
            order_by: [desc: s.inserted_at],
            limit: 1
        )

      id ->
        Repo.get!(Session, id)
    end
  end

  defp live_worker(ref) do
    case Runtime.lookup({:worker, ref}) do
      nil -> Workers.live_session(ref)
      id -> Repo.get!(Session, id)
    end
  end

  defp fresh_target(row), do: fresh_target(row, Threads.get(row.thread_id))

  defp fresh_target(row, thread) do
    agent_id = if thread, do: thread.agent_id, else: row.agent_id
    {:start, Agents.get(agent_id), row.thread_id}
  end

  defp may_reach(instance, domain, to, target) do
    with :ok <- in_reach(Outbox.pull_policy(instance), domain, to, target),
         do: may_wake(instance, target)
  end

  # A link with one domain says nothing of the other one, not even that somebody is there.
  defp in_reach({:configured, [domain]}, domain, to, target) do
    case reach(target, domain) do
      :own -> :ok
      :opened -> if ended_worker?(target), do: not_started(to), else: :ok
      :closed -> {:error, nobody(to)}
    end
  end

  defp in_reach({:configured, []}, _domain, to, _target), do: {:error, nobody(to)}
  defp in_reach(_both_or_unlisted, domain, _to, target), do: same_domain(domain, target)

  defp ended_worker?(target),
    do: match?(%Session{kind: :worker, status: :ended}, target) or match?({:stopped, _}, target)

  # The owner opened the project to messages, not to starts.
  defp not_started(to),
    do: {:error, "#{to} is not running, and a message over this link does not start it."}

  # A message that wakes an ended worker sets it to work again, so it needs what a start
  # needs, unless that machine started it itself. A chat may be woken.
  defp may_wake(instance, %Session{kind: :worker, status: :ended, ticket_ref: ref}) do
    if Ontic.Instances.may_start_here?(instance) or Workers.started_from?(ref, instance),
      do: :ok,
      else: {:error, Ontic.Instances.refusal(instance, :wake)}
  end

  defp may_wake(_instance, _target), do: :ok

  defp same_domain(domain, target) do
    if personal_project(target) != nil or personal_worker?(target) do
      if domain == :personal, do: :ok, else: {:cross_domain, :personal, @personal_project}
    else
      case target_domain(target) do
        ^domain -> :ok
        other -> {:cross_domain, other, target_names(target, domain).sender}
      end
    end
  end

  @doc "Whether a message's target is a worker on a personal repo or project, whatever login it ran on."
  def personal_worker?({at, worker}) when at in [:waits, :stopped],
    do: worker_domain(worker) == :personal

  def personal_worker?(%Session{kind: :worker, ticket_ref: ref}) when is_binary(ref) do
    worker = Workers.get(ref)
    worker != nil and worker_domain(worker) == :personal
  end

  def personal_worker?(_target), do: false

  # The row an earlier delivery of this message id wrote, a command's
  # included.
  defp received(instance, sid, message_id, domain) do
    ids = [message_id, "command-peer:" <> sid <> ":" <> message_id]

    case Repo.one(
           from r in Inbox.Row,
             join: s in Session,
             on: s.id == r.session_id,
             where: r.sender_instance == ^instance and r.message_id in ^ids,
             limit: 1,
             select: s
         ) do
      %Session{} = session ->
        %{
          session_id: session.id,
          target_name: session |> receipt_name(domain) |> told_name(session.id, instance),
          delivery: "duplicate"
        }

      nil ->
        if Mail.kept?(instance, message_id),
          do: %{session_id: nil, target_name: nil, delivery: "duplicate"}
    end
  end

  defp remote_text(text) when is_binary(text) do
    cond do
      String.trim(text) == "" -> {:error, "text is required."}
      byte_size(text) > Outbox.max_body() -> {:error, "That message is over 64 KiB."}
      true -> {:ok, text}
    end
  end

  defp remote_text(_text), do: {:error, "text is required."}

  defp remote_id("msg-" <> _ = id) when byte_size(id) <= 64, do: {:ok, id}
  defp remote_id(_id), do: {:error, "message_id is required."}

  defp remote_session(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, "sender_session_id is not a session id."}
    end
  end

  defp remote_session(_id), do: {:error, "sender_session_id is required."}

  # A recipient on the machine that took the message is named bare, or
  # with this machine's own name in front.
  defp remote_to(to) when is_binary(to) and to != "" do
    case String.split(to, "/", parts: 2) do
      [instance, ref] when ref != "" ->
        if instance == Ontic.Instances.name(), do: {:ok, ref}, else: {:ok, to}

      _bare ->
        {:ok, to}
    end
  end

  defp remote_to(_to), do: {:error, "to is required."}

  @doc """
  The other machine took an outbox row: it reached `session_id` there, named
  `target_name`. A row that crossed domains leaves one line in the ledger, and
  the name of what it reached stays out of a work session's row.
  """
  @spec remote_delivered(Outbox.t(), String.t() | nil, String.t() | nil) :: :ok
  def remote_delivered(row, session_id, target_name) do
    sender = Repo.get(Session, row.sender_session_id)
    from = sender && session_domain(sender)
    into = row.sender_domain
    name = if from == :work and into == :personal, do: nil, else: target_name

    if Outbox.delivered!(row, session_id, name) and from not in [nil, into],
      do: log_cross_domain(sender, remote_label(row), row.via, from, into)

    :ok
  end

  defp remote_label(row), do: "#{row.target_ref} on #{row.target_instance}"

  @doc """
  The other machine says an outbox row's recipient sits in `domain`, not
  the row's. When that machine takes no `domain` messages from here
  (`allowed`), it fails and wakes the sender with the name the sender typed,
  never the one the other machine gave. When the row already came under `domain`, sending it again
  changes nothing: it fails once and wakes the sender. An older release answers so
  for a personal project. Else the row goes again under `domain` now (`:again`).
  """
  @spec remote_cross_domain(Outbox.t(), :work | :personal, String.t() | nil, [atom()]) ::
          :again | :failed
  def remote_cross_domain(row, domain, _target_name, allowed) do
    cond do
      # It stays in the domain it came with (ontic.tools.passed_on).
      row.origin_instance != nil ->
        Outbox.failed!(row, "It is in the #{domain} domain there.", notify: true)

        :failed

      # A swarm has one domain, so its messages never go under the other one.
      row.via == "swarm" ->
        Outbox.failed!(
          row,
          "This machine shares nothing of that swarm with #{row.target_instance}."
        )

        :failed

      row.files != nil and domain == :work ->
        Outbox.failed!(row, @no_personal_files, notify: true)
        :failed

      domain not in allowed ->
        Outbox.failed!(
          row,
          "#{remote_label(row)} is in the #{domain} domain, which this machine does not share with #{row.target_instance}.",
          notify: true
        )

        :failed

      domain == row.sender_domain ->
        Outbox.failed!(
          row,
          "#{row.target_instance} refused it as a #{domain} message too. An older Ontic there takes no message for a personal project. Update #{row.target_instance}, then send it again.",
          notify: true
        )

        :failed

      true ->
        again(row, domain, allowed)
    end
  end

  # The owner can have narrowed the link since the row was written.
  defp again(row, domain, allowed) do
    case OneDomain.leave(row, allowed) do
      {:ok, _domain} ->
        Outbox.switch!(row, domain)
        :again

      {:error, why} ->
        Outbox.failed!(row, why, notify: true)
        :failed
    end
  end

  # One loop breaker for a pair across two machines: the messages the
  # other machine's session sent this one, and the ones this session sent
  # back, in the last 10 minutes.
  defp check_remote_loop(recipient, from) do
    local = recipient.session
    key = local <> ":" <> from.instance <> "/" <> from.session_id

    :global.trans(
      {{__MODULE__, :breaker, key}, self()},
      fn ->
        cutoff = DateTime.add(DateTime.utc_now(), -10, :minute)

        inbound =
          Repo.aggregate(
            from(r in Inbox.Row,
              where:
                r.by == :peer and r.inserted_at >= ^cutoff and r.session_id == ^local and
                  r.sender_instance == ^from.instance and r.sender_session_id == ^from.session_id
            ),
            :count
          )

        outbound =
          Repo.aggregate(
            from(o in Outbox,
              where:
                o.inserted_at >= ^cutoff and o.sender_session_id == ^local and
                  o.target_instance == ^from.instance and o.target_session_id == ^from.session_id
            ),
            :count
          )

        count = inbound + outbound

        if count >= @loop_threshold and Pending.open_for(:message_loop, "pair", key) == [] do
          actor = {:system, :runtime}
          them = "#{Inbox.shown_name(from.name)} on #{from.instance}"

          Ledger.transact(actor, "Agents exchanged messages", fn _change ->
            {:ok,
             Pending.open!(actor, %{
               kind: :message_loop,
               summary: "#{count} messages in 10 minutes between #{recipient.agent} and #{them}.",
               refs: %{
                 "pair" => key,
                 "session_a" => local,
                 "session_b" => from.session_id,
                 "instance_b" => from.instance
               }
             })}
          end)
        end
      end,
      [node()],
      :infinity
    )
  rescue
    error ->
      Logger.warning(
        "Could not open the agent message loop item: " <> Exception.format_banner(:error, error)
      )
  end

  # A session id, then a project thread's id, then a worker's ticket, then
  # an agent, then a project's lead. A message from another machine
  # (`{:linked, domain}`) stops there; one sent here goes on to the titles of
  # the threads its sender sees, `:work` ones only or `:all`.
  defp resolve(to, titles) when is_binary(to) do
    with {:ok, target} <- exact(to) || by_name(to, titles), do: at_work(target)
  end

  defp resolve(_to, _titles), do: {:error, "to is required."}

  # A chief of staff that rests reads nothing. Who writes to it hears where the other one is.
  defp at_work(target) do
    agent =
      case target do
        %Session{kind: :chat, agent_id: id} -> Agents.get(id)
        {:start, %Agent{} = agent, _thread_id} -> agent
        _other -> nil
      end

    if Rest.machine(agent), do: {:error, Rest.answer(agent)}, else: {:ok, target}
  end

  # As `resolve/2` for a sender here, and then a name that nearly fits, with a line
  # that says whom it found (ontic.tools.near_names).
  defp find(to, scope) do
    with {:error, :no_one} <- resolve(to, scope),
         {:ok, target, one} <- near(to, scope) do
      {:ok, target, "No one goes by #{to}, so this went to #{one.words} (#{one.to})."}
    else
      {:ok, target} -> {:ok, target, nil}
      {:error, _why} = error -> error
    end
  end

  # What an id, a ticket or an agent's slug names, or nil.
  defp exact(to) do
    case session_id(to) || thread_session(to) || worker_session(to) do
      nil -> with(%Agent{} = agent <- Agents.get(to), do: agent_session(agent))
      {:error, _why} = error -> error
      target -> {:ok, target}
    end
  end

  defp titles(caller), do: if(Context.work?(caller), do: :work, else: :all)

  defp session_id(to) do
    case Ontic.UUID.cast_text(to) do
      {:ok, id} -> Repo.get(Session, id)
      :error -> nil
    end
  end

  # A project thread's live session, else a start in that thread, which
  # resumes its newest session.
  defp thread_session(to) do
    with %Thread{id: id, agent_id: agent_id} <- Threads.get(to),
         %Agent{} = agent <- Agents.get(agent_id) do
      live_chat({:thread, id}) || {:start, agent, id}
    end
  end

  defp worker_session(ref) do
    Workers.live_session(ref) ||
      Repo.one(
        from s in Session,
          where: s.kind == :worker and s.ticket_ref == ^ref,
          order_by: [desc: s.inserted_at],
          limit: 1
      ) || worker_without_session(Workers.get(ref))
  end

  defp worker_without_session(nil), do: nil
  defp worker_without_session(%{stopped_at: nil} = worker), do: if_starting(worker)
  defp worker_without_session(worker), do: if_starting(worker) || {:stopped, worker}

  defp if_starting(worker), do: if(Mail.starting?(worker.ticket_ref), do: {:waits, worker})

  # The session of an earlier run is not the worker that is being set up.
  defp waiting(%Session{kind: :worker, ticket_ref: ref} = row) when is_binary(ref),
    do: (Mail.starting?(ref) && {:waits, Workers.get(ref)}) || row

  defp waiting(target), do: target

  defp by_name(to, titles) do
    case {candidates(to, &(&1.kind == :agent or seen?(&1, titles))), titles} do
      # The other machine sends it again under the domain it is in.
      {{[], [one]}, {:linked, _domain}} -> only([one], to)
      {{[], [_ | _]}, {:linked, _domain}} -> {:error, "Several go by #{to}. Name one by its id."}
      {{[], []}, {:linked, _domain}} -> {:error, nobody(to)}
      {{[], _hidden}, _here} -> by_title(to, titles)
      {{seen, _hidden}, _titles} -> only(seen, to)
    end
  end

  # Whom a name finds that the sender sees, each once: agents, the leads of projects, and beside
  # a lead the open threads with the same title, since the sender may mean one of those. A lead
  # that is not seen changes nothing in that, and is given apart.
  defp candidates(to, seen?) do
    agents = for agent <- named(to), do: candidate(agent)
    leads = for lead <- Lead.called(to), do: lead_candidate(lead)
    {leads, hidden} = Enum.split_with(leads, seen?)
    threads = if leads == [], do: [], else: titled(to)
    seen = Enum.filter(agents, seen?) ++ leads ++ Enum.filter(threads, seen?)

    {Enum.uniq_by(seen, & &1.id), Enum.uniq_by(hidden, & &1.id)}
  end

  defp candidate(agent),
    do: %{
      kind: :agent,
      id: agent.id,
      to: agent.slug,
      words: agent.name,
      place: nil,
      project: nil,
      domain: nil
    }

  defp lead_candidate({project, %{target: {kind, id}} = chat}) do
    agent = Agents.get(chat.agent_id)

    %{
      kind: if(kind == :agent, do: :lead, else: :thread),
      id: id,
      to: chat.slug,
      words: with_agent(agent.name, project),
      # What a link with one domain hears, which may not know the agent.
      place: "PM of #{project.slug}",
      project: project,
      domain: project.domain
    }
  end

  defp target(%{kind: :thread, id: id}) do
    case thread_session(id) do
      nil -> {:error, :gone}
      target -> {:ok, target}
    end
  end

  defp target(%{id: id}), do: id |> Agents.get() |> agent_session()

  defp only([one], to) do
    with {:error, :gone} <- target(one), do: {:error, nobody(to)}
  end

  defp only(several, to) do
    if Enum.all?(several, &(&1.kind == :agent)) do
      names = Enum.map_join(several, ", ", & &1.to)
      {:error, "Several agents go by #{to}: #{names}. Name one by its slug."}
    else
      ids = Enum.map_join(several, "; ", &"#{&1.to} (#{&1.words})")
      {:error, "Several go by #{to}: #{ids}. Pass one of these ids."}
    end
  end

  defp with_agent(agent, project), do: agent <> if(project, do: " in #{project.slug}", else: "")

  defp named(to) do
    name = String.downcase(to)
    Enum.filter(Agents.list(), &(String.downcase(&1.name) == name))
  end

  # The threads and leads a sender sees by name, as `Ontic.Tools.Status` lists them.
  defp seen?(%{domain: :work}, _titles), do: true
  defp seen?(_personal, {:linked, mine}), do: mine == :personal
  defp seen?(_personal, {:agent, :personal}), do: true

  defp seen?(%{project: %{id: id}}, {:agent, :work, id}),
    do: Domains.shared_project_id(:work, id) == id

  defp seen?(_personal, _titles), do: false

  # An open thread whose stored title is `to`, in any case, among those the
  # sender's domain sees: a project thread by its project's domain, a
  # standalone one by its profile's (`Ontic.Tools.Status` lists threads by
  # the same rule). An untitled thread never matches, and nothing visible
  # answers the same sentence whether or not a hidden thread bears the
  # title, so the answer tells nothing about the other domain.
  defp by_title(to, titles) do
    case Enum.filter(titled(to), &seen?(&1, titles)) do
      [] ->
        {:error, :no_one}

      [thread] ->
        with {:error, :gone} <- target(thread), do: {:error, :no_one}

      many ->
        threads = Enum.map_join(many, "; ", &"#{&1.to} with #{&1.words}")

        {:error,
         "Several threads are titled #{to}: #{threads}. Pass a thread id from status.threads."}
    end
  end

  defp titled(to) do
    wanted = String.downcase(String.trim(to))
    open_threads(dynamic([t], fragment("lower(trim(?))", t.title) == ^wanted))
  end

  defp open_threads(which) do
    rows =
      Repo.all(
        from t in Thread,
          join: a in Agent,
          on: a.id == t.agent_id,
          left_join: p in Project,
          on: p.id == t.project_id,
          left_join: d in ProfileDomain,
          on: d.harness == t.harness and d.profile == t.profile,
          where: is_nil(t.archived_at),
          where: ^which,
          order_by: [asc: t.inserted_at],
          select: {t.id, t.title, a.name, p, d.domain}
      )

    for {id, title, agent, project, login} <- rows do
      %{
        kind: :thread,
        id: id,
        to: id,
        title: title,
        words: with_agent(agent, project),
        place: if(project, do: "in #{project.slug}", else: "in no project"),
        project: project,
        domain: if(project, do: project.domain, else: login || :work)
      }
    end
  end

  # What the sender sees that has the words of `to` in its name, or an id that starts
  # with it. Only one goes: two are listed, and so are the names most like `to`.
  defp near(to, titles) do
    known = Enum.filter(chat_agents() ++ open_threads(true), &seen?(&1, titles))

    case Enum.filter(known, &fits?(&1, to)) do
      [one] ->
        case target(one) do
          {:ok, target} -> {:ok, target, %{one | words: one.title || one.words}}
          _gone -> {:error, no_one(to)}
        end

      [] ->
        {:error, no_one(to) <> nearest(Enum.filter(known, &(alike(&1, to) >= @alike)), to)}

      several ->
        {:error, no_one(to) <> nearest(several, to)}
    end
  end

  defp chat_agents do
    for %Agent{kind: :chat} = agent <- Agents.list() do
      project = agent.project_id && Repo.get(Project, agent.project_id)
      domain = if project, do: project.domain, else: :work
      %{candidate(agent) | project: project, domain: domain} |> Map.put(:title, agent.name)
    end
  end

  defp fits?(one, to) do
    asked = words(to)

    (String.length(to) >= 8 and String.starts_with?(one.id, String.downcase(to))) or
      (String.length(Enum.join(asked)) >= 4 and
         (asked -- words(one.title) == [] or asked -- words(one.to) == []))
  end

  defp words(nil), do: []

  defp words(text),
    do: text |> String.downcase() |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true) |> Enum.uniq()

  defp alike(one, to) do
    [one.title, one.to]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&String.jaro_distance(String.downcase(&1), String.downcase(to)))
    |> Enum.max()
  end

  defp nearest([], _to), do: ""

  defp nearest(some, to) do
    names =
      some
      |> Enum.sort_by(&alike(&1, to), :desc)
      |> Enum.take(5)
      |> Enum.map_join("; ", &"#{&1.title || &1.words} (#{&1.to})")

    " Nearest: #{names}."
  end

  defp no_one(to) do
    with [machine, ref] when ref != "" <- String.split(to, "/", parts: 2),
         true <- Regex.match?(@machine, machine) do
      no_name(to) <> " This machine also has no link to a machine named #{machine}."
    else
      _name -> no_name(to)
    end
  end

  defp no_name(to),
    do:
      "No visible agent, thread, or session goes by #{to}. Call status.threads to search visible threads, or ask #{Ontic.Identity.display_name()} for the thread id if it lives in the other domain."

  # A chat agent with no live session starts one only after the notice.
  defp agent_session(%Agent{kind: :chat, id: agent_id} = agent) do
    {:ok, live_chat({:chat, agent_id}) || {:start, agent, nil}}
  end

  # The seeded helper has a template definition, but no worker ticket.
  defp agent_session(%Agent{slug: "helper", name: name}), do: task_only(name)

  defp agent_session(%Agent{slug: "project-manager", name: name}),
    do: {:error, "#{name} is a template. Name a project's PM instead."}

  defp agent_session(%Agent{kind: :worker_template, name: name}),
    do: {:error, "#{name} is a template. Name the worker's ticket."}

  defp agent_session(%Agent{kind: :system, name: name}), do: task_only(name)
  defp agent_session({:error, _} = error), do: error

  # A thread found by its title: its live session, or a start in it.
  defp agent_session(%Session{} = row), do: {:ok, row}
  defp agent_session({:start, _agent, _thread_id} = start), do: {:ok, start}

  defp task_only(name),
    do: {:error, "#{name} runs only inside a task. Name its session id."}

  defp other_session(id, id), do: {:error, "That is this session."}
  defp other_session(_sender, _recipient), do: :ok

  defp open({:start, %Agent{id: agent_id} = agent, thread_id}) do
    case Runtime.start_session(agent_id, kind: :chat, thread_id: thread_id) do
      {:ok, id} -> {:ok, Repo.get!(Session, id)}
      {:error, reason} -> chat_error(agent, reason)
    end
  end

  defp open(%Session{} = session), do: {:ok, session}

  defp new_message_id, do: "msg-" <> Ecto.UUID.generate(version: 7, precision: :monotonic)

  defp receipt_name(%Session{kind: :chat} = session, domain),
    do: target_names(session, domain).sender

  defp receipt_name(session, _domain), do: agent_name(session.agent_id)

  defp deliver(from, requested, text, message_id, domain, caller, authorize) do
    case waiting(requested) do
      {:waits, worker} = target ->
        with :ok <- authorize.(target) do
          keep(worker, from, text, message_id, "not running yet and gets it after its brief")
        end

      # It never had a session. Who may not see it hears nothing of a stop.
      {:stopped, %{ticket_ref: ref} = worker} = target ->
        with :ok <- visible(ref, worker, caller), :ok <- authorize.(target), do: stopped(ref)

      requested ->
        deliver_now(from, requested, text, message_id, domain, caller, authorize)
    end
  end

  defp keep(worker, from, text, message_id, why) do
    ref = worker.ticket_ref
    :ok = Mail.keep(ref, text, from, message_id)

    {:ok,
     %{
       message_id: message_id,
       to: %{agent: ref, session: nil},
       delivery: "waits",
       note: "#{ref} is #{why}."
     }}
  end

  defp deliver_now(from, requested, text, message_id, domain, caller, authorize) do
    target = effective_target(requested)

    with :ok <- other_session(from.session_id, target_id(target)),
         :ok <- reachable(target, caller),
         :ok <- authorize.(target),
         nil <- without_place(target, from, text, message_id),
         {:ok, row} <- open(target),
         {:ok, id, route} <- destination(row, authorize),
         :ok <- other_session(from.session_id, id),
         recipient = Repo.get!(Session, id),
         :ok <- authorize.(recipient) do
      name = receipt_name(recipient, domain)
      original = target_id(requested) || row.id
      route = if original == row.id, do: route, else: "another session"
      {body, note} = delivery_text(route, text, original, id, name)

      case Runtime.send_peer(id, body, from, message_id: message_id, report_delivery: true) do
        {:ok, state} ->
          :ok = Threads.message_in(recipient.thread_id)

          answer = %{
            message_id: message_id,
            to: %{agent: name, session: id},
            delivery: route || delivery(state)
          }

          {:ok, if(note, do: Map.put(answer, :note, note), else: answer)}

        {:error, :not_live} ->
          {:error, "#{name}'s session just ended. Send the message again."}

        {:error, reason} ->
          {:error, "Could not deliver to #{name}: #{reason_text(reason)}."}
      end
    end
  end

  # Waking an ended worker takes a place, as starting one does. A message never
  # passes an earlier one that waits.
  defp without_place(%Session{kind: :worker, ticket_ref: ref} = row, from, text, id)
       when is_binary(ref) do
    worker = Workers.get(ref)

    cond do
      worker == nil ->
        nil

      row.status == :ended and Mail.no_place?(ref) ->
        keep(worker, from, text, id, "not running and gets it when a worker place is free")

      Mail.waiting?(ref) ->
        keep(
          worker,
          from,
          text,
          id,
          "about to read an earlier message and gets this one after it"
        )

      true ->
        nil
    end
  end

  defp without_place(_target, _from, _text, _id), do: nil

  defp stopped(ref) do
    {:error,
     "#{ref} was stopped, so your message does not start it again. Ask the agent that started it or the PM (lead) of its project."}
  end

  # A stop holds against other agents (ontic.workers.stop_holds). Who started the
  # worker and the lead of its project may still wake it.
  defp may_wake?(%{stopped_at: nil}, _caller), do: true

  # Stopped before its session began. An earlier run's session is not this worker.
  defp may_wake?(%{status: status}, _caller) when status != :started, do: false

  defp may_wake?(worker, %{session: %Session{} = session}) do
    starter = worker.started_by_session_id && Repo.get(Session, worker.started_by_session_id)
    project = worker.project_id && Repo.get(Project, worker.project_id)

    cond do
      starter != nil and same_chat?(starter, session) -> true
      session.kind != :chat or project == nil -> false
      true -> project.lead_agent_id == session.agent_id
    end
  end

  defp may_wake?(worker, %{actor: {:remote_agent, peer, _agent, id, _domain}}),
    do: match?(%{"peer" => ^peer, "session_id" => ^id}, worker.started_by_remote)

  defp same_chat?(%Session{id: id}, %Session{id: id}), do: true

  # A worker that resumed has a new session.
  defp same_chat?(%Session{kind: :worker, ticket_ref: ref}, %Session{
         kind: :worker,
         ticket_ref: ref
       })
       when is_binary(ref),
       do: true

  defp same_chat?(%Session{kind: :chat} = a, %Session{kind: :chat} = b),
    do: chat_key(a) == chat_key(b)

  defp same_chat?(_a, _b), do: false

  # An ended worker resumes for a message only where the caller may reach
  # it: a ticket's board in its scope, and for a worker with no board (an
  # ad-hoc brief) its project's or repo's domain, so a work session never
  # wakes a personal worker. Waking it
  # is a start, so it is cautioned as one.
  defp reachable(%Session{kind: :worker, status: :ended, ticket_ref: ref}, caller) do
    worker = Workers.get(ref)

    with :ok <- visible(ref, worker, caller),
         do: if(worker == nil or may_wake?(worker, caller), do: :ok, else: stopped(ref))
  end

  defp reachable(_target, _caller), do: :ok

  defp visible(ref, worker, caller) do
    scope = Context.read_scope(caller)

    ticket =
      case worker do
        %{board: board} when is_binary(board) ->
          case Bw.allow_path(board, scope) do
            :ok -> {:ticket, Bw.show(caller.actor, board, ref, scope: scope, links: false)}
            _other_domain -> crossing(caller)
          end

        %{board: nil} = worker ->
          if not worker_visible?(worker, scope),
            do: crossing(caller),
            else: :unknown

        _missing ->
          :unknown
      end

    case ticket do
      {:error, reason} ->
        {:error, reason}

      {:ticket, {:ok, %{"status" => "closed"}}} ->
        {:error, "#{ref} is closed, so its worker does not start again."}

      _ ->
        :ok
    end
  end

  # Waking an ended worker starts it, so it is cautioned as any start is. A
  # caller on another machine came with a work key, and to that key a personal
  # worker is missing, as in `workers.status`. The answer names only what it asked for.
  defp crossing(%{session: session}) do
    with :ok <- Crossing.check(session, :personal, "That worker is personal"),
         do: :unknown
  end

  defp crossing(%{to: to}), do: {:error, "#{to} has no worker."}

  defp delivery(:started), do: "started a turn"
  defp delivery(:queued), do: "queued"

  # Resume can fail after the initial check. Authorize the fallback before
  # starting a fresh chat or waking a replacement that won a race.
  defp destination(row, authorize) do
    with {:redirect, replacement} <- destination(row),
         target = wake_target(replacement),
         :ok <- authorize.(target),
         {:ok, current} <- open(target) do
      case target do
        %Session{status: status} when status in [:idle, :starting] ->
          with {:ok, id, _} <- destination(current, authorize), do: {:ok, id, "another session"}

        _ ->
          {:ok, current.id, "another session"}
      end
    end
  end

  defp destination(%Session{status: status} = row) when status in [:idle, :starting],
    do: wake(row)

  defp destination(%Session{status: status, id: id}) when status != :ended,
    do: {:ok, id, nil}

  defp destination(%Session{kind: kind} = row) when kind in [:chat, :worker, :helper],
    do: resume(row)

  defp destination(%Session{}), do: @ended_error

  defp worker_visible?(worker, {:agent, :work, id}),
    do: worker.project_id == id or worker_domain(worker) == :work

  defp worker_visible?(worker, scope),
    do: scope != {:agent, :work} or worker_domain(worker) == :work

  defp worker_domain(%{project_id: id}) when is_binary(id),
    do: Repo.one(from p in Ontic.Projects.Project, where: p.id == ^id, select: p.domain)

  defp worker_domain(%{domain: domain}), do: domain

  defp resume(row) do
    case Runtime.resume_for_message(row) do
      {:ok, id} -> {:ok, id, "resumed"}
      {:error, :live} -> another_live(row)
      {:error, reason} -> resume_error(row, reason)
    end
  end

  defp another_live(%Session{kind: :chat} = row),
    do: {:redirect, live_chat(row) || fresh_target(row)}

  defp another_live(%Session{kind: :worker, ticket_ref: ref} = row) do
    case live_worker(ref) do
      nil -> resume_error(row, :not_live)
      current -> {:redirect, current}
    end
  end

  # A helper keeps one id: a racing resume left it live under its own key.
  defp another_live(%Session{kind: :helper, id: id} = row) do
    case Runtime.lookup({:session, id}) do
      nil -> resume_error(row, :not_live)
      _live -> {:ok, id, "resumed"}
    end
  end

  defp wake(%Session{id: id} = row) do
    case Runtime.wake_for_message(row) do
      :unchanged -> {:ok, id, nil}
      {:ok, ^id} -> {:ok, id, "resumed"}
      {:ok, other} -> {:ok, other, "another session"}
      {:error, reason} -> resume_error(row, reason)
    end
  end

  defp resume_error(%Session{kind: :chat} = row, _reason), do: {:redirect, fresh_target(row)}

  defp resume_error(%Session{kind: :worker, ticket_ref: ref}, reason),
    do: {:error, "#{ref}'s worker could not resume: #{reason_text(reason)}."}

  defp resume_error(%Session{}, _reason), do: @ended_error

  defp chat_key(%Session{thread_id: id}) when is_binary(id), do: {:thread, id}
  defp chat_key(%Session{agent_id: id}), do: {:chat, id}

  defp chat_error(agent, reason),
    do: {:error, "#{agent.name}'s chat could not start: #{reason_text(reason)}."}

  defp reason_text({:refused, reason}) when is_binary(reason),
    do: String.trim_trailing(reason, ".")

  defp reason_text(:not_resumable), do: "its earlier conversation is unavailable"
  defp reason_text(:not_live), do: "its current session ended"
  defp reason_text(:archived), do: "its thread is archived"

  defp reason_text(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ")

  defp reason_text(_reason), do: "the harness did not start"

  defp delivery_text("another session", text, old, id, agent) do
    body =
      if Inbox.command?(text),
        do: text,
        else:
          "Your earlier session #{old} has ended, so this message came to this session.\n" <> text

    {body, "#{old} has ended, so this went to #{agent}'s session #{id}."}
  end

  defp delivery_text(_route, text, _old, _id, _agent), do: {text, nil}

  defp check_loop(caller, recipient) do
    [{a, a_name}, {b, b_name}] =
      Enum.sort([{caller.session.id, caller.agent.name}, {recipient.session, recipient.agent}])

    key = a <> ":" <> b

    :global.trans(
      {{__MODULE__, :breaker, key}, self()},
      fn ->
        cutoff = DateTime.add(DateTime.utc_now(), -10, :minute)

        count =
          Repo.aggregate(
            from(r in Inbox.Row,
              where:
                r.by == :peer and r.inserted_at >= ^cutoff and
                  ((r.session_id == ^a and r.sender_session_id == ^b) or
                     (r.session_id == ^b and r.sender_session_id == ^a))
            ),
            :count
          )

        if count >= @loop_threshold and Pending.open_for(:message_loop, "pair", key) == [] do
          actor = {:system, :runtime}

          Ledger.transact(actor, "Agents exchanged messages", fn _change ->
            {:ok,
             Pending.open!(actor, %{
               kind: :message_loop,
               summary: "#{count} messages in 10 minutes between #{a_name} and #{b_name}.",
               refs: %{"pair" => key, "session_a" => a, "session_b" => b}
             })}
          end)
        end
      end,
      [node()],
      :infinity
    )
  rescue
    error ->
      Logger.warning(
        "Could not open the agent message loop item: " <> Exception.format_banner(:error, error)
      )
  end

  @doc """
  The messages a session sent, oldest first, with the recipient's name:
  the inbox rows here and the outbox rows for other machines, which also
  carry the machine and where the message stands.
  """
  def sent(session_id), do: sent_rows([session_id], true, :all)

  @doc "Sent deliveries for calls with known ids and turns that need order matching."
  def sent(session_ids, ids, turns, focus \\ :all) do
    ids = Enum.uniq(ids)
    commands = for sid <- session_ids, id <- ids, do: "command-peer:" <> sid <> ":" <> id
    condition = dynamic([r], r.message_id in ^(ids ++ commands))

    condition =
      Enum.reduce(turns, condition, fn turn, condition ->
        bound =
          dynamic(
            [r],
            r.sender_session_id == ^turn.session_id and r.inserted_at >= ^turn.started_at
          )

        bound =
          if turn.ended_at,
            do: dynamic([r], ^bound and r.inserted_at <= ^turn.ended_at),
            else: bound

        dynamic([r], ^condition or ^bound)
      end)

    if ids == [] and turns == [], do: [], else: sent_rows(session_ids, condition, focus)
  end

  defp sent_rows(session_ids, condition, focus) do
    (local_sent(session_ids, condition, focus) ++ remote_sent(session_ids, condition))
    |> Enum.sort_by(& &1.inserted_at, DateTime)
    |> Inbox.break_inserted_at_ties()
  end

  defp remote_sent(session_ids, condition) do
    now = DateTime.utc_now()

    Repo.all(
      from o in Outbox,
        where: o.sender_session_id in ^session_ids,
        where: ^condition,
        order_by: [asc: o.inserted_at]
    )
    |> Enum.map(fn row ->
      %{
        id: row.id,
        session_id: row.target_session_id,
        sender_session_id: row.sender_session_id,
        agent: row.target_name || row.target_ref,
        mark: :remote,
        via: row.via,
        inserted_at: row.inserted_at,
        message_id: row.message_id,
        instance: row.target_instance,
        state: remote_state(row, now)
      }
    end)
  end

  @doc "When each of the messages `ids` (`delivery_id` of a call) was read, of those that were."
  @spec read([String.t()]) :: %{String.t() => DateTime.t()}
  def read([]), do: %{}

  def read(ids) do
    rows = from r in Inbox.Row, where: r.id in ^ids and not is_nil(r.delivered_at)

    for row <- Repo.all(rows),
        is_nil(row.attachments["skipped"]),
        into: %{},
        do: {row.id, row.delivered_at}
  end

  # Where an outbox row stands until it arrives, as the thread's lamp
  # kind and words: queued waits on the other machine, held on the owner's
  # answer, denied is their answer, and failed broke.
  defp remote_state(%Outbox{status: :delivered}, _now), do: nil

  defp remote_state(%Outbox{status: :queued, expires_at: expires} = row, now) do
    cond do
      DateTime.compare(expires, now) != :gt -> offline()
      is_nil(row.next_attempt_at) -> %{kind: :held, words: Presence.word(:waiting)}
      true -> %{kind: :queued, words: "Sends when online"}
    end
  end

  defp remote_state(%Outbox{status: :expired}, _now), do: offline()

  defp remote_state(%Outbox{status: :failed, last_error: why}, _now) do
    if Outbox.denied?(why),
      do: %{kind: :denied, words: "You denied it"},
      else: %{kind: :failed, words: String.trim_trailing(why || "It was refused", ".")}
  end

  defp offline, do: %{kind: :failed, words: "Offline 24h"}

  defp local_sent(session_ids, condition, focus) do
    rows =
      Repo.all(
        from r in Inbox.Row,
          join: s in Session,
          on: s.id == r.session_id,
          join: a in Agent,
          on: a.id == s.agent_id,
          left_join: t in Thread,
          on: t.id == s.thread_id and s.kind == :chat,
          join: sender in Session,
          on: sender.id == r.sender_session_id,
          left_join: source in Thread,
          on: source.id == sender.thread_id,
          left_join: w in Ontic.Workers.Worker,
          on: s.kind == :worker and w.ticket_ref == s.ticket_ref and w.project_id == s.project_id,
          where: r.sender_session_id in ^session_ids and is_nil(r.sender_instance),
          where: ^condition,
          order_by: [asc: r.inserted_at],
          select: {r, s, a, t.title, w.title, sender, source.project_id, t.project_id}
      )

    marks = session_marks(for {_, s, a, _, _, _, _, _} <- rows, do: {s, a})

    ids =
      for {_, s, _, _, _, sender, source, target} <- rows,
          id <- [sender.project_id, source, s.project_id, target],
          id != nil,
          uniq: true,
          do: id

    projects =
      if ids == [],
        do: %{},
        else: Map.new(Repo.all(from p in Project, where: p.id in ^ids), &{&1.id, &1})

    profiles = if rows != [], do: Domains.snapshot(nil)

    Enum.map(rows, fn {row, session, agent, title, task, sender, source, target} ->
      from = sent_scope(sender, source, projects, profiles)
      into = sent_scope(session, target, projects, profiles)
      visible = sent_visible?(from, into, focus)
      prefix = "command-peer:" <> sender.id <> ":"

      %{
        id: row.id,
        session_id: session.id,
        sender_session_id: row.sender_session_id,
        agent: Inbox.chat_name(if(visible, do: task || title), agent.name),
        visible: visible,
        mark: marks[session.id],
        via: row.via,
        inserted_at: row.inserted_at,
        read_at: if(is_nil(row.attachments["skipped"]), do: row.delivered_at),
        message_id: String.replace_prefix(row.message_id, prefix, "")
      }
    end)
  end

  # Batch the launch and current thread boundaries. A move cannot grant
  # a work profile membership of another personal project.
  defp sent_scope(session, current, projects, profiles) do
    profile = Domains.mapped_domain(profiles, {session.harness, session.profile}) || :work
    domain = session.domain || profile
    launch = projects[session.project_id]
    home = projects[current] || launch
    personal = Enum.find([launch, home], &(&1 && &1.domain == :personal))
    work? = domain == :work or profile == :work

    allowed =
      not work? or is_nil(personal) or
        (session.project_id == personal.id and home.id == personal.id)

    %{domain: domain, personal: personal, home: home, allowed: allowed, work?: work?}
  end

  defp sent_visible?(a, b, focus) do
    a.allowed and b.allowed and focused?(a, focus) and focused?(b, focus) and
      same_message_scope?(a, b)
  end

  # Personal profiles may correspond across projects. A work profile on
  # personal data needs the same project on both ends.
  defp same_message_scope?(%{work?: false}, %{work?: false}), do: true
  defp same_message_scope?(%{personal: nil} = a, %{personal: nil} = b), do: a.domain == b.domain
  defp same_message_scope?(a, b), do: a.personal == b.personal

  defp focused?(_, :all), do: true

  defp focused?(scope, {:space, id, domain}),
    do: focused?(scope, domain) and (is_nil(scope.home) or scope.home.space_id == id)

  defp focused?(scope, domain), do: ((scope.home && scope.home.domain) || scope.domain) == domain

  @doc "Thread marks for the sessions referenced by a batch of messages."
  def sender_marks(ids), do: ids |> mark_sessions() |> session_marks()

  defp mark_sessions([]), do: []

  defp mark_sessions(ids) do
    Repo.all(
      from s in Session,
        left_join: a in Agent,
        on: a.id == s.agent_id,
        where: s.id in ^ids,
        select: {s, a}
    )
  end

  defp session_marks(rows) do
    marks_for(Enum.uniq_by(rows, fn {session, _} -> session.id end), MapSet.new())
  end

  defp marks_for(rows, visited) do
    ids = MapSet.new(rows, fn {session, _} -> session.id end)
    visited = MapSet.union(visited, ids)

    parents =
      for {%Session{kind: :helper, parent_session_id: id}, _} <- rows,
          is_binary(id),
          not MapSet.member?(visited, id),
          uniq: true,
          do: id

    parent_marks =
      if parents == [], do: %{}, else: parents |> mark_sessions() |> marks_for(visited)

    workers =
      Workers.by_ref(
        for {%Session{kind: :worker, ticket_ref: ref}, _} <- rows, is_binary(ref), do: ref
      )

    direct =
      Map.new(rows, fn
        {%Session{kind: :worker} = session, _} ->
          {session.id, Icon.mark_for(workers[session.ticket_ref] || session)}

        {session, agent} ->
          {session.id, Icon.mark_for(agent || session)}
      end)

    all = Map.merge(direct, parent_marks)

    Enum.reduce(rows, direct, fn
      {%Session{kind: :helper, parent_session_id: parent} = session, _}, marks ->
        Map.put(marks, session.id, Map.get(all, parent, marks[session.id]))

      _, marks ->
        marks
    end)
  end

  @doc "The mark a message recipient wears in its thread."
  def recipient_mark(%Session{kind: :worker, ticket_ref: ref} = session, _agent),
    do: Icon.mark_for((ref && Workers.get(ref)) || session)

  def recipient_mark(%Session{kind: :helper, parent_session_id: id}, agent) do
    case id && Repo.get(Session, id) do
      %Session{} = parent -> recipient_mark(parent, Agents.get(parent.agent_id))
      nil -> Icon.mark_for(agent)
    end
  end

  def recipient_mark(%Session{}, agent), do: Icon.mark_for(agent)

  @doc false
  def result_id(output) when is_binary(output) do
    case Jason.decode(output) do
      {:ok, %{"message_id" => "msg-" <> _ = id}} -> id
      {:ok, %{"content" => [%{"type" => "text", "text" => text}]}} -> result_id(text)
      _ -> nil
    end
  end

  def result_id(_output), do: nil

  @doc """
  The thread's words for a message call that reached another session.
  One for another machine also names that machine and, until it arrives,
  where it stands.
  """
  def call_words(call, %{instance: instance} = recipient) do
    call
    |> call_words(Map.delete(recipient, :instance))
    |> Map.merge(%{
      verb: remote_verb(recipient.state),
      recipient_instance: instance,
      recipient_state: recipient.state,
      outbox_id: recipient.id,
      sent_at: recipient.inserted_at
    })
  end

  def call_words(call, recipient) do
    Map.merge(call, %{
      verb: "Sent to",
      prep: nil,
      target: recipient.agent,
      mono?: false,
      icon: "hero-paper-airplane-micro",
      clause: "messaged another agent",
      many: "messaged %n agents",
      recipient_id: recipient.session_id,
      send_source:
        if(
          recipient[:visible] && is_binary(call[:sent_message_id]) &&
            call.sent_message_id == recipient.message_id,
          do: {recipient.sender_session_id, recipient.message_id}
        ),
      recipient_mark: recipient.mark,
      recipient_visible: recipient[:visible] == true,
      delivery_id: recipient.id
    })
    |> Map.merge(Map.take(recipient, [:read_at]))
  end

  defp remote_verb(nil), do: "Sent to"
  defp remote_verb(%{kind: kind}) when kind in [:queued, :held], do: "Queued for"
  defp remote_verb(%{kind: kind}) when kind in [:denied, :failed], do: "Not delivered to"
end
