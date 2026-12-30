defmodule OnticWeb.ThreadLive.Lineage do
  @moduledoc """
  Reads the lineage of the open thread for the workbench (ontic.web.threads.req.lineage), on
  this machine or a linked one. `now/1` reads what the sidebar draws and asks nobody.
  `record/2` reads what is over, which a linked thread's machine has to say.
  """
  alias Ontic.Fleet.{Remote, Starters, Store}
  alias Ontic.Threads.Lineage
  alias Ontic.Workers.Server
  alias OnticWeb.{DomainFocus, RailList, RailPeers}
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.RemoteActivity

  @active ~w(starting running waiting)
  @kinds ~w(chat thread worker helper flow)a
  @harnesses ~w(claude codex antigravity grok)a
  @waits ~w(queued snoozed working)a
  @linked_max 100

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

    found
    |> Map.update!(:running, &put_tools(&1 ++ away, workers))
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
  What is over, of `place` with `key` (`now/1`): the newest `limit` of `total`, with who started
  it when no row says so. A linked thread's machine adds what it has, and one on an older Ontic
  or out of reach adds nothing.
  """
  @spec record(map(), keyword()) :: map()
  def record(%{place: place, key: key, focus: focus}, limit: limit) do
    here = Lineage.record(key, only: DomainFocus.wall(focus), limit: limit)

    with {machine, slug} <- place,
         {:ok, json} <- Remote.get_lineage(machine, slug, limit) do
      there = from_json(json, machine)

      %{
        parent: there.parent || here.parent,
        waiting: here.waiting ++ there.waiting,
        completed: here.completed ++ there.completed,
        total: here.total + there.total,
        native: there.native
      }
    else
      _local_or_silent -> Map.put(here, :native, [])
    end
  end

  ## Over a link

  @doc """
  What this machine's record says of a thread, as JSON for a link that serves `only` one domain,
  or all with nil. `native` are what its last turn's own subagents left.
  """
  @spec to_json(String.t(), pos_integer(), atom() | nil, [map()]) :: map()
  def to_json(key, limit, only, native) do
    opts = [linked: true, only: only || :all, limit: min(limit, @linked_max)]
    record = Lineage.record(key, opts)

    %{
      "parent" => record.parent && member_json(record.parent),
      "waiting" => Enum.map(record.waiting, &member_json/1),
      "completed" => Enum.map(record.completed, &member_json/1),
      "total" => record.total,
      "native" => native
    }
  end

  defp member_json(member) do
    member
    |> Map.take(~w(key kind name harness model presence since outcome at)a)
    |> Map.put(:slug, member.path && String.replace_prefix(member.path, "/chat/", ""))
    |> Map.reject(fn {_field, value} -> is_nil(value) end)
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
    end
  end

  defp members(_none, _machine), do: []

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
