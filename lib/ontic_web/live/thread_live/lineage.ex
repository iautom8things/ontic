defmodule OnticWeb.ThreadLive.Lineage do
  @moduledoc """
  Reads the lineage of the open thread for the workbench (ontic.web.threads.req.lineage), on
  this machine or a linked one. `now/1` reads what the sidebar draws and asks nobody.
  `record/2` reads what is over, which a linked thread's machine has to say. `doing/1` asks
  every machine for the tool that each running one is in.
  """
  alias Ontic.Fleet.{Remote, Starters, Store}
  alias Ontic.Threads.Lineage
  alias Ontic.Workers.Server
  alias OnticWeb.{DomainFocus, RailList, RailPeers}
  alias OnticWeb.Live.Shell
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.RemoteActivity

  @active ~w(starting running waiting)
  @kinds ~w(chat thread worker helper flow)a
  @harnesses ~w(claude codex antigravity grok)a
  @waits ~w(queued snoozed working)a
  @modes ~w(sequential parallel fan_out_join)a
  @phases ~w(pending running completed failed cancelled)a
  @linked_max 100
  # How far back a machine reads for a link.
  @linked_back 2_000
  @doing_max 50

  @typedoc "The open thread: its key here, or its machine and slug there."
  @type place :: String.t() | {String.t(), String.t()}

  @doc """
  Who started `place` and what it started that is not over, with what each does now, and the
  workers on other machines that are `over`. `threads` are `Shell.threads/0`'s.
  """
  @spec now(%{place: place(), threads: map(), focus: DomainFocus.focus()}) :: map()
  def now(%{place: place, threads: threads, focus: focus}) do
    peers = Store.list()
    agents = peers |> Remote.agents() |> RailPeers.put_started()
    workers = Remote.workers(peers)
    key = key(place, agents)

    sections =
      for {group, _label} <- Shell.groups() do
        {group,
         threads |> Map.get(group, []) |> DomainFocus.split(focus, & &1[:domain]) |> elem(0)}
      end

    rows = RailList.placed(sections, RailPeers.peer_rows(agents, [], focus), focus)
    found = Lineage.for_thread(key, rows)
    {away, over} = away(key, workers, found, focus)

    {busy, rest} = Enum.split_with(away, &(&1.presence in [:working, :waiting, :queued]))

    found
    |> Map.update!(:running, &put_tools(&1 ++ busy, workers))
    |> Map.update!(:idle, &(&1 ++ rest))
    |> Map.merge(%{key: key, over: over})
  end

  defp key({machine, slug}, agents) do
    case Enum.find(agents, &(&1.instance == machine and &1.slug == slug)) do
      %{peer_key: "" <> _ = key} -> machine <> ":" <> key
      _helper_or_older -> machine <> ":helper:" <> slug
    end
  end

  defp key(key, _agents), do: key

  # The workers started from here that have no row: the ones that wait for a place there, and
  # the ones that are over. Another machine's thread says so itself.
  defp away(key, workers, found, focus) do
    drawn = MapSet.new(found.running ++ found.idle, & &1.key)

    rest =
      for w <- workers,
          DomainFocus.matches?(w.domain, focus),
          not MapSet.member?(drawn, w.instance <> ":worker:" <> w.ref),
          do: w

    starters = Starters.of(for w <- rest, do: {w.instance, w.ref})
    own = for w <- rest, starters[{w.instance, w.ref}] == key, do: w
    {live, over} = Enum.split_with(own, &(&1.state in ["queued", "idle" | @active]))
    {Enum.map(live, &live/1), Enum.map(over, &over/1)}
  end

  defp live(%{down: true} = w), do: %{member(w) | presence: :off}
  defp live(%{state: "queued"} = w), do: %{member(w) | presence: :queued, since: w.at}
  defp live(%{state: "idle"} = w), do: %{member(w) | presence: :idle}
  defp live(%{state: "waiting"} = w), do: %{member(w) | presence: :waiting}
  defp live(w), do: %{member(w) | presence: :working}

  defp over(w), do: %{member(w) | outcome: word(w), at: w.at}

  defp word(%{failure: %{why: why}}) when is_binary(why), do: String.capitalize(why)
  defp word(%{state: "merged"}), do: "Merged"
  defp word(%{state: "stopped"}), do: "Stopped"
  defp word(_ended), do: "Finished"

  defp member(w) do
    %{
      key: w.instance <> ":worker:" <> w.ref,
      kind: :worker,
      name: w.title,
      host: w.instance,
      harness: w.harness,
      model: nil,
      presence: nil,
      since: nil,
      outcome: nil,
      at: nil,
      path: Remote.thread_path(w.instance, w.ref)
    }
  end

  # What each worker does now, in the words its own page has.
  defp put_tools(members, workers) do
    refs = for %{kind: :worker, host: nil, key: "worker:" <> ref} <- members, do: ref
    here = if refs == [], do: %{}, else: Server.last_actions(refs)
    there = Map.new(workers, &{&1.instance <> ":worker:" <> &1.ref, &1.last_action})

    for member <- members do
      tool =
        with %{presence: :working, kind: :worker, key: key} <- member do
          case here[String.replace_prefix(key, "worker:", "")] do
            {verb, object} -> String.trim("#{verb} #{object}")
            nil -> there[key]
          end
        else
          _no_worker -> nil
        end

      Map.put(member, :tool, tool)
    end
  end

  @doc """
  What the working ones of `members` do now, by `id/1`. A worker's row says it already. A
  machine on an older Ontic or out of reach says nothing.
  """
  @spec doing([map()]) :: %{{String.t() | nil, String.t()} => String.t()}
  def doing(members) do
    ids =
      for %{presence: :working, kind: kind} = m <- members,
          kind not in [:worker, :flow],
          do: id(m)

    ids
    |> Enum.uniq()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Task.async_stream(fn {host, keys} -> {host, doing(host, Enum.take(keys, @doing_max))} end,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, {host, doing}} ->
      for {key, words} <- doing, do: {{host, key}, words}
    end)
    |> Map.new()
  end

  defp doing(nil, keys), do: Lineage.doing(keys)

  defp doing(machine, keys) do
    case Remote.get_doing(machine, keys) do
      {:ok, %{"doing" => %{} = doing}} -> for {key, words} <- doing, text(words), do: {key, words}
      _older_or_away -> []
    end
  end

  @doc "A member's machine and its key there, however the row that names it writes the key."
  @spec id(map()) :: {String.t() | nil, String.t()}
  def id(%{host: nil, key: key}), do: {nil, key}
  def id(%{host: host, key: key}), do: {host, String.replace_prefix(key, host <> ":", "")}

  @doc """
  What the button on a row of `place` does: "stop" or, for a stuck one, "dismiss" to a worker, by
  its machine and its ref there, or Cancel to a flow, by its id. A flow runs where its thread does, so one of another machine has none. Nil too for one that
  is over, that is out of reach, or that Ontic there cannot cancel from here.
  """
  @spec stop(map(), place()) ::
          {String.t(), String.t() | nil, String.t()} | {:flow, String.t()} | nil
  def stop(%{outcome: nil, presence: presence} = member, place) when presence != :off do
    machine = with {machine, _slug} <- place, do: machine, else: (_key -> nil)

    case id(member) do
      {host, "worker:" <> ref} -> {if(presence == :stuck, do: "dismiss", else: "stop"), host, ref}
      {^machine, "flow:" <> id} -> if member[:stop?] != false, do: {:flow, id}
      _another -> nil
    end
  end

  def stop(_member, _place), do: nil

  @doc "What `doing/1` answers a link that reads by `only`."
  @spec doing_json([String.t()], Scope.reach()) :: map()
  def doing_json(keys, only),
    do: %{"doing" => keys |> Enum.take(@doing_max) |> Lineage.doing(only)}

  @typedoc "What is over here and on the linked thread's machine, and both together for the section."
  @type record :: map()

  @doc """
  The newest page of what is over, of `place` with `key` (`now/1`), with who started it when no
  row says so. A linked thread's machine adds what it has, and one on an older Ontic or out of
  reach adds nothing. `put/2` takes it.
  """
  @spec newest(map()) :: {:newest, map()}
  def newest(%{place: place} = asked),
    do: {:newest, %{here: here(asked, 0), there: there(place, 0)}}

  @doc "The page after what `record` holds, here and there."
  @spec further(map(), record()) :: {:further, map()}
  def further(%{place: place} = asked, record),
    do:
      {:further, %{here: here(asked, held(record.here)), there: there(place, held(record.there))}}

  defp held(nil), do: 0
  defp held(part), do: length(part.completed)

  defp here(%{key: key, focus: focus}, skip) do
    key
    |> Lineage.record(only: DomainFocus.wall(focus), limit: skip + Lineage.page())
    |> Map.update!(:completed, &Enum.drop(&1, skip))
    |> Map.merge(%{native: [], end?: false})
  end

  # An older Ontic skips none, so the first #{@linked_max} are asked for from the newest on.
  defp there({machine, slug}, skip) do
    {limit, skip} =
      if skip + Lineage.page() <= @linked_max,
        do: {skip + Lineage.page(), 0},
        else: {Lineage.page(), skip}

    with {:ok, json} <- Remote.get_lineage(machine, slug, limit, skip) do
      json
      |> from_json(machine)
      |> Map.update!(:waiting, &put_stops(&1, machine))
      |> Map.update!(:completed, &put_stops(&1, machine))
      |> Map.put(:end?, false)
    else
      _older_or_away -> nil
    end
  end

  defp there(_local, _skip), do: nil

  @doc """
  `record` with a page that `newest/1` or `further/2` read. The rows below the newest page stay as
  they were read, so a look at what is new asks for one page however many are open.
  """
  @spec put(record() | nil, {:newest | :further, map()}) :: record()
  def put(nil, {_page, parts}), do: joined(parts)

  def put(record, {page, parts}) do
    take = if page == :newest, do: &put_newest/2, else: &put_further/2
    joined(Map.new([:here, :there], &{&1, take.(record[&1], parts[&1])}))
  end

  # A machine that gave no answer keeps what it said before.
  defp put_newest(was, nil), do: was
  defp put_newest(nil, now), do: now

  defp put_newest(was, now) do
    %{
      now
      | completed: now.completed ++ below(was.completed, now.completed),
        end?: was.end? and was.total == now.total
    }
  end

  defp put_further(was, nil), do: was
  defp put_further(nil, now), do: now

  # Where no new row comes there is no more.
  defp put_further(was, now) do
    keys = MapSet.new(was.completed, & &1.key)
    new = Enum.reject(now.completed, &(&1.key in keys))
    %{was | completed: was.completed ++ new, total: now.total, end?: new == []}
  end

  # The rows older than the newest page. After more than a page ended at once there would be a
  # hole between them, so they are read again with More.
  defp below(was, newest) do
    keys = MapSet.new(newest, & &1.key)

    if length(newest) >= Lineage.page() and Enum.any?(was, &(&1.key in keys)) do
      last = List.last(newest)
      Enum.filter(was, &(&1.key not in keys and unix(&1.at) <= unix(last.at)))
    else
      []
    end
  end

  defp unix(nil), do: 0
  defp unix(at), do: DateTime.to_unix(at, :microsecond)

  defp joined(%{here: here, there: there}) do
    parts = Enum.reject([there, here], &is_nil/1)

    %{
      here: here,
      there: there,
      parent: Enum.find_value(parts, & &1.parent),
      waiting: Enum.flat_map(parts, & &1.waiting),
      completed: Enum.flat_map(parts, & &1.completed),
      native: Enum.flat_map(parts, & &1.native),
      total: parts |> Enum.map(& &1.total) |> Enum.sum(),
      more?: Enum.any?(parts, &(not &1.end? and &1.total > length(&1.completed)))
    }
  end

  # An older Ontic there takes no Cancel from here.
  defp put_stops(members, machine) do
    flows = if peer = Store.get(machine), do: Remote.flows(peer), else: []
    known = Map.new(flows, &{"flow:" <> &1.id, &1})

    for member <- members do
      flow = known[elem(id(member), 1)]

      if member.kind == :flow,
        do: Map.merge(member, %{stop?: flow != nil and flow.can_cancel?, card?: flow != nil}),
        else: member
    end
  end

  @doc """
  Where the full card of a flow stands, with the output of each step, or nil. One of another
  machine has a card here while that machine's list names it.
  """
  @spec card(map()) :: String.t() | nil
  def card(%{kind: :flow} = member) do
    case id(member) do
      {nil, "flow:" <> id} ->
        "/workers?" <> URI.encode_query(flow: id)

      {host, "flow:" <> id} ->
        if member[:card?], do: "/workers?" <> URI.encode_query(instance: host, flow: id)
    end
  end

  ## Over a link

  @doc """
  What this machine's record says of a thread, as JSON for a link that reads by `reach`
  (`OnticWeb.Peer.Scope.reach/1`). `native` are what its last turn's own subagents left. `skip` leaves out so many
  of the newest that are over, which the link has.
  """
  @spec to_json(String.t(), pos_integer(), Scope.reach(), [map()], non_neg_integer()) :: map()
  def to_json(key, limit, reach, native, skip \\ 0) do
    skip = min(skip, @linked_back)
    limit = min(limit, @linked_max)
    record = Lineage.record(key, linked: true, only: reach || :all, limit: skip + limit)

    %{
      "parent" => record.parent && member_json(record.parent),
      "waiting" => Enum.map(record.waiting, &member_json/1),
      "completed" => record.completed |> Enum.drop(skip) |> Enum.map(&member_json/1),
      "total" => record.total,
      "native" => native
    }
  end

  defp member_json(member) do
    member
    |> Map.take(~w(key kind name harness model presence since outcome at mode)a)
    |> Map.put(:slug, member.path && String.replace_prefix(member.path, "/chat/", ""))
    |> Map.reject(fn {_field, value} -> is_nil(value) end)
    |> put_phases(member[:phases])
  end

  defp put_phases(json, nil), do: json

  defp put_phases(json, phases) do
    phases =
      for phase <- phases,
          do: %{
            name: phase.name,
            state: phase.state,
            members: Enum.map(phase.members, &member_json/1)
          }

    Map.put(json, :phases, phases)
  end

  defp from_json(json, machine) do
    completed = members(json["completed"], machine)
    total = json["total"]

    %{
      parent: json["parent"] |> List.wrap() |> members(machine) |> List.first(),
      waiting: members(json["waiting"], machine),
      completed: completed,
      total: if(is_integer(total), do: max(total, length(completed)), else: length(completed)),
      native: RemoteActivity.rows(json["native"])
    }
  end

  defp members(rows, machine) when is_list(rows) do
    for %{"key" => key, "name" => name} = row when is_binary(key) and is_binary(name) <- rows do
      slug = text(row["slug"])

      %{
        key: machine <> ":" <> key,
        kind: atom(row["kind"], @kinds) || :thread,
        name: name,
        host: machine,
        harness: atom(row["harness"], @harnesses),
        model: text(row["model"]),
        presence: atom(row["presence"], @waits),
        since: time(row["since"]),
        outcome: text(row["outcome"]),
        at: time(row["at"]),
        path: slug && Remote.thread_path(machine, slug)
      }
      |> from_phases(row, machine)
    end
  end

  defp members(_none, _machine), do: []

  defp from_phases(member, %{"phases" => [_ | _] = phases} = row, machine) do
    phases =
      for %{"name" => "" <> _ = name} = phase <- phases do
        %{
          name: name,
          state: atom(phase["state"], @phases) || :pending,
          members: members(phase["members"], machine)
        }
      end

    Map.merge(member, %{mode: atom(row["mode"], @modes), phases: phases})
  end

  defp from_phases(member, _row, _machine), do: member

  defp atom(value, allowed), do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp text(value), do: if(is_binary(value) and value != "", do: value)

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _none -> nil
    end
  end

  defp time(_none), do: nil
end
