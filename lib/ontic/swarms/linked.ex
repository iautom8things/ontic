defmodule Ontic.Swarms.Linked do
  @moduledoc """
  A swarm with members on linked machines (ontic.swarms.linked).

  There is one board, on the coordinator's machine, the swarm's home. Every other machine
  keeps a small row of the swarm with the names of its members, so it knows its own ones
  and hears of a stop also when it slept.

  Everything but a read is a message of `Ontic.Fleet.Outbox` with `via: "swarm"`. The
  outbox keeps it until that machine takes it, and hands it over whichever side can open
  the connection. Its text is JSON with a `do`:

    * `start`: home asks for a member's worker. `seated` or `failed` comes back.
    * `post`: a member's post for the board.
    * `wake`: a mention for a member, with the whole text it reads.
    * `end`: the swarm is finished or stopped, or its board is `deleted`.
    * `lead`: the coordinator's thread went on on that machine, so it leads from there.
    * `moved`: the coordinator's thread went on from there, and where.
    * `add` and `close`: such a coordinator adds members, or finishes or stops the swarm.

  A `start` and an `add` say `ask` when the workers have to ask, as whoever asked for them does
  (ontic.workers.keeps_ask). Each machine on the way passes it on, whatever its own switch says.

  Each has a fixed id and does nothing the second time. The domain and the machine come
  from the key or the link it came through, never from the text, and both have to fit the
  swarm. A read is a question to home (`board/3`).
  """
  import Ecto.Query

  alias Ontic.{Instances, Messages, Projects, Repo, Swarms, Threads, Workers}
  alias Ontic.Fleet.{AgentRpc, Line, MachineNames, Outbox, Remote, Starters, Store}
  alias Ontic.Jobs.SwarmLinked
  alias Ontic.Safety.AskFirst
  alias Ontic.Swarms.{Board, Member, Mention, Post, Roster, Shows, Swarm, Wakes}
  alias Ontic.Threads.Away
  alias Ontic.Tools.Context

  @via "swarm"
  @again 60
  @work ~w(ticket_ref task repo project harness model profile account)a

  ## Sending

  @doc "Why `peer` can have no member that `caller` starts for a swarm in `domain`, or :ok."
  @spec check(Workers.caller(), String.t(), :work | :personal) :: :ok | {:error, String.t()}
  def check(caller, peer, domain) do
    with :ok <- check(peer, domain),
         do: if(AskFirst.caller?(caller), do: AskFirst.there(peer), else: :ok)
  end

  @doc "Why `peer` can have no member of a swarm in `domain`, or :ok."
  @spec check(String.t(), :work | :personal) :: :ok | {:error, String.t()}
  def check(peer, domain) do
    with {:ok, _entry} <- AgentRpc.peer(peer),
         :ok <- serves(peer, domain) do
      cond do
        not Instances.may_write_here?(peer) ->
          {:error,
           "This machine takes no messages from #{peer}, so a member there could not post."}

        not Instances.may_ask_here?(peer) ->
          {:error,
           "This machine answers no questions of #{peer}, so a member there could not read the board."}

        true ->
          known(knows_swarms?(peer), peer)
      end
    end
  end

  # A machine that only connects to this one sends no snapshot. Its stream says what it answers.
  defp knows_swarms?(peer) do
    with nil <- Line.answers?(peer, @via), do: Remote.knows_workers?(Store.get(peer))
  end

  defp known(true, _peer), do: :ok

  defp known(false, peer),
    do: {:error, "#{peer} runs an older Ontic that knows no swarms. Update it there first."}

  defp known(nil, peer),
    do: {:error, "This machine has not heard from #{peer} yet. Try again once it is online."}

  # What the link serves counts in both directions, also when the other machine still has a key
  # for more. The outbox would send a message under the one domain that is left.
  defp serves(peer, domain) do
    case Outbox.pull_policy(peer) do
      {_mode, domains} when domains != [] ->
        if domain in domains,
          do: :ok,
          else: {:error, "The link to #{peer} serves nothing #{domain}."}

      _closed ->
        {:error, "This machine's link to #{peer} is off."}
    end
  end

  @doc "Keeps `what` for `peer` in the running transaction. `id` is the message's own."
  @spec tell!(String.t(), Swarm.t(), String.t(), map()) :: Oban.Job.t()
  def tell!(peer, swarm, id, what) do
    Oban.insert!(
      SwarmLinked.new(%{"id" => id, "tell" => peer, "swarm_id" => swarm.id, "what" => what})
    )
  end

  # From the conversation here that has to do with it, so the link shows who wrote.
  defp send_now(peer, swarm, id, what) do
    from = writer(swarm, what)

    cond do
      Outbox.get(peer, id) != nil ->
        :ok

      from == nil ->
        {:error, "Nobody in the swarm has a session here."}

      true ->
        with :ok <- serves(peer, swarm.domain),
             {:ok, _row} <-
               Messages.pass_on(%{
                 message_id: id,
                 sender_session_id: from.id,
                 sender_agent_id: from.agent_id,
                 sender_name: "swarm",
                 sender_domain: swarm.domain,
                 target_instance: peer,
                 target_ref: "swarm:" <> swarm.id,
                 via: @via,
                 body: Jason.encode!(Map.put(what, "swarm", swarm.id))
               }),
             do: :ok
    end
  end

  # A coordinator that went on elsewhere has no session here.
  defp writer(%Swarm{home: nil, id: id}, _what) do
    coordinator = Repo.get_by!(Member, swarm_id: id, role: :coordinator)
    Swarms.session(coordinator) || %{id: id, agent_id: nil}
  end

  defp writer(%Swarm{id: id}, what) do
    own = from m in Member, where: m.swarm_id == ^id and is_nil(m.peer), limit: 1
    member = Repo.get(Member, what["member"] || Ecto.UUID.generate()) || Repo.one(own)
    # A member whose worker never came up has no session, and home must hear of it too.
    (member && Swarms.session(member)) || %{id: id, agent_id: nil}
  end

  @doc "Asks for the workers of `members`, rows and what they work on, on their machines."
  @spec start!(Workers.caller(), Swarm.t(), [{Member.t(), map()}]) :: :ok
  def start!(_caller, _swarm, []), do: :ok

  def start!(caller, swarm, members) do
    roster = roster(swarm.id)
    ask? = AskFirst.caller?(caller)

    for {row, member} <- members do
      work = for key <- @work, value = member[key], into: %{}, do: {to_string(key), value}
      work = in_project(work, swarm)

      tell!(row.peer, swarm, start_id(row), %{
        "do" => "start",
        "goal" => swarm.goal,
        "member" => row.id,
        "session" => asker(caller),
        "conversation" => conversation(caller, swarm.domain),
        "roster" => roster,
        "ask" => ask?,
        "work" => on_account(work, caller, row.peer)
      })
    end

    :ok
  end

  # A brief that names no place runs in the swarm's project, as it does for a member here. The
  # link serves the swarm's domain, so a project that is of the other one now is not named.
  defp in_project(%{"task" => _} = work, %{project_id: id, domain: domain})
       when is_binary(id) and not is_map_key(work, "repo") and not is_map_key(work, "project") do
    case Repo.get(Projects.Project, id) do
      %{domain: ^domain, slug: slug} -> Map.put(work, "project", slug)
      _other -> work
    end
  end

  defp in_project(work, _swarm), do: work

  defp roster(swarm_id) do
    Repo.all(
      from m in Member,
        where: m.swarm_id == ^swarm_id,
        order_by: [asc: m.inserted_at],
        select: m
    )
    |> Enum.map(fn m ->
      # So a page there can open the thread at home.
      thread = if m.target_type == :thread and is_nil(m.peer), do: m.target_id
      %{id: m.id, handle: m.handle, role: m.role, thread: thread}
    end)
  end

  # The coordinator's session, which is there when its thread went on on a linked machine.
  defp asker(%{actor: {:remote_agent, _peer, _agent, session, _domain}}), do: session
  defp asker(caller), do: caller.session_id

  # Its thread, so a machine that links to both puts the worker's row under it.
  defp conversation(%{session_id: nil}, _domain), do: nil

  defp conversation(%{session_id: id}, domain),
    do: Ontic.Sessions.Session |> Repo.get!(id) |> Starters.conversation(domain)

  defp on_account(work, %{session_id: nil}, _peer), do: work

  defp on_account(work, caller, peer) do
    {:ok, entry} = AgentRpc.peer(peer)
    session = Repo.get!(Ontic.Sessions.Session, caller.session_id)
    Context.with_account(work, Context.for_session(session), entry)
  end

  @doc "Hands `text` to a member on its machine. The depth goes with the id (`Board.depth/1`)."
  @spec wake(Swarm.t(), Member.t(), Mention.t(), Post.t(), String.t()) ::
          :ok | {:error, term()}
  def wake(swarm, member, mention, post, text) do
    send_now(member.peer, swarm, "msg-swarm-#{mention.id}-#{mention.depth}", %{
      "do" => "wake",
      "member" => member.id,
      "owner" => post.by == :owner,
      "text" => text
    })
  end

  @doc "Tells every machine with a member that the swarm is over. Needs the swarm's lock."
  @spec finish!(Swarm.t()) :: :ok
  def finish!(%Swarm{home: home}) when is_binary(home), do: :ok

  def finish!(swarm) do
    for peer <- peers(swarm) do
      tell!(peer, swarm, "msg-swarm-#{swarm.id}-#{swarm.status}", %{
        "do" => "end",
        "status" => swarm.status
      })
    end

    :ok
  end

  @doc """
  Tells every machine with a member that the board is deleted, before its row goes. It says
  the end again, for a machine that has not heard it, and an older Ontic reads only that.
  """
  @spec deleted!(Swarm.t()) :: :ok
  def deleted!(swarm) do
    for peer <- peers(swarm) do
      tell_without_row!(peer, swarm, "msg-swarm-#{swarm.id}-deleted", %{
        "do" => "end",
        "status" => swarm.status,
        "deleted" => true
      })
    end

    :ok
  end

  defp peers(swarm) do
    Repo.all(
      from m in Member,
        where: m.swarm_id == ^swarm.id and not is_nil(m.peer),
        distinct: true,
        select: m.peer
    )
  end

  # The message needs the swarm's row no more, which goes in the same transaction.
  defp tell_without_row!(peer, swarm, id, what) do
    Oban.insert!(
      SwarmLinked.new(%{
        "id" => id,
        "tell" => peer,
        "swarm_id" => swarm.id,
        "domain" => swarm.domain,
        "what" => what
      })
    )
  end

  @doc "Sends a member's post to the board's machine."
  @spec post(Swarm.t(), Member.t(), String.t(), [String.t()], [Shows.t()], non_neg_integer()) ::
          {:ok, map()} | {:error, String.t()}
  def post(%Swarm{status: :running} = swarm, member, text, handles, shows, depth) do
    id = Ecto.UUID.generate(version: 7)

    what = %{
      "do" => "post",
      "id" => id,
      "member" => member.id,
      "text" => text,
      "handles" => handles,
      "shows" => Enum.map(shows, &Map.put(&1, :machine, Instances.name())),
      "depth" => depth
    }

    with :ok <- send_now(swarm.home, swarm, "msg-swarm-#{id}-post", what) do
      # copy: agent
      {:ok,
       %{
         post: nil,
         woke: [],
         note:
           "The board is on #{swarm.home}, which takes your post as soon as it is awake and wakes whom you named. You hear of it when it was refused."
       }}
    end
  end

  def post(%Swarm{status: status}, _member, _text, _handles, _shows, _depth),
    do: {:error, "This swarm is #{status}. Its board can only be read."}

  ## A coordinator that went on elsewhere

  @doc """
  Points the swarm at the machine where its coordinator's thread went on as `thread`. Home
  tells that machine, and another machine tells home. Without a link that can carry the
  swarm it stays as it was, and wakes go on as they do for any thread that moved.
  """
  @spec follow!(Swarm.t(), Member.t(), String.t(), String.t()) :: :ok
  def follow!(%Swarm{home: nil} = swarm, member, machine, thread) do
    cond do
      machine == Instances.name() ->
        put_coordinator!(member, nil, thread)

      check(machine, swarm.domain) == :ok ->
        put_coordinator!(member, machine, thread)

        tell!(machine, swarm, "msg-swarm-#{thread}-lead", %{
          "do" => "lead",
          "goal" => swarm.goal,
          "member" => member.id,
          "thread" => thread,
          "roster" => roster(swarm.id)
        })

      true ->
        :stays
    end

    :ok
  end

  def follow!(%Swarm{home: home} = swarm, member, machine, thread) do
    # Its old thread stays the target, so a wake that was on its way goes on after it.
    put_coordinator!(member, home, member.target_id)

    tell!(home, swarm, "msg-swarm-#{thread}-moved", %{
      "do" => "moved",
      "member" => member.id,
      "machine" => machine,
      "thread" => thread
    })

    :ok
  end

  defp put_coordinator!(member, peer, thread) do
    member
    |> Ecto.Changeset.change(peer: peer, target_type: :thread, target_id: thread)
    |> Repo.update!()

    Swarms.changed(member.swarm_id)
  end

  @doc "Asks home to add `members`, which run on this machine when they name none."
  @spec add(Workers.caller(), Swarm.t(), Member.t(), [map()]) ::
          {:ok, map()} | {:error, String.t()}
  def add(caller, swarm, coordinator, members) do
    ask? = AskFirst.caller?(caller)
    members = Enum.map(members, &Map.put_new(&1, :machine, Instances.name()))
    id = Ecto.UUID.generate(version: 7)

    what = %{
      "do" => "add",
      "id" => id,
      "member" => coordinator.id,
      "session" => Swarms.session_id(coordinator),
      "ask" => ask?,
      "members" => members
    }

    with :ok <- if(ask?, do: AskFirst.there(swarm.home), else: :ok),
         :ok <- send_now(swarm.home, swarm, "msg-swarm-#{id}-add", what) do
      answers =
        for member <- members do
          %{
            handle: member.handle,
            ref: nil,
            session_id: nil,
            status: "asked",
            machine: member.machine,
            # copy: agent
            message:
              "The swarm's board is on #{swarm.home}, which adds it as soon as it is awake. You hear of it when it cannot."
          }
        end

      {:ok, %{swarm: swarm.id, members: answers}}
    end
  end

  @doc "Asks home to finish or stop the swarm."
  @spec close(Swarm.t(), Member.t(), :finished | :stopped, String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def close(swarm, coordinator, status, summary) do
    what = %{
      "do" => "close",
      "member" => coordinator.id,
      "status" => status,
      "summary" => summary
    }

    with :ok <- send_now(swarm.home, swarm, "msg-swarm-#{swarm.id}-ask-#{status}", what) do
      {:ok,
       %{
         status: :asked,
         # copy: agent
         note: "The swarm's board is on #{swarm.home}, which ends it as soon as it is awake."
       }}
    end
  end

  @doc "Reads the board on its machine for `member`, as `Ontic.Swarms.read/3` does here."
  @spec read(Swarm.t(), Member.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def read(swarm, member, opts) do
    params =
      for {key, value} <- [member: member.id, after: opts[:after], post: opts[:post]],
          value != nil,
          into: %{},
          do: {to_string(key), value}

    from = %{agent: member.handle, session_id: Swarms.session_id(member) || swarm.id}

    with {:ok, entry} <- AgentRpc.peer(swarm.home),
         {:ok, board} <-
           AgentRpc.request(entry, swarm.domain, :get, "/swarms/" <> swarm.id, params, from) do
      {:ok, board}
    else
      {:cross_domain, _other} ->
        {:error, "You are in no such swarm."}

      {:error, why} ->
        # copy: agent
        {:error,
         "The board is on #{swarm.home}: #{why} Go on with your own work. A post waits until #{swarm.home} takes it."}
    end
  end

  ## Answering

  @doc """
  The board as the machine `peer` reads it for one of its members. With `ask` it is what the
  board's machine wants to know of the member `of` here: its `state`, its `changes` or the
  changed `lines` of the file `path`.
  """
  @spec board(String.t(), :work | :personal, map()) :: {:ok, map()} | {:error, String.t()}
  def board(peer, domain, %{"id" => id, "ask" => ask, "of" => member_id} = params) do
    with :ok <- serves(peer, domain),
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, member_id} <- Ecto.UUID.cast(member_id),
         {:ok, _swarm} <- away(peer, domain, id),
         %Member{} = member <- Repo.get_by(Member, id: member_id, swarm_id: id),
         true <- member.peer == nil do
      asked_of(member, ask, params["path"])
    else
      _none -> {:error, "You are in no such swarm."}
    end
  end

  def board(peer, domain, %{"id" => id} = params) do
    with :ok <- serves(peer, domain),
         {%Swarm{home: nil} = swarm, member} <- member(peer, domain, id, params["member"]) do
      Swarms.show(swarm, member, after: number(params["after"]), post: number(params["post"]))
    else
      _none -> {:error, "You are in no such swarm."}
    end
  end

  def board(_peer, _domain, _params), do: {:error, "You are in no such swarm."}

  defp asked_of(member, "state", _path), do: {:ok, %{state: Wakes.activity(member)}}
  defp asked_of(member, "changes", _path), do: {:ok, %{change: Swarms.change(member)}}

  defp asked_of(member, "lines", path) when is_binary(path) do
    case Swarms.lines_of(member, path) do
      {:ok, lines} -> {:ok, lines}
      {:error, hold} when is_atom(hold) -> {:ok, %{hold: hold}}
      {:error, _why} = error -> error
    end
  end

  defp asked_of(_member, _ask, _path),
    do: {:error, "#{Instances.name()} could not read that question about a swarm."}

  defp number(n) when is_integer(n) and n >= 0, do: n

  defp number(text) when is_binary(text) do
    case Integer.parse(text) do
      {n, ""} when n >= 0 -> n
      _other -> nil
    end
  end

  defp number(_other), do: nil

  # A member that runs on `peer`, in a swarm of the domain that the key serves.
  defp member(peer, domain, swarm_id, member_id) do
    with {:ok, swarm_id} <- Ecto.UUID.cast(swarm_id),
         {:ok, member_id} <- Ecto.UUID.cast(member_id) do
      Repo.one(
        from m in Member,
          join: s in Swarm,
          on: s.id == m.swarm_id,
          where: s.id == ^swarm_id and m.id == ^member_id,
          where: m.peer == ^peer and s.domain == ^domain,
          select: {s, m}
      )
    else
      _odd -> nil
    end
  end

  ## Receiving

  @doc """
  Takes one message of a swarm from the machine `instance` in `domain`
  (`Ontic.Messages.receive_remote/1`). What takes time goes to a job.
  """
  @spec received(map()) :: {:ok, map()} | {:error, String.t()}
  def received(%{instance: peer, domain: domain} = message) do
    if serves(peer, domain) == :ok,
      do: read_in(message),
      else: {:error, "You are in no such swarm."}
  end

  defp read_in(%{instance: peer, domain: domain, message_id: id, text: text}) do
    with true <- is_binary(id) and is_binary(text),
         {:ok, %{"do" => act, "swarm" => swarm_id} = what} <- Jason.decode(text),
         {:ok, swarm_id} <- Ecto.UUID.cast(swarm_id),
         :ok <- take(act, peer, domain, id, Map.put(what, "swarm", swarm_id)) do
      {:ok, %{session_id: nil, target_name: nil, delivery: "taken"}}
    else
      {:error, why} when is_binary(why) -> {:error, why}
      _odd -> {:error, "#{Instances.name()} could not read that message of a swarm."}
    end
  end

  # Here a worker is asked for: the rows first, so an end that comes next finds them.
  defp take("start", peer, domain, id, %{"roster" => [_ | _] = roster, "work" => %{}} = what) do
    own = what["member"]

    # A name that came with an earlier member's start. Only a worker that is still to come
    # starts here, never a conversation that the other machine names.
    to_come =
      from m in Member,
        where: m.target_type == :worker and (is_nil(m.peer) or is_nil(m.target_id))

    keep(peer, domain, what, roster, fn ->
      with :ok <- own(to_come, what["swarm"], own, peer: nil) do
        Oban.insert!(SwarmLinked.new(%{"id" => id, "start" => own, "what" => what}))
        :ok
      end
    end)
  end

  # The thread is here before the machine it left says so, and its move named the swarm.
  defp take("lead", peer, domain, _id, %{"roster" => [_ | _] = roster, "thread" => thread} = what)
       when is_binary(thread) do
    with %Threads.Thread{} = here <- Threads.get(thread),
         true <- Threads.domain(here) == domain,
         true <- Away.brought_swarm?(here, what["swarm"], peer) do
      keep(peer, domain, what, roster, fn ->
        fields = [peer: nil, target_type: :thread, target_id: thread]
        own(Member, what["swarm"], what["member"], fields)
      end)
    else
      _another -> {:error, "You are in no such swarm."}
    end
  end

  defp take("moved", peer, domain, _id, %{"machine" => machine, "thread" => thread} = what)
       when is_binary(machine) and is_binary(thread) do
    machine = known_as(machine, peer)

    with {%Swarm{home: nil, status: :running} = swarm, member} <- coordinator(peer, domain, what),
         :ok <- came_back(machine, thread, domain) do
      {:ok, :ok} =
        Swarms.locked(swarm.id, fn swarm -> {:ok, follow!(swarm, member, machine, thread)} end)

      :ok
    else
      {%Swarm{}, _over} -> :ok
      error -> error
    end
  end

  defp take("add", peer, domain, id, %{"members" => [_ | _], "id" => _} = what) do
    with {%Swarm{}, _member} <- coordinator(peer, domain, what),
         {:ok, _session} <- Ecto.UUID.cast(what["session"]) do
      Oban.insert!(SwarmLinked.new(%{"id" => id, "add" => peer, "what" => what}))
      :ok
    end
  end

  defp take("close", peer, domain, id, %{"status" => status} = what)
       when status in ["finished", "stopped"] do
    with {%Swarm{}, _member} <- coordinator(peer, domain, what) do
      Oban.insert!(SwarmLinked.new(%{"id" => id, "close" => what["swarm"], "what" => what}))
      :ok
    end
  end

  defp take("wake", peer, domain, id, %{"member" => member, "text" => text} = what)
       when is_binary(text) do
    with {:ok, swarm} <- away(peer, domain, what["swarm"]),
         :ok <- reached(swarm, member) do
      Oban.insert!(
        SwarmLinked.new(%{
          "id" => id,
          "wake" => member,
          "text" => text,
          "owner" => what["owner"] == true
        })
      )

      :ok
    end
  end

  defp take("end", peer, domain, id, %{"status" => status, "swarm" => swarm_id} = what)
       when status in ["finished", "stopped"] do
    # Without a row nothing of it is left here to end.
    with %Swarm{} <- Repo.get(Swarm, swarm_id) || :ok,
         {:ok, _swarm} <- away(peer, domain, swarm_id) do
      status = String.to_existing_atom(status)

      # Stopped after it was finished counts, finished after a stop does not.
      from(s in Swarm, where: s.id == ^swarm_id and s.status != :stopped)
      |> Repo.update_all(set: [status: status, ended_at: DateTime.utc_now()])

      deleted? = what["deleted"] == true
      Oban.insert!(SwarmLinked.new(%{"id" => id, "end" => swarm_id, "deleted" => deleted?}))
      :ok
    end
  end

  defp take("post", peer, domain, _id, %{"text" => text, "handles" => handles} = what)
       when is_binary(text) and is_list(handles) do
    with {%Swarm{home: nil} = swarm, member} <-
           member(peer, domain, what["swarm"], what["member"]),
         {:ok, id} <- Ecto.UUID.cast(what["id"]),
         true <- Enum.all?(handles, &is_binary/1) do
      depth = number(what["depth"]) || 0
      shows = Shows.received(what["shows"], peer)

      case Swarms.write(swarm, member, text, handles, depth, shows, id) do
        {:ok, _answer} -> :ok
        {:error, why} -> refused(swarm, member, id, depth, why)
      end
    else
      _none -> {:error, "You are in no such swarm."}
    end
  end

  defp take("seated", peer, domain, _id, %{"ref" => ref} = what) when is_binary(ref) do
    with {swarm, member} <- member(peer, domain, what["swarm"], what["member"]) do
      from(m in Member, where: m.id == ^member.id and is_nil(m.target_id))
      |> Repo.update_all(set: [target_id: ref, updated_at: DateTime.utc_now()])

      Swarms.changed(swarm.id)
      :ok
    else
      nil -> :ok
    end
  end

  # Its handle is free again, and the coordinator hears why.
  defp take("failed", peer, domain, _id, %{"why" => why} = what) when is_binary(why) do
    with {swarm, member} <- member(peer, domain, what["swarm"], what["member"]) do
      failed(swarm, member, why)
    else
      nil -> :ok
    end
  end

  defp take(_act, _peer, _domain, _id, _what),
    do: {:error, "#{Instances.name()} could not read that message of a swarm."}

  # What this machine calls the one that `peer` calls `machine`.
  defp known_as(machine, peer) do
    case MachineNames.find(machine, peer) do
      :here -> Instances.name()
      {:linked, name} -> name
      nil -> machine
    end
  end

  # A thread of this machine leads the swarm again only when it is of the swarm's domain.
  defp came_back(machine, thread, domain) do
    with true <- machine == Instances.name(),
         here = Threads.get(thread),
         true <- here == nil or Threads.domain(here) != domain do
      {:error, "You are in no such swarm."}
    else
      false -> :ok
    end
  end

  # The small row of a swarm whose board is on `peer`, with the names of its members.
  defp keep(peer, domain, what, roster, fun) do
    swarm = %Swarm{id: what["swarm"], goal: what["goal"], domain: domain, home: peer}

    taken =
      Repo.transact(fn ->
        # So `not_started!/3` takes no row away that a next member needs.
        Repo.advisory_lock!("swarm:" <> swarm.id)
        Repo.insert!(swarm, on_conflict: :nothing)

        case Repo.get!(Swarm, swarm.id) do
          %Swarm{home: ^peer, domain: ^domain} ->
            for m <- roster,
                do: Repo.insert!(row(swarm.id, m, what["member"], peer), on_conflict: :nothing)

            with :ok <- fun.() do
              Swarms.changed(swarm.id)
              {:ok, :taken}
            end

          _another ->
            {:error, "That swarm does not belong to #{peer}."}
        end
      end)

    with {:ok, :taken} <- taken, do: :ok
  end

  # Makes the member one of this machine when it is among `members`.
  defp own(members, swarm_id, member_id, fields) do
    from(m in members, where: m.id == ^member_id and m.swarm_id == ^swarm_id)
    |> Repo.update_all(set: fields)
    |> case do
      {1, _} -> :ok
      _none -> {:error, "You are in no such swarm."}
    end
  end

  # A wake reaches a member of that very swarm here, or the thread that led it from here and
  # went on since. The ids that home keeps for its own members name nothing here.
  defp reached(swarm, member_id) do
    with {:ok, id} <- Ecto.UUID.cast(member_id),
         %Member{} = member <- Repo.get_by(Member, id: id, swarm_id: swarm.id),
         true <- member.peer == nil or led_from_here?(swarm, member) do
      :ok
    else
      _none -> {:error, "You are in no such swarm."}
    end
  end

  defp led_from_here?(swarm, %Member{target_type: :thread, target_id: id}) when is_binary(id) do
    thread = Threads.get(id)
    thread != nil and Away.brought_swarm?(thread, swarm.id, swarm.home)
  end

  defp led_from_here?(_swarm, _member), do: false

  # Only the coordinator adds members and ends the swarm.
  defp coordinator(peer, domain, what) do
    case member(peer, domain, what["swarm"], what["member"]) do
      {%Swarm{home: nil}, %Member{role: :coordinator}} = found -> found
      _another -> {:error, "You are in no such swarm."}
    end
  end

  defp row(swarm_id, %{"id" => id, "handle" => handle, "role" => role} = member, own, home) do
    thread = if is_binary(member["thread"]), do: member["thread"]

    %Member{
      id: id,
      swarm_id: swarm_id,
      handle: handle,
      role: String.to_existing_atom(role),
      target_type: if(thread, do: :thread, else: :worker),
      target_id: thread,
      peer: if(id != own, do: home)
    }
  end

  # A swarm whose board is on `peer`.
  defp away(peer, domain, id) do
    case Repo.get(Swarm, id) do
      %Swarm{home: ^peer, domain: ^domain} = swarm -> {:ok, swarm}
      _none -> {:error, "#{Instances.name()} knows no such swarm of #{peer}."}
    end
  end

  defp failed(swarm, member, why) do
    {:ok, _} =
      Swarms.locked(swarm.id, fn swarm ->
        if swarm.status == :running and Repo.reload(member) != nil do
          Repo.delete!(member)

          # copy: agent
          Board.say(swarm.id, "@#{member.handle} did not start on #{member.peer}: #{why}", true)
        end

        {:ok, :told}
      end)

    :ok
  end

  # Wakes the coordinator, wherever it is.
  defp tell_board(swarm_id, text) do
    {:ok, _} =
      Swarms.locked(swarm_id, fn swarm ->
        {:ok, swarm.status == :running && Board.say(swarm_id, text, true)}
      end)
  end

  defp new_members(members) do
    if Enum.all?(members, &match?(%{"handle" => handle} when is_binary(handle), &1)),
      do: {:ok, Enum.map(members, &new_member/1)},
      else: {:error, "Each member needs a handle."}
  end

  defp new_member(given) do
    member =
      for key <- [:handle, :machine | @work],
          is_binary(given[to_string(key)]),
          into: %{},
          do: {key, given[to_string(key)]}

    Map.put(member, :role, if(given["role"] == "reviewer", do: :reviewer, else: :author))
  end

  # Its author wrote it in a turn that is over, so it hears of it in a new one. After the end
  # its machine hears that the swarm is over.
  defp refused(%Swarm{status: :running} = swarm, member, id, depth, why) do
    tell!(member.peer, swarm, "msg-swarm-#{id}-#{depth + 1}", %{
      "do" => "wake",
      "member" => member.id,
      "text" => "Your post is not on the swarm's board. #{why}"
    })

    :ok
  end

  defp refused(_over, _member, _id, _depth, _why), do: :ok

  ## Jobs

  @doc false
  def perform(%{"tell" => peer, "swarm_id" => swarm_id, "id" => id, "what" => what} = args) do
    swarm = Repo.get(Swarm, swarm_id) || gone(args)

    case swarm && send_now(peer, swarm, id, what) do
      nil -> :ok
      :ok -> :ok
      {:error, why} -> later(peer, swarm, what, why)
    end
  end

  def perform(%{"start" => member_id, "what" => what}) do
    member = Repo.get(Member, member_id)
    swarm = member && Repo.get!(Swarm, member.swarm_id)

    if swarm && swarm.status == :running do
      caller =
        Workers.remote_caller(
          {:remote_agent, swarm.home, "coordinator", what["session"], swarm.domain}
        )
        |> Map.merge(%{
          conversation: Starters.cast(what["conversation"]),
          ask?: what["ask"] == true
        })

      work = for key <- @work, value = what["work"][to_string(key)], into: %{}, do: {key, value}
      started(swarm, member, Roster.seat_here(caller, swarm, member, work))
    else
      :ok
    end
  end

  def perform(%{"add" => peer, "what" => what}) do
    swarm = Repo.get!(Swarm, what["swarm"])

    caller =
      {:remote_agent, peer, "coordinator", what["session"], swarm.domain}
      |> Workers.remote_caller()
      |> Map.put(:ask?, what["ask"] == true)

    with {:ok, members} <- new_members(what["members"]),
         {:ok, %{members: answers}} <- Swarms.added(caller, swarm, members) do
      for %{error: why, handle: handle} <- answers,
          do: tell_board(swarm.id, "@#{handle} did not start on #{Instances.name()}: #{why}")
    else
      # copy: agent
      {:error, why} -> tell_board(swarm.id, "Nobody was added to the swarm. #{why}")
    end

    :ok
  end

  def perform(%{"close" => swarm_id, "what" => what}) do
    status = String.to_existing_atom(what["status"])
    # One that is over already stays as it is.
    _ = Swarms.over(Repo.get!(Swarm, swarm_id), status, what["summary"], Workers.owner())
    :ok
  end

  def perform(%{"wake" => member_id, "id" => id, "text" => text} = args) do
    case Repo.get(Member, member_id) do
      # A coordinator whose thread went on from here still gets what was on its way.
      %Member{peer: peer, target_id: target} = member when is_nil(peer) or is_binary(target) ->
        swarm = Repo.get!(Swarm, member.swarm_id)
        Wakes.hand_over(swarm, member, text, id, args["owner"] == true)

      _gone ->
        :ok
    end
  end

  def perform(%{"end" => swarm_id} = args) do
    if swarm = Repo.get(Swarm, swarm_id), do: Swarms.let_go(swarm, Workers.owner())
    if args["deleted"], do: forget!(swarm_id)
    :ok
  end

  # What `tell_without_row!/4` kept of a swarm, enough to send its message.
  defp gone(%{"tell" => peer, "swarm_id" => id, "domain" => domain}),
    do: %Swarm{id: id, home: peer, domain: String.to_existing_atom(domain)}

  defp gone(_args), do: nil

  # The queue is full or the link is off for now. Without a link nobody is left to tell.
  defp later(peer, swarm, what, why) do
    cond do
      Messages.linked?(peer) ->
        {:snooze, @again}

      member = what["do"] == "start" && Repo.get(Member, what["member"]) ->
        failed(swarm, member, why)

      true ->
        :ok
    end
  end

  defp started(swarm, member, %{ref: ref}) do
    # The swarm may have ended while the worker came up.
    if Repo.reload!(swarm).status != :running,
      do: Swarms.let_go(Repo.reload!(swarm), Workers.owner())

    tell!(swarm.home, swarm, "msg-swarm-#{member.id}-seated", %{
      "do" => "seated",
      "member" => member.id,
      "ref" => ref
    })

    :ok
  end

  defp started(swarm, member, %{error: why}) do
    {:ok, _} = Repo.transact(fn -> {:ok, not_started!(swarm, member, why)} end)
    :ok
  end

  # The small row of the swarm goes with its last member here, so nothing shows a swarm as
  # running that has nobody here.
  defp not_started!(swarm, member, why) do
    Repo.advisory_lock!("swarm:" <> swarm.id)

    tell_without_row!(swarm.home, swarm, "msg-swarm-#{member.id}-failed", %{
      "do" => "failed",
      "member" => member.id,
      "why" => why
    })

    own = from m in Member, where: m.swarm_id == ^swarm.id and is_nil(m.peer)

    unless Repo.exists?(own), do: forget!(swarm.id)
  end

  # Takes the small row away, never a board of this machine.
  defp forget!(swarm_id) do
    Repo.delete_all(from s in Swarm, where: s.id == ^swarm_id and not is_nil(s.home))
    Swarms.changed(swarm_id)
  end

  # The id of the message that asks for a member.
  @doc false
  def start_id(member), do: "msg-swarm-#{member.id}-start"
end
