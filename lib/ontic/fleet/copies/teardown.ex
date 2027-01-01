defmodule Ontic.Fleet.Copies.Teardown do
  @moduledoc """
  Whether this temporary machine can be torn down (ontic.platform.copy_teardown): what
  `Ontic.Fleet.Copies.Check` says of its files and records, and what else would end with it.

    * `waits` is what goes on by itself: turns that run, messages on their way to another
      machine, facts and usage that the other machine takes next.
    * `lost` is what would be lost, in groups, with what it is and why: what nobody copies, and
      what waits for the owner or for work to start again.

  It is `:safe` only when both are empty. What was deleted here before it could be copied is
  `gone` and apart, since the end of the machine loses nothing of it. It only reads.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.{Copies, FactSync, Outbox, Remote, Store}

  alias Ontic.Fleet.Copies.{
    Check,
    Commits,
    Folders,
    Inventory,
    KeptFile,
    Own,
    Preparing,
    Receipts
  }

  alias Ontic.Fleet.FactSync.Match
  alias Ontic.{Pending, Projects, Repo, Stamp}
  alias Ontic.Ontology.Fact
  alias Ontic.Ops.Quiet
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @typedoc """
  One group. `about` is what it is of: a domain, a folder, a machine, a project or a hold.
  `items` are the files or branches, when it is of such.
  """
  @type group :: %{
          optional(:push) => :running | String.t() | nil,
          kind: atom(),
          about: term(),
          count: pos_integer(),
          bytes: non_neg_integer(),
          words: String.t(),
          items: [Inventory.item() | Commits.item()]
        }

  @type status :: %{
          state: :off | :copying | :would_lose | :safe,
          at: DateTime.t(),
          since: DateTime.t() | nil,
          to: [String.t()],
          left: %{files: non_neg_integer(), bytes: non_neg_integer(), records: non_neg_integer()},
          read: %{done: non_neg_integer(), bytes: non_neg_integer()},
          waits: [group()],
          lost: [group()],
          gone: non_neg_integer(),
          looking: boolean(),
          kept: %{conversations: non_neg_integer(), artifacts: non_neg_integer()}
        }

  @doc """
  How it stands now. `:off` unless this machine is being prepared.

  Files are looked at each time, but Git only once a minute. With `since` no older look at Git
  counts: until a look that began after it is done, this is `:copying`, and `looking` says that
  nothing else is left.
  """
  @spec status(DateTime.t() | nil) :: status()
  def status(since \\ nil) do
    check = Check.status()
    on? = Preparing.on?() and check.state != :off

    status = %{
      state: :off,
      at: check.at,
      since: Preparing.since(),
      to: to(),
      left: check.left,
      read: check.read,
      waits: [],
      lost: [],
      gone: length(check.gone),
      looking: false,
      kept: check.kept
    }

    if on?, do: status |> judge(check) |> fresh(check, since), else: status
  end

  defp fresh(status, _check, nil), do: status

  defp fresh(status, %{looked_at: at}, since) do
    if at != nil and not DateTime.before?(at, since) do
      status
    else
      :ok = Check.look(since)
      again(status)
    end
  end

  defp again(%{state: :copying} = status), do: status

  defp again(status) do
    words = "Ontic looks once more for commits and files that are only here."
    %{status | state: :copying, looking: true, waits: [group(:commits, nil, 1, words)], lost: []}
  end

  defp judge(status, check) do
    {facts_wait, facts_lost} = facts()
    {sent, parked} = outbox()
    waits = running() ++ sent ++ facts_wait ++ machines(check) ++ unread(check.commits)

    lost =
      commits(check.commits || [], check.pushes) ++
        files(check.lost) ++
        domains() ++
        holds() ++
        parked ++
        unsent() ++
        live() ++
        alone(check) ++
        facts_lost ++
        facts_alone() ++
        kept_here()

    state =
      cond do
        check.state == :copying or waits != [] -> :copying
        lost != [] -> :would_lose
        true -> :safe
      end

    %{status | state: state, waits: waits, lost: lost}
  end

  ## What goes on by itself

  defp running do
    for words <- Quiet.report().waiting_on, do: group(:running, nil, 1, words <> ".")
  end

  # One that is away can take nothing, so its line says only that.
  defp machines(check) do
    open? = check.left.files > 0 or check.left.records > 0

    for name <-
          Enum.uniq(
            check.waits_for ++
              check.usage_waits_for ++
              check.older ++ untold(check) ++ if(open?, do: to(), else: [])
          ),
        group = machine(name, Store.get(name), check),
        do: group
  end

  defp machine(name, peer, check) do
    cond do
      peer != nil and Remote.down?(peer) ->
        heard = if at = Remote.heard_at(peer), do: " Last heard #{Stamp.ago(at)}."
        group(:away, name, 1, "#{name} is away.#{heard}")

      name in check.older ->
        words =
          "#{name} runs an older Ontic, which cannot keep everything from here, such as the titles of threads."

        group(:older, name, 1, "Update #{name} first. #{words}")

      name in check.waits_for ->
        group(:check, name, 1, "#{name} has yet to read its copies.")

      name in check.usage_waits_for ->
        group(:usage, name, 1, "#{name} has yet to take what the last turns used.")

      name in untold(check) ->
        group(:untold, name, 1, "#{name} has yet to say which projects and agents it has.")

      true ->
        nil
    end
  end

  defp to, do: Copies.keepers() |> Map.values() |> List.flatten() |> Enum.uniq()

  defp unread(nil),
    do: [
      group(:commits, nil, 1, "Ontic has yet to look for commits and files that are only here.")
    ]

  defp unread(_items), do: []

  ## What only Git and the folders of agents have

  defp commits(items, pushes) do
    # What was picked since that look goes with the files.
    picked = Folders.picked()

    items
    |> Enum.reject(&(&1.kind == :folder and &1.name in picked))
    |> without_copied(picked)
    |> Enum.group_by(&{&1.repo, &1.kind})
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {{repo, kind}, items} ->
      count = if kind == :stash, do: String.to_integer(hd(items).name), else: length(items)
      bytes = items |> Enum.map(&Map.get(&1, :bytes, 0)) |> Enum.sum()
      names = if kind == :folder, do: size(bytes), else: names(items)
      words = git(kind, repo, count, names)
      push = if kind == :branch, do: pushes[repo]
      %{group(kind, repo, count, words) | items: items, bytes: bytes} |> Map.put(:push, push)
    end)
  end

  # A checkout without a remote goes with its folder, and the files say until that is done or why
  # not. Another worktree of it is not in there.
  defp without_copied(items, []), do: items

  defp without_copied(items, _picked) do
    alone = Folders.alone()

    Enum.reject(items, fn item ->
      item.repo in alone and
        (item.kind in [:branch, :detached, :stash] or
           (item.kind == :changes and item.name == item.repo))
    end)
  end

  defp names(items) do
    {first, more} = Enum.split(items, 3)
    first = Enum.map_join(first, ", ", & &1.name)
    if more == [], do: first, else: "#{first} and #{length(more)} more"
  end

  defp git(:branch, repo, 1, name),
    do: "1 branch of #{repo} has commits that are only here: #{name}."

  defp git(:branch, repo, n, names),
    do: "#{n} branches of #{repo} have commits that are only here: #{names}."

  defp git(:detached, _repo, _n, folders),
    do: "Commits that are only here, on no branch, in #{folders}."

  defp git(:changes, _repo, _n, folders), do: "Changes that are not committed in #{folders}."

  defp git(:stash, repo, n, _names),
    do: "#{n} #{if n == 1, do: "stash", else: "stashes"} in #{repo}."

  defp git(:folder, _agents, n, size),
    do: "#{n(n, "folder")} where agents keep files of their own, #{size}."

  defp git(:folder_name, _agents, _n, folders),
    do: "Ontic cannot copy a folder of agents with such a name: #{folders}."

  defp git(:unread, _repo, _n, folders), do: "Git could not say what is only here in #{folders}."

  ## What nobody copies

  defp files(lost) do
    lost
    |> Enum.group_by(&{&1.why, about(&1)})
    |> Enum.sort_by(fn {{why, about}, _items} -> {why, inspect(about)} end)
    |> Enum.map(fn {{why, about}, items} ->
      count = length(items)
      bytes = items |> Enum.map(& &1.size) |> Enum.sum()
      words = words(why, about, count)
      %{group(why, about, count, words) | bytes: bytes, items: items}
    end)
  end

  defp about(%{why: :uncovered, domain: domain}), do: domain
  defp about(%{why: :unknown} = item), do: item[:place]
  defp about(%{why: :failed, words: words}), do: words
  defp about(_item), do: nil

  defp words(:uncovered, domain, n),
    do: "#{n(n, "#{label(domain)} file")}. No linked machine keeps #{label(domain)} from here."

  defp words(:unknown, "antigravity", n),
    do:
      "#{n(n, "conversation")} with Antigravity from outside Ontic. " <>
        "Ontic does not know if they are work or personal."

  defp words(:unknown, "/" <> _ = folder, n),
    do:
      "#{n(n, "conversation")} in #{folder} from outside Ontic. " <>
        "Ontic does not know if they are work or personal."

  defp words(:unknown, _none, n),
    do: "#{n(n, "file")} of which Ontic does not know if they are work or personal."

  defp words(:large, _none, n), do: "#{n(n, "file")} too large to be copied."

  defp words(:closed, _none, n),
    do:
      "Files that Claude saved beside #{n(n, "conversation")}, such as links, which are not copied."

  defp words(:lost_there, _none, n),
    do: "#{n(n, "file")} that the other machine had and lost. They are not here any more either."

  defp words(:failed, why, n), do: "#{n(n, "file")} could not be copied. #{why}"

  # Records alone name no file, so a domain is listed once here when it has no files.
  defp domains do
    for domain <- (Copies.unheard() == [] && Copies.uncovered()) || [],
        sessions = Repo.aggregate(from(s in Session, where: s.domain == ^domain), :count),
        # A thread that never ran has a title too.
        count = if(sessions > 0, do: sessions, else: Receipts.all(domain)),
        count > 0 do
      what =
        if sessions > 0,
          do: "What #{n(count, "#{label(domain)} session")} used and did. ",
          else: "#{n(count, "#{label(domain)} record")}, such as the title of a thread. "

      words = what <> "No linked machine keeps #{label(domain)} from here."
      group(:uncovered_sessions, domain, count, words)
    end
  end

  # Copies are of no session here, so nobody else has those that this machine keeps for others.
  defp kept_here do
    for {machine, bytes} <- KeptFile.by_machine(Ontic.Fleet.Copies.Files.kinds()) do
      words = "The copies of #{machine} that this machine keeps, #{size(bytes)}."
      %{group(:kept_here, machine, 1, words) | bytes: bytes}
    end
  end

  ## What waits for the owner, or for work to start again

  defp holds do
    for item <- Pending.list_open(DateTime.utc_now(), kind: :hold),
        do: group(:hold, item.id, 1, "It waits for your answer: #{item.summary}")
  end

  defp outbox do
    rows =
      Repo.all(
        from o in Outbox,
          where: o.status == :queued,
          group_by: [o.target_instance, is_nil(o.next_attempt_at)],
          select: {o.target_instance, is_nil(o.next_attempt_at), count(o.id)}
      )

    {for {name, parked?, count} <- rows, not yes?(parked?) do
       group(:outbox, name, count, "#{n(count, "message")} on the way to #{name}.")
     end,
     for {name, parked?, count} <- rows, yes?(parked?) do
       words = "#{n(count, "message")} to #{name}, which you have yet to allow."
       group(:outbox_parked, name, count, words)
     end}
  end

  # SQLite answers 1.
  defp yes?(value), do: value in [true, 1]

  defp unsent do
    messages =
      Repo.one(
        from r in Inbox.Row,
          join: s in Session,
          on: s.id == r.session_id,
          where: is_nil(r.delivered_at) and not is_nil(r.text) and s.status != :ended,
          select: count(r.id)
      ) + kept()

    workers = Repo.aggregate(from(w in Worker, where: w.status == :queued), :count)

    some(:message, messages, "#{n(messages, "message")} to agents here, which wait meanwhile.") ++
      some(:worker, workers, "#{n(workers, "worker")} in the queue, not started yet.")
  end

  # The owner's messages that no session has yet (`OnticWeb.ThreadLive.Kept`).
  defp kept do
    Repo.one(
      from j in Oban.Job,
        where: j.worker == "OnticWeb.ThreadLive.Kept",
        where: j.state in ["available", "scheduled", "retryable", "executing"],
        select: count(j.id)
    )
  end

  defp some(_kind, 0, _words), do: []
  defp some(kind, count, words), do: [group(kind, nil, count, words)]

  ## What ends with the machine, and what only it has

  defp live do
    %{watches: watches, routines: routines, subscriptions: subscriptions, for_others: others} =
      Own.live()

    named(:watches, watches, fn n, names ->
      "#{n(n, "timer or watch", "timers and watches")} that still #{if n == 1, do: "runs", else: "run"} here: #{names}."
    end) ++
      named(:routines, routines, fn n, names ->
        "#{n(n, "routine")} that only this machine runs: #{names}."
      end) ++
      named(:subscriptions, subscriptions, fn n, names ->
        "#{n(n, "subscription")} to events that #{if n == 1, do: "ends", else: "end"} here: #{names}."
      end) ++
      named(:for_others, others, fn n, names ->
        "#{n(n, "subscription")} of other machines that this one reads with its login: #{names}."
      end)
  end

  # Nothing is said to be only here before each machine that keeps copies told what it has.
  defp untold(check), do: to() -- Map.keys(check.has)

  defp alone(check) do
    if untold(check) == [] do
      %{projects: projects, agents: agents, changed: changed, suites: suites} =
        Own.alone(Copies.keepers(), check.has)

      named(:projects, projects, fn n, names ->
        "#{n(n, "project")} that only this machine has, with the agents and their instructions: #{names}."
      end) ++
        named(:agents, agents, fn n, names ->
          "#{n(n, "agent")} that only this machine has, with the instructions: #{names}."
        end) ++
        named(:changed, changed, fn n, names ->
          "#{n(n, "agent")} whose instructions differ here: #{names}."
        end) ++
        named(:suites, suites, fn n, names ->
          "#{n(n, "eval suite")} with results that only this machine has: #{names}."
        end)
    else
      []
    end
  end

  defp named(_kind, [], _words), do: []

  defp named(kind, all, words) do
    items = for name <- all, do: %{name: name}
    count = length(all)
    [%{group(kind, nil, count, words.(count, names(items))) | items: items}]
  end

  ## Facts

  defp facts do
    keepers = Copies.keepers()
    projects = Map.new(Projects.list(include_archived: true), &{&1.id, &1})

    counts =
      Repo.all(
        from f in Fact,
          where: not is_nil(f.project_id),
          group_by: f.project_id,
          select: {f.project_id, count(f.id), max(f.updated_at)}
      )

    told =
      for {id, count, changed} <- counts,
          project = projects[id],
          names = Map.get(keepers, project.domain, []),
          names != [] do
        standing = FactSync.standing(id)

        names
        |> Enum.map(fn name ->
          stands(Enum.find(standing, &(&1.machine == name)), name, project, count, time(changed))
        end)
        |> best(project, hd(names))
      end

    told = List.flatten(told)
    Enum.split_with(told, &(&1.kind == :facts))
  end

  # Facts of no project go to no other machine. What Ontic wrote about an artifact is told by the
  # artifact's own record, which is copied.
  defp facts_alone do
    subjects =
      Repo.all(
        from f in Fact,
          join: n in assoc(f, :subject),
          where: is_nil(f.project_id) and is_nil(f.retired_at) and f.status != :replaced,
          where: not (n.kind_key == "artifact" and f.predicate in ["made_by", "made_in"]),
          order_by: [desc: f.inserted_at, asc: n.name],
          select: n.name
      )

    count = length(subjects)
    belong = if count == 1, do: "belongs", else: "belong"

    for group <-
          named(:facts_alone, Enum.uniq(subjects), fn _n, names ->
            "#{n(count, "fact")} that #{belong} to no project, and only facts of projects are shared: #{names}."
          end),
        do: %{group | count: count}
  end

  # One machine that has them all is enough.
  defp best(all, project, name) do
    cond do
      :same in all ->
        []

      :waits in all ->
        group(:facts, project.slug, 1, "#{name} has yet to take the facts of #{project.name}.")

      true ->
        hd(all)
    end
  end

  defp stands(nil, name, project, count, _changed) do
    cond do
      not FactSync.on?() ->
        left(project, count, "Facts are not shared between machines here.")

      project.archived_at ->
        left(project, count, "The project is archived.")

      not FactSync.allowed?(name, project.domain) ->
        left(project, count, Match.words(:closed_here, name))

      true ->
        :waits
    end
  end

  defp stands(%{state: :apart, reason: reason}, name, project, count, _changed)
       when reason != nil,
       do: left(project, count, Match.words(reason, name))

  defp stands(%{at: nil}, _name, _project, _count, _changed), do: :waits

  defp stands(%{at: at} = one, name, project, count, changed) do
    cond do
      changed && DateTime.compare(changed, at) == :gt ->
        if project.archived_at, do: left(project, count, "The project is archived."), else: :waits

      home = home(one, project, name) ->
        left(project, home, "They stay here, such as one with a secret in it.")

      true ->
        :same
    end
  end

  # What the other machine did not take. What this one refused of the other's is there.
  defp home(%{held: held}, project, name) do
    here = project |> FactSync.at_home(name) |> Map.delete("secret") |> Map.values() |> Enum.sum()
    left = (held |> Map.values() |> Enum.sum()) - here
    if left > 0, do: left
  end

  defp left(project, count, why),
    do: group(:facts_lost, project.slug, count, "#{n(count, "fact")} of #{project.name}. #{why}")

  # SQLite answers the newest time as text.
  defp time(nil), do: nil
  defp time(%DateTime{} = at), do: at
  defp time(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp time(text) when is_binary(text) do
    text
    |> String.replace(" ", "T")
    |> String.trim_trailing("Z")
    |> NaiveDateTime.from_iso8601!()
    |> time()
  end

  defp group(kind, about, count, words),
    do: %{kind: kind, about: about, count: count, bytes: 0, words: words, items: []}

  defp label(:work), do: "Work"
  defp label(:personal), do: "Personal"

  defp size(bytes) when bytes >= 1_000_000_000, do: "#{Float.round(bytes / 1.0e9, 1)} GB"
  defp size(bytes), do: "#{ceil(bytes / 1.0e6)} MB"

  defp n(n, one, more \\ nil)
  defp n(1, one, _more), do: "1 #{one}"
  defp n(n, one, more), do: "#{n} #{more || one <> "s"}"
end
