defmodule Ontic.Fleet.Copies.Archive do
  @moduledoc """
  The threads of a retired machine, on the machine that keeps its copies
  (ontic.platform.copy_archive). Each is a thread here, made from the records that are kept, so
  lists, pins and search have it as any other. Its `away` has the state `kept` and the name of
  the machine, and no session starts in it. Its turns are not made here, since what they used
  is counted already.

  A conversation stays packed until somebody reads it (`Ontic.Fleet.Copies.Unpacked`).

  `go_on/1` makes a thread of this machine from one of them, as if it had moved here
  (`Ontic.Threads.Away.arrive/5`).

  While the link with the machine is on, its own threads are in the lists, so `hide/1` archives
  those made here.
  """
  import Ecto.Query, only: [from: 2, where: 3]
  import Ontic.Repo.Dialect, only: [contains: 2, json_text: 2]

  alias Ontic.{Agents, Artifacts, Repo, Threads}
  alias Ontic.Artifacts.{Membership, Versions}
  alias Ontic.Fleet.Copies.{Kept, Retire, Unpacked}
  alias Ontic.Fleet.FactSync.Match
  alias Ontic.Fleet.Store
  alias Ontic.Ontology.Node
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Away, Place, Thread}

  @rows 200

  # What a thread here takes from its record. Where it ran is not here, so that is left out.
  @thread ~w(title description title_source description_source harness profile model effort
             permission service_tier access_program substantive_turns described_turn started_by
             parent_thread_id opener starter_name owner_last_wrote_at settled_at pinned_at archived_at inserted_at
             updated_at)a
  @again ~w(title description title_source description_source settled_at pinned_at archived_at
            owner_last_wrote_at updated_at)a

  @session ~w(kind harness title model effort service_tier access_program profile cwd
              harness_session_id parent_session_id root_session_id handoff_from_id fill compactions
              compactions_total compactions_backfilled_at started_at ended_at inserted_at
              updated_at)a
  @session_again ~w(harness_session_id pointer model effort access_program fill compactions
                    compactions_total compactions_backfilled_at ended_at inserted_at updated_at)a

  @doc "Makes the threads of `machine` here when it is retired. A second time changes what changed."
  @spec put(String.t()) :: :ok
  def put(machine) do
    if at = Retire.at(machine) do
      # Made again from the copies, which can be newer.
      File.rm_rf!(Unpacked.dir(machine))
      here = %{agents: agents(), projects: Match.here([:work, :personal]), at: at}

      machine |> kept("thread") |> Enum.each(&threads(machine, &1, here))
      ids = ids(machine)

      made =
        machine
        |> kept("session")
        |> Enum.reduce(MapSet.new(), &sessions(machine, &1, here, ids, &2))

      machine |> kept("artifact_record") |> Enum.each(&artifacts(machine, &1, here, made))

      # Each list reads all of it at a word about one.
      if id = Enum.at(ids, 0), do: Threads.changed(id)
    end

    :ok
  end

  @doc "Archives the threads made here for `machine`, whose link is on again, and puts their artifacts away."
  @spec hide(String.t()) :: :ok
  def hide(machine) do
    now = DateTime.utc_now()
    open = from t in of(machine), where: is_nil(t.archived_at)
    {count, _rows} = Repo.update_all(open, set: [archived_at: now])

    made =
      from n in Node,
        where: n.kind_key == "artifact" and is_nil(n.retired_at),
        where: json_text(n.props, "kept_from") == ^machine

    if Repo.exists?(made) do
      noted("Artifacts of #{machine}, whose link is on again", fn ->
        Repo.update_all(made, set: [retired_at: now])
      end)
    end

    if count > 0, do: Threads.changed(machine |> ids() |> Enum.at(0))
    :ok
  end

  @doc "`threads` without those of a machine whose own are in the lists, since its link is on."
  @spec shown(Ecto.Query.t()) :: Ecto.Query.t()
  def shown(threads) do
    on = for %{enabled: true, name: name} <- Store.list(), do: name

    where(
      threads,
      [t],
      is_nil(t.away) or json_text(t.away, "state") != "kept" or
        json_text(t.away, "instance") not in ^on
    )
  end

  @doc "The machine `thread` is kept from, or nil."
  @spec machine(map() | nil) :: String.t() | nil
  def machine(%{away: %{"state" => "kept", "instance" => machine}}), do: machine
  def machine(_thread), do: nil

  ## The rows

  defp of(machine) do
    from t in Thread,
      where: json_text(t.away, "state") == "kept" and json_text(t.away, "instance") == ^machine
  end

  defp ids(machine), do: from(t in of(machine), select: t.id) |> Repo.all() |> MapSet.new()

  # The kept records of a kind, a page at a time. The ids are in the order of time.
  defp kept(machine, kind) do
    Stream.unfold("", fn after_key ->
      rows =
        Repo.all(
          from k in Kept,
            where: k.machine == ^machine and k.kind == ^kind and k.key > ^after_key,
            order_by: k.key,
            limit: @rows,
            select: {k.key, k.domain, k.body}
        )

      with [_ | _] <- rows do
        {for({key, domain, body} <- rows, do: {key, domain, Jason.decode!(body)}),
         rows |> List.last() |> elem(0)}
      else
        [] -> nil
      end
    end)
  end

  defp threads(machine, records, here) do
    keys = for {id, _domain, _body} <- records, do: id

    # A thread that is at home here, one that moved there and has the id of its move, stays.
    own =
      Repo.all(from t in Thread, where: t.id in ^keys, select: {t.id, t.away})
      |> Enum.reject(fn {_id, away} -> machine(%{away: away}) == machine end)
      |> MapSet.new(&elem(&1, 0))

    rows =
      for {id, domain, body} <- records, id not in own, not went_on_here?(body) do
        project = project(body["project"], domain, here.projects)
        %{agent: agent, version: version} = agent(body["agent"], here.agents)
        row = fields(Thread, body, @thread)

        Map.merge(row, %{
          id: id,
          domain: domain,
          project_id: project && project.id,
          agent_id: agent.id,
          harness: row.harness || version.harness,
          profile: row.profile || version.profile,
          permission: row.permission || :ask,
          substantive_turns: row.substantive_turns || 0,
          started_by: row.started_by || :owner,
          # What the owner did not pin is among the older ones.
          settled_at: row.settled_at || if(row.pinned_at == nil, do: here.at),
          away: %{"state" => "kept", "instance" => machine, "at" => here.at}
        })
      end

    Repo.insert_all(Thread, rows, on_conflict: {:replace, @again}, conflict_target: :id)
  end

  # Its conversation is in the thread it went on as.
  defp went_on_here?(%{"away" => %{"state" => "gone", "instance" => instance}}),
    do: instance == Ontic.Instances.name()

  defp went_on_here?(_body), do: false

  defp sessions(machine, records, here, threads, made) do
    records =
      for {_id, _domain, %{"kind" => "chat", "thread_id" => thread}} = record <- records,
          thread in threads,
          # A program that this Ontic does not know has no reader here.
          record |> elem(2) |> Map.get("harness") |> Kernel.in(~w(claude codex antigravity grok)),
          do: record

    made = Enum.into(records, made, &elem(&1, 0))

    rows =
      for {id, domain, body} <- records do
        agent = agent(body["agent"], here.agents)
        project = project(body["project"], domain, here.projects)
        row = fields(Session, body, @session)

        Map.merge(row, %{
          id: id,
          thread_id: body["thread_id"],
          domain: domain,
          project_id: project && project.id,
          agent_id: agent.agent.id,
          agent_version_id: agent.version.id,
          profile: row.profile || agent.version.profile,
          parent_session_id: if(row.parent_session_id in made, do: row.parent_session_id),
          root_session_id: if(row.root_session_id in made, do: row.root_session_id),
          handoff_from_id: if(row.handoff_from_id in made, do: row.handoff_from_id),
          status: :ended,
          end_reason: :harness_switched,
          ended_at: row.ended_at || here.at,
          last_visit_at: here.at,
          pointer: Unpacked.pointer(machine, body["harness"], body["harness_session_id"])
        })
      end

    Repo.insert_all(Session, rows, on_conflict: {:replace, @session_again}, conflict_target: :id)
    made
  end

  # Those that a session here made. The path of each is the place of its newest copy, also when
  # there is none: on this machine its own path can be another file.
  defp artifacts(machine, records, here, made) do
    records =
      for {id, domain, body} <- records,
          body["retired_at"] == nil and body["merged_into_id"] == nil,
          # A page its agent wrote for itself is told by where it lay there.
          not Versions.scratch?(Artifacts.facts(body["props"] || %{})),
          by = for(%{"session_id" => s} = m <- body["made"] || [], s in made, do: m),
          by != [],
          do: {id, domain, body, by}

    keys = for {id, _domain, _body, _by} <- records, do: id

    own =
      from(n in Node, where: n.id in ^keys, select: {n.id, n.props})
      |> Repo.all()
      |> Enum.reject(fn {_id, props} -> props["kept_from"] == machine end)
      |> MapSet.new(&elem(&1, 0))

    records = Enum.reject(records, &(elem(&1, 0) in own))
    home = Ontic.Instances.local!().id

    nodes =
      for {id, domain, body, _by} <- records do
        project = project(body["project"], domain, here.projects)
        times = fields(Node, body, [:inserted_at, :updated_at])

        Map.merge(times, %{
          id: id,
          kind_key: "artifact",
          name: body["name"],
          # An artifact of this machine can have the same name.
          name_key: Node.normalize(body["name"]) <> " @" <> machine,
          aliases: [],
          alias_keys: [],
          domain: domain,
          project_id: project && project.id,
          home_instance_id: home,
          props: props(machine, id, body["props"] || %{}),
          retired_at: nil
        })
      end

    if nodes != [] do
      noted("Artifacts of #{machine}, which is retired", fn ->
        Repo.insert_all(Node, nodes,
          on_conflict: {:replace, [:name, :name_key, :props, :retired_at, :updated_at]},
          conflict_target: :id
        )
      end)

      members(for {id, _domain, _body, by} <- records, one <- by, do: {id, one})
    end
  end

  # Each write to the ontology has a change that says why.
  defp noted(reason, write) do
    {:ok, _change} =
      Ontic.Ledger.transact({:system, :runtime}, reason, fn _change -> {:ok, write.()} end)
  end

  defp props(machine, id, props) do
    props = props |> Map.delete("source") |> Map.put("kept_from", machine)

    case props do
      %{"path" => "/" <> _ = path} ->
        sha = newest_artifact(machine, id) || "none"
        %{props | "path" => Unpacked.artifact(machine, id, sha, path)}

      _no_file ->
        props
    end
  end

  defp newest_artifact(machine, id) do
    prefix = "artifact:#{id}:"

    key =
      Repo.one(
        from k in Kept,
          where: k.machine == ^machine and k.kind == "artifact" and contains(k.key, ^prefix),
          order_by: [desc: k.at],
          limit: 1,
          select: k.key
      )

    key && String.replace_prefix(key, prefix, "")
  end

  defp members(made) do
    ids = for {_artifact, %{"session_id" => id}} <- made, uniq: true, do: id

    sessions =
      from(s in Session, where: s.id in ^ids, select: {s.id, map(s, [:agent_id, :project_id])})
      |> Repo.all()
      |> Map.new()

    rows =
      for {artifact, %{"session_id" => id} = one} <- made, %{} = session <- [sessions[id]] do
        Map.merge(session, %{
          id: Ecto.UUID.generate(version: 7),
          artifact_id: artifact,
          session_id: id,
          turn: one["turn"]
        })
      end

    Repo.insert_all(Membership, rows,
      on_conflict: {:replace, [:turn]},
      conflict_target: [:artifact_id, :session_id]
    )
  end

  # A newer Ontic can have written a value that this one does not know. It is left out.
  defp fields(schema, body, names) do
    changes = schema |> struct() |> Ecto.Changeset.cast(body, names) |> Map.fetch!(:changes)
    Map.merge(Map.new(names, &{&1, nil}), changes)
  end

  defp agents do
    agents = Repo.all(from a in Agents.Agent, where: a.kind == :chat and is_nil(a.project_id))
    versions = Agents.current_versions(agents)
    default = Threads.default_agent()

    by_slug =
      for agent <- agents,
          v = versions[agent.id],
          into: %{},
          do: {agent.slug, %{agent: agent, version: v}}

    Map.put(by_slug, :default, %{agent: default, version: Agents.current_version(default)})
  end

  defp agent(%{"slug" => slug}, agents), do: agents[slug] || agents.default
  defp agent(_none, agents), do: agents.default

  # A thread of a work project can be personal. Then the project here would show it at work.
  defp project(%{"slug" => slug, "domain" => of} = project, domain, here) do
    identity = %{"domain" => of, "repo" => project["repo_key"], "slug" => slug}

    with true <- of == to_string(domain),
         {:ok, %{project: project}} <- Match.find(identity, here) do
      project
    else
      _none -> nil
    end
  end

  defp project(_none, _domain, _here), do: nil

  ## Going on

  @doc "What of the conversation of `thread` goes on here: `Ontic.Threads.Away.comes/1`."
  @spec comes(Thread.t()) :: :all | :same_login | :summary | :none
  def comes(%Thread{} = thread) do
    session = Place.last(thread)

    case {Unpacked.kept?(session), session} do
      {_kept?, nil} -> :none
      {true, %{harness: harness}} when harness in [:claude, :antigravity] -> :all
      {true, %{harness: :codex}} -> :same_login
      {true, _grok} -> :summary
      {false, session} -> if(summary(session), do: :summary, else: :none)
    end
  end

  @doc """
  Makes the thread that goes on with `thread` here, and names it in its `away`. Once is enough:
  a second tap answers the same thread.
  """
  @spec go_on(Thread.t()) :: {:ok, Thread.t()} | {:error, String.t()}
  def go_on(%Thread{away: %{"state" => "kept", "instance" => machine}} = thread) do
    # Each tap makes the same id, so two at once make one thread.
    move = move(thread)
    session = thread |> Place.last() |> Unpacked.file()
    project = thread.project_id && Ontic.Projects.get(thread.project_id, as: :owner)

    with {:ok, made} <- Away.arrive(move, pack(thread, session), project, file(session), machine) do
      away = Map.merge(thread.away, %{"move" => move, "slug" => made.id})
      {:ok, _thread} = thread |> Ecto.Changeset.change(away: away) |> Repo.update()
      Threads.changed(thread.id)
      {:ok, made}
    end
  end

  def go_on(_thread), do: {:error, "This thread is not from a retired machine."}

  defp move(%Thread{id: id}) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> = :crypto.hash(:sha256, "goes on " <> id)
    Ecto.UUID.cast!(<<a::48, 8::4, b::12, 2::2, c::62>>)
  end

  defp file(%Session{pointer: %{"external_path" => path}}), do: if(File.regular?(path), do: path)
  defp file(_none), do: nil

  defp pack(thread, session) do
    %{
      "title" => thread.title,
      "description" => thread.description,
      "harness" => to_string(thread.harness),
      "model" => thread.model,
      "effort" => thread.effort && to_string(thread.effort),
      "service_tier" => thread.service_tier,
      "access_program" => thread.access_program,
      "permission" => to_string(thread.permission),
      "domain" => to_string(Threads.domain(thread)),
      "session" =>
        session &&
          %{
            "harness" => to_string(session.harness),
            "model" => session.model,
            "id" => session.harness_session_id,
            "cwd" => session.cwd,
            "started_at" => session.started_at && DateTime.to_iso8601(session.started_at),
            "file" => Unpacked.name(session),
            "summary" => summary(session)
          }
    }
  end

  # The last summary Ontic wrote of it there. The records are text, so each names its session in it.
  defp summary(%Session{id: id, pointer: %{"from" => machine}}) do
    named = ~s("session_id":"#{id}")

    from(k in Kept,
      where: k.machine == ^machine and k.kind == "checkpoint" and contains(k.body, ^named),
      select: k.body
    )
    |> Repo.all()
    |> Enum.map(&Jason.decode!/1)
    |> Enum.filter(&(&1["session_id"] == id and is_binary(&1["summary"])))
    |> Enum.max_by(& &1["inserted_at"], fn -> %{} end)
    |> Map.get("summary")
  end
end
