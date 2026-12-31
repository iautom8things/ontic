defmodule OnticWeb.Peer.AgentController do
  @moduledoc """
  What an agent on another of the owner's machines may do with this one's
  workers (ontic.workers.remote_callers), on the agent endpoint behind
  `OnticWeb.Peer.PeerAuth` with the agent scopes only. The caller's domain
  comes from the key that matched, `agent_work` or `agent_personal`, never
  from the request. Each write runs as a
  `{:remote_agent, peer, agent, session_id, domain}` ledger actor, whose
  agent and session (`x-ontic-agent`, `x-ontic-session`) are kept as
  provenance only.

    * `POST /peer/v1/agent/workers/start` - a worker on `ticket_ref`, or
      on an ad-hoc brief (`prompt` with `repo`, `project`, `title`,
      `name`), as `workers.start` takes them. `account` is the key of the
      account the caller runs on (`Ontic.Logins.key/1`), whose login here
      the worker takes when the call names no `profile`. `effort` is one that the
      worker's model takes here, or 422 names those (ontic.workers.effort). A work key reads no
      personal board or repo (`Ontic.Bw.scope/1`). `start_id` is the caller's own id
      for this start: the same one again answers its worker in any state and starts
      nothing (ontic.workers.start_once), and `start` says whether that run is current.
      `place` ("auto" or "spread") says that nobody named this machine. Then
      `admission` in the answer is accepted, existing, busy or ineligible, with a
      `message`, and `work` "light" needs only a free place and a disk that is not
      low (ontic.workers.admission).
    * `GET /peer/v1/agent/workers/status` - every worker, or `ticket_ref`'s;
      a work key sees work workers only, and with a link for work alone also those of a
      project that the owner opened to it: ticket, title, project and state
      (ontic.access.req.shared_project). With `start_id` it answers what became of
      that start: `start` is current, replaced or unknown.
    * `GET /peer/v1/agent/workers/read` - the live output of `ticket_ref`'s
      worker, at most `lines` of it, as `workers.read` answers it here. A work
      key reads work workers only.
    * `POST /peer/v1/agent/workers/stop` - a worker the key can see.
    * `POST /peer/v1/agent/workers/message` - a running worker in the
      key's own domain. A personal worker needs an approval ID. Without
      one, a personal key gets 409 for either type of worker
      with the worker's domain, so the sender's machine asks the owner first
      (ontic.domains.req.cross_domain_notice) and sends again with the
      matching key.
    * `POST /peer/v1/agent/messages/deliver` - one agent message to an
      agent here (ontic.tools.remote_messages), named bare: `message_id`,
      `to`, `text`, `via`, `sender_session_id` and `sender_name`. Personal sends may include
      `personal_sender_name` for recipients with personal read access. The
      sender's machine and domain come from the key. It answers the
      session it reached and its name there; a recipient in the other
      domain answers 409 with that domain, and anything refused 422.
    * `POST /peer/v1/agent/messages/from-chief` - the same for one of the chief of staff there
      over a link for work only (ontic.domains.req.chief_messages). It takes the work key and
      text alone.
    * `POST /peer/v1/agent/messages/to-operator` - the same for one of a personal agent there to
      the Operator here (ontic.domains.req.operator_messages).
    * `POST /peer/v1/agent/messages/file` - a piece of a file that goes with such a message
      and comes before it (ontic.tools.message_files): `message_id`, `sha256`, `bytes`,
      `offset` and `data` in base64. It answers `have`, the bytes of it that are here.
    * `POST /peer/v1/agent/threads` - a project thread here, opened for
      the calling agent (ontic.tools.thread_open) by
      `Ontic.ThreadGroups.Open`: `title`, `brief`, `project`, and
      optionally `harness`, `model`, `profile` and `account`, plus an
      `idempotency_key`. A project in the other domain answers 409 with
      that domain, so the caller's machine picks the other key or refuses.
      The same `idempotency_key` from the same machine within 10 minutes
      answers what the first request did and opens nothing more, also when it
      comes before the first one is answered.
    * `POST /peer/v1/agent/threads/change` - settles, unsettles, renames, archives or unarchives
      the `threads` that the calling conversation opened here (ontic.tools.threads_there):
      `action`, `title` for a rename, and `opener`, the key of its conversation.
    * `GET /peer/v1/agent/threads` - the threads here as `status.threads`
      lists them (ontic.tools.status_threads), filtered by `q`, `status`,
      `project`, `agent` and `limit`, as of now. A work key lists work
      threads only, and those of an opened project over a link for work alone. The caller's machine names each handle after this one.
    * `GET /peer/v1/agent/tools/:tool` - what a tool of `Ontic.Tools.ForLink` reads here, with
      the arguments of the tool as the query (ontic.tools.reads_elsewhere).
    * `POST /peer/v1/agent/tools/:tool` - what a tool of `Ontic.Tools.ForLink.Acts` does here:
      its arguments in `args`, and in `request` an id of the caller's own. The same id again
      answers what the first request did (ontic.tools.acts_elsewhere).
    * `GET /peer/v1/agent/sessions/:id` - one session's conversation as
      `conversations.read` reads it here (ontic.tools.remote_conversations).
      A work key reads only work sessions.
  """
  use OnticWeb, :controller

  alias Ontic.{Domains, Harness}
  alias Ontic.Fleet.{Once, Outbox}
  alias Ontic.Messages.OneDomain
  alias Ontic.Projects.Shared
  alias Ontic.ThreadGroups.Open
  alias Ontic.Threads.Opened
  alias Ontic.Tools.{Conversations, ForLink}
  alias Ontic.Workers
  alias Ontic.Workers.Admission
  alias OnticWeb.Peer.Scope

  @run ~w(harness model profile effort account target board from)
  @brief ~w(repo project title name)
  @label ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/

  def start(conn, params) do
    place = text(params["place"])

    if place in [nil | Admission.places()],
      do: start(conn, params, place),
      else: reply(conn, {:error, "This Ontic does not know the place #{place}."})
  end

  defp start(conn, params, place) do
    caller =
      conn
      |> actor()
      |> Workers.remote_caller()
      |> Map.merge(%{
        team: params["team"],
        run_free: params["run_free"] == true,
        conversation: Ontic.Fleet.Starters.cast(params["conversation"])
      })

    run = for key <- @run, do: {String.to_existing_atom(key), text(params[key])}
    run = [start_id: start_id(params), place: place, work: text(params["work"])] ++ run

    {caller, run} = in_opened(conn, caller, run, params)

    case {params["mode"], text(params["ticket_ref"]), text(params["prompt"])} do
      {mode, ref, nil} when mode in [nil, "ticket"] and is_binary(ref) ->
        reply(conn, Workers.start(caller, ref, run))

      {mode, nil, prompt} when mode in [nil, "prompt"] and is_binary(prompt) ->
        brief = for key <- @brief, do: {String.to_existing_atom(key), text(params[key])}
        reply(conn, Workers.start_brief(caller, prompt, run ++ brief))

      _other ->
        reply(conn, {:error, "Pass ticket_ref for a bw ticket, or prompt for an ad-hoc brief."})
    end
  end

  # A start in a project that the link gets all of. A ticket there is started from the board it was
  # found on.
  defp in_opened(conn, caller, run, params) do
    whole = Map.put(caller, :whole?, true)

    with ref when is_binary(ref) <- text(params["ticket_ref"]),
         {:ok, ticket} <- Scope.opened_ticket(conn, ref, params) do
      {%{whole | project: ticket.project}, [{:preview_board, ticket.board} | run]}
    else
      nil -> {if(Scope.opened_project(conn, params["project"]), do: whole, else: caller), run}
      _elsewhere -> {caller, run}
    end
  end

  def status(conn, %{"start_id" => _} = params) do
    id = start_id(params)
    only = Scope.one(conn)

    case id && Workers.start_status(id, DateTime.utc_now(), sees(conn)) do
      {start, worker, run} ->
        json(conn, %{
          start_id: id,
          start: start,
          start_ids: run,
          workers: [worker |> busy() |> shown(conn)]
        })

      :hidden when only != :personal ->
        conn
        |> put_status(:conflict)
        |> json(%{error: "That worker is in the personal domain.", domain: :personal})

      _none ->
        json(conn, %{start_id: id, start: "unknown", workers: []})
    end
  end

  def status(conn, params) do
    {ref, _session} = run(text(params["ticket_ref"]))
    now = DateTime.utc_now()

    limit = Ontic.Tools.Schema.integer(params, "limit")

    answer =
      if ref || limit,
        do: %{workers: Workers.status(ref, now, [{:limit, limit} | sees(conn)])},
        else: Workers.overview(now, sees(conn))

    workers = answer.workers ++ Workers.opened(ref, Scope.one(conn), now, whole?(conn))
    json(conn, %{answer | workers: Enum.map(workers, &(&1 |> busy() |> shown(conn)))})
  end

  defp start_id(params) do
    case Ontic.UUID.cast_text(params["start_id"]) do
      {:ok, id} -> id
      _none -> nil
    end
  end

  # A caller reads idle as the end, so a worker that waits for what it started runs.
  defp busy(%{state: "idle", ticket: ref} = worker),
    do: if(Workers.still_working?(ref), do: %{worker | state: "running"}, else: worker)

  defp busy(worker), do: worker

  # A worker of this domain can run on a login of the other one, which a link with one domain
  # does not hear, nor an error that may name it.
  defp shown(%{profile: profile, harness: label} = worker, conn) do
    if Domains.shown?(Scope.one(conn), {Harness.labelled(label), profile}),
      do: worker,
      else: worker |> Map.delete(:profile) |> Map.replace(:error, "It did not start there.")
  end

  defp shown(worker, _conn), do: worker

  def read(conn, params) do
    with {:ok, ref, _session} <- visible(conn, params) do
      opts = [
        lines: Ontic.Tools.Schema.integer(params, "lines"),
        work_only: domain(conn) == :work and not Scope.opened_worker?(conn, ref)
      ]

      reply(conn, Workers.read(caller_of(conn, ref), ref, opts))
    end
  end

  def stop(conn, params) do
    with {:ok, ref, session} <- visible(conn, params) do
      reply(conn, Workers.stop(caller_of(conn, ref), ref, session: session))
    end
  end

  defp caller_of(conn, ref) do
    caller = conn |> actor() |> Workers.remote_caller()
    if Scope.opened_worker?(conn, ref), do: Map.put(caller, :whole?, true), else: caller
  end

  def message(conn, params) do
    {ref, session} = run(params["ticket_ref"])
    opened? = opened?(conn, ref)

    with {:ok, ref, session} <-
           if(opened?, do: {:ok, ref, session}, else: visible(conn, params)) do
      caller = conn |> actor() |> Workers.remote_caller() |> Map.put(:opened?, opened?)

      case {domain(conn), if(opened?, do: domain(conn), else: worker_domain(ref)), params["text"]} do
        {same, same, text} when is_binary(text) ->
          caller =
            case Ontic.UUID.cast_text(params["project_approval"]) do
              {:ok, id} -> Map.put(caller, :project_approval, id)
              _ -> caller
            end

          reply(conn, Workers.message(caller, ref, text, session: session))

        {_, target, _} ->
          conn
          |> put_status(:conflict)
          |> json(%{error: "The #{ref} worker is in the #{target} domain.", domain: target})
      end
    end
  end

  # A worker of the other domain whose project the owner opened to a link with one domain takes
  # a message, and nothing else.
  defp opened?(conn, ref) do
    only = Scope.one(conn)

    only != nil and only == domain(conn) and is_binary(ref) and
      OneDomain.reach_worker(ref, only) == :opened
  end

  # The workers a key sees: a work key those of work, a personal key all, and over a link for
  # personal alone the personal ones.
  defp sees(conn),
    do: [work_only: domain(conn) == :work, personal_only: Scope.one(conn) == :personal]

  # A worker this caller cannot see reads as missing, as workers.status leaves it out. The
  # answer says the name that was asked, so a session id tells nobody its ticket.
  defp visible(conn, params) do
    case text(params["ticket_ref"]) do
      nil ->
        reply(conn, {:error, "ticket_ref is required."})

      named ->
        {ref, session} = run(named)

        if sees(conn) == [work_only: false, personal_only: false] or
             Scope.opened_worker?(conn, ref) or
             Workers.status(ref, DateTime.utc_now(), [{:git, false} | sees(conn)]) != [],
           do: {:ok, ref, session},
           else: reply(conn, {:error, "#{named} has no worker."})
    end
  end

  # A worker's session id names its ticket and one run of it.
  defp run(named) do
    case Workers.ref_of(named) do
      nil -> {named, nil}
      ref -> {ref, named}
    end
  end

  # A worker counts as work when a work session's workers.status lists it.
  defp worker_domain(ref) do
    if Workers.status(ref, DateTime.utc_now(), work_only: true, git: false) == [],
      do: :personal,
      else: :work
  end

  def from_chief(%{assigns: %{peer_scope: :agent_work}} = conn, params),
    do: deliver(conn, params, :from_chief)

  def from_chief(conn, _params),
    do: reply(conn, {:error, "The chief of staff's messages come with the key for work."})

  def to_operator(%{assigns: %{peer_scope: :agent_work}} = conn, params),
    do: deliver(conn, params, :to_operator)

  def to_operator(conn, _params),
    do: reply(conn, {:error, "Messages to the Operator come with the key for work."})

  def deliver(conn, params), do: deliver(conn, params, :plain)

  defp deliver(conn, params, way) do
    message = %{
      from_chief: way == :from_chief,
      to_operator: way == :to_operator,
      by_chief: params["by_chief"] == true,
      instance: conn.assigns.peer_name,
      domain: domain(conn),
      message_id: params["message_id"],
      to: params["to"],
      text: params["text"],
      via: params["via"],
      sender_session_id: params["sender_session_id"],
      sender_name: params["sender_name"],
      personal_sender_name: params["personal_sender_name"],
      sender_ref: params["sender_ref"],
      files: params["files"]
    }

    refusal = if message.domain == :personal, do: Outbox.refuses_personal(message.instance)

    case if(refusal, do: {:error, refusal}, else: Ontic.Messages.receive_remote(message)) do
      {:ok, answer} ->
        json(conn, answer)

      {:cross_domain, other, target_name} ->
        conn
        |> put_status(:conflict)
        |> json(%{
          error: "#{target_name} is in the #{other} domain.",
          domain: other,
          target_name: target_name
        })

      # Not a refusal: the thread is on its way to another machine, so the sender tries again.
      {:error, :moving} ->
        conn |> put_status(503) |> json(%{error: "That thread is moving to another machine."})

      {:error, message} ->
        reply(conn, {:error, message})
    end
  end

  def file(conn, params) do
    peer = conn.assigns.peer_name
    refusal = if domain(conn) == :personal, do: Outbox.refuses_personal(peer)

    with nil <- refusal,
         {:ok, piece} <- Base.decode64(text(params["data"]) || ""),
         {:ok, have} <- Ontic.Messages.Files.take(peer, params, params["offset"], piece) do
      json(conn, %{have: have})
    else
      :error -> reply(conn, {:error, "That piece of a file is not in base64."})
      {:error, why} -> reply(conn, {:error, why})
      refusal -> reply(conn, {:error, refusal})
    end
  end

  def list_threads(conn, params) do
    args = Map.take(params, ~w(q status project agent limit))

    reply(
      conn,
      Ontic.Tools.Status.list_threads(args, DateTime.utc_now(),
        work_only: domain(conn) == :work,
        link: Scope.one(conn)
      )
    )
  end

  def waiting(conn, params), do: status(conn, :waiting, params)
  def worker_sessions(conn, params), do: status(conn, :workers, params)
  def sessions(conn, params), do: status(conn, :sessions, params)
  def usage(conn, params), do: status(conn, :usage, params)

  defp status(conn, tool, params) do
    args = Map.take(params, ~w(q status project agent limit))
    opts = [work_only: domain(conn) == :work, link: Scope.one(conn)]
    reply(conn, Ontic.Tools.Status.for_link(tool, args, DateTime.utc_now(), opts))
  end

  # An older Ontic has no such route, so a tool that is not known here answers as it does.
  def tool(conn, %{"tool" => tool} = params) do
    if tool in ForLink.tools() do
      opts = [work_only: domain(conn) == :work, link: Scope.one(conn), whole?: whole?(conn)]
      reply(conn, ForLink.read(tool, Map.delete(params, "tool"), DateTime.utc_now(), opts))
    else
      conn |> put_status(404) |> json(%{error: "This Ontic does not read #{tool} for you."})
    end
  end

  # An older Ontic has no such route, so an act that is not known here answers as it does.
  def act(conn, %{"tool" => tool} = params) do
    args = if is_map(params["args"]), do: params["args"], else: %{}
    link = Scope.one(conn)
    seen = [work_only: domain(conn) == :work, link: link, whole?: whole?(conn)]
    opts = [{:request, params["request"]} | seen]

    cond do
      tool not in ForLink.Acts.tools() ->
        conn |> put_status(404) |> json(%{error: "This Ontic does not do #{tool} for you."})

      Ontic.UUID.cast_text(params["request"]) == :error ->
        reply(conn, {:error, "Send an id with the request, so that it is done once."})

      true ->
        act = fn -> ForLink.Acts.run(tool, args, actor(conn), opts) end
        reply(conn, Once.run(conn.assigns.peer_name, params["request"], act))
    end
  end

  # Whether the link gets all of the projects that the owner opened to it.
  defp whole?(conn), do: match?({:opened, _only}, Scope.wide_reach(conn))

  def open_thread(
        %{assigns: %{peer_scope: :agent_personal}} = conn,
        %{"domain_only" => true} = params
      ) do
    slug = params["project"]
    domain = Open.project_domain(slug)

    if domain == nil or closed?(conn, slug, domain),
      do: reply(conn, {:error, "No such project."}),
      else: opened(conn, nil, {:cross_domain, domain})
  end

  def open_thread(conn, params) do
    with :ok <- Admission.allowed(actor(conn), nil),
         [session] when byte_size(session) == 36 <- get_req_header(conn, "x-ontic-session"),
         {:ok, id} <- Ecto.UUID.cast(session) do
      open_thread(conn, params, id)
    else
      {:error, _why} = refused -> reply(conn, refused)
      _ -> reply(conn, {:error, "A valid sender session ID is required."})
    end
  end

  defp open_thread(conn, params, id) do
    idem = text(params["idempotency_key"])
    key = idem && {:thread_open, conn.assigns.peer_name, idem}
    open = fn -> open_once(conn, key, params, id) end

    # A retry can come while the first request still opens the thread. It waits and answers the same.
    if key,
      do: :global.trans({{__MODULE__, key}, self()}, open, [node()], :infinity),
      else: open.()
  end

  defp open_once(conn, key, params, id) do
    case key && Ontic.Fleet.Store.idem_get(key) do
      nil ->
        opened(conn, key, conn |> caller(id, params) |> start_thread(conn, params))

      answer ->
        json(conn, answer)
    end
  end

  # A project that the owner opened to the link with all of it counts as one of the link's domain.
  defp start_thread(from, conn, params) do
    case Scope.opened_project(conn, params["project"]) do
      nil ->
        from |> Open.open(params) |> known(conn, params)

      %{id: id} ->
        opened? = &if(&1.id == id, do: :ok, else: {:error, Open.unknown(&1.slug)})
        from |> Map.put(:link, Scope.one(conn)) |> Open.open(params, opened?)
    end
  end

  @changes ~w(thread.settle thread.unsettle thread.rename thread.archive thread.unarchive)

  def change_threads(conn, params) do
    keys = for key <- List.wrap(params["threads"]), is_binary(key), do: key
    reached = if domain(conn) == :work, do: [:work], else: [:work, :personal]
    only = Scope.one(conn)

    with true <- params["action"] in @changes and keys != [],
         [session] <- get_req_header(conn, "x-ontic-session"),
         {:ok, session} <- Ecto.UUID.cast(session) do
      from = %{
        actor: actor(conn),
        instance: conn.assigns.peer_name,
        session_id: session,
        conversation: text(params["opener"]),
        domains: if(only, do: Enum.filter(reached, &(&1 == only)), else: reached),
        reach: Scope.wide_reach(conn)
      }

      json(conn, Opened.change(from, params["action"], keys, Map.take(params, ["title"])))
    else
      false -> reply(conn, {:error, "Name an action and the threads."})
      _none -> reply(conn, {:error, "A valid sender session ID is required."})
    end
  end

  # A link with one domain hears of a project of the other one what it hears of none.
  defp known({:cross_domain, domain} = other, conn, %{"project" => slug}),
    do: if(closed?(conn, slug, domain), do: {:error, Open.unknown(slug)}, else: other)

  defp known(answer, _conn, _params), do: answer

  defp closed?(conn, slug, domain) do
    only = Scope.one(conn)

    only not in [nil, domain] and
      not Enum.any?(Shared.with_link(only).projects, fn {_id, project} ->
        project.slug == String.trim(slug)
      end)
  end

  defp opened(conn, key, {:ok, answer}) do
    if key, do: Ontic.Fleet.Store.idem_put(key, answer)
    json(conn, answer)
  end

  defp opened(conn, _key, {:cross_domain, domain}) do
    conn
    |> put_status(:conflict)
    |> json(%{error: "That project is in the #{domain} domain.", domain: domain})
  end

  defp opened(conn, _key, {:error, message}), do: reply(conn, {:error, message})

  # The calling agent, as the key and its headers say. Its session must be
  # a session id, which the opened thread's inbox keeps as its sender.
  defp caller(conn, id, params) do
    %{
      session_id: id,
      name: label(conn, "x-ontic-agent", "agent"),
      instance: conn.assigns.peer_name,
      opener: text(params["opener"]),
      domain: domain(conn)
    }
  end

  # For a link with one domain a session of the other one is not there, whatever login it ran on.
  def session(conn, %{"id" => id}) do
    if Scope.session?(conn, id),
      do: reply(conn, Conversations.read_session(id, domain(conn) == :work)),
      else: reply(conn, {:error, "No session has the id #{id}."})
  end

  defp actor(conn) do
    {:remote_agent, conn.assigns.peer_name, label(conn, "x-ontic-agent", "agent"),
     label(conn, "x-ontic-session", ""), domain(conn)}
  end

  defp domain(%{assigns: %{peer_scope: :agent_work}}), do: :work
  defp domain(%{assigns: %{peer_scope: :agent_personal}}), do: :personal

  defp label(conn, header, default) do
    case get_req_header(conn, header) do
      [value] -> if Regex.match?(@label, value), do: value, else: default
      _none -> default
    end
  end

  defp reply(conn, {:ok, answer}), do: json(conn, answer)

  defp reply(conn, {:error, message}) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: message})
  end

  defp text(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp text(_value), do: nil
end
