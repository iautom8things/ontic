defmodule Ontic.Usage.Breakdown do
  @moduledoc """
  What all sessions used in a time, told apart by what it was for (ontic.usage.breakdown): the
  project, the ticket, the pull request, the model, the program, the login and the machine.

  `read/3` adds up `usage_entries`, those of linked machines too (`Ontic.Usage.Linked`), into
  rows that are each one sum with all of these. An entry is in one row alone, so every table over
  the rows adds up to the same. `by/2` makes such a table.

  A helper counts for the ticket and the pull request of the conversation it works for, and a
  worker that started on a prompt for the ticket of its starter. A conversation that leads a
  project counts for that project, and for no ticket and no pull request.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [one_of: 2]

  alias Ontic.Projects.Project
  alias Ontic.PrWatcher.Watch
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Lineage
  alias Ontic.Usage.{Entries, LinkedMachine, LinkedSession, LinkedWork, WorkLinks}
  alias Ontic.Workers.Worker

  @fields ~w(project ticket pull model harness login machine)a
  @tokens ~w(input cache_read cache_write cache_write_5m cache_write_1h output thinking)a
  # Ontic's own work: it reads old conversations and tries models.
  @ontic [:extractor, :eval]

  @typedoc """
  `day` is the day of UTC. `personal?` is false for what is for work alone. `project` is its
  repository, or its slug without one, and `:ontic` for Ontic's own work.
  `machine` is the id of a linked install, nil for this one. Each is nil where there is none.
  """
  @type row :: %{
          day: Date.t(),
          personal?: boolean(),
          project: String.t() | :ontic | nil,
          ticket: String.t() | nil,
          pull: WorkLinks.pull() | nil,
          model: String.t() | nil,
          harness: String.t(),
          login: String.t(),
          machine: Ecto.UUID.t() | nil,
          usd: float(),
          unpriced: non_neg_integer(),
          turns: non_neg_integer(),
          sessions: [Ecto.UUID.t()],
          tokens: %{atom() => non_neg_integer()}
        }
  @type field :: :project | :ticket | :pull | :model | :harness | :login | :machine
  @type names :: %{
          project: %{String.t() => String.t()},
          ticket: %{String.t() => String.t()},
          pull: %{WorkLinks.pull() => String.t()},
          login: %{String.t() => {harness :: String.t(), profile :: String.t() | nil}},
          machine: %{Ecto.UUID.t() => String.t()}
        }
  @type sum :: %{
          key: term(),
          usd: float(),
          unpriced: non_neg_integer(),
          tokens: %{atom() => non_neg_integer()},
          all: non_neg_integer(),
          turns: non_neg_integer(),
          sessions: non_neg_integer(),
          share: float() | nil
        }

  @doc """
  The rows from `from` up to `to`, each nil for no end, and the names of what they are for.

    * `only:` one domain, or :all
    * `thread:` the key of a conversation (`Ontic.Threads.Lineage`), for what it used with its
      helpers and workers alone, those on other machines too
    * `pulls:` pull requests, for what linked machines told of the conversations that worked on
      them, and nothing of this one
  """
  @spec read(DateTime.t() | nil, DateTime.t() | nil, keyword()) :: %{
          rows: [row()],
          names: names()
        }
  def read(from, to, opts \\ []) do
    only = opts[:only] || :all

    used =
      from |> Entries.during(to, only) |> of_thread(opts[:thread], only) |> of_pulls(opts[:pulls])

    sums = Entries.add_up(used, :day)
    worked = if sums == [], do: [], else: WorkLinks.sessions()
    known = known(Enum.map(sums, &session_id/1) ++ worked)
    spans = spans(known, worked)

    # Only a conversation that worked on a pull request is told apart by time.
    {timed, whole} =
      Enum.split_with(sums, &is_map_key(spans, known[session_id(&1)][:conversation]))

    ids = timed |> Enum.map(&session_id/1) |> Enum.uniq()

    timed =
      Repo.all(
        from e in used, where: one_of(e.session_id, ^ids) or one_of(e.linked_session_id, ^ids)
      )

    logins = logins(sums)

    rows =
      (timed ++ whole)
      |> Enum.map(&row(&1, known[session_id(&1)] || %{}, spans, logins))
      |> Enum.group_by(&Map.take(&1, [:day, :personal? | @fields]))
      |> Enum.map(fn {key, rows} ->
        key |> Map.merge(total(rows)) |> Map.put(:sessions, ids(rows))
      end)

    %{rows: rows, names: names(rows, known, sums, logins)}
  end

  defp of_thread(used, nil, _only), do: used

  defp of_thread(used, key, only) do
    family = Lineage.family(key, only: only)
    own = family.own ++ family.helpers ++ family.workers
    there = there(family.away)

    from e in used,
      where: one_of(e.session_id, ^own) or one_of(e.linked_session_id, ^there)
  end

  # Those it started on other machines, with the helpers of its workers there.
  defp there([]), do: []

  defp there(away) do
    refs = for %{kind: :worker, id: ref} <- away, do: ref
    asked = for %{kind: :helper, id: id} <- away, do: id

    rows =
      Repo.all(
        from s in LinkedSession,
          join: m in LinkedMachine,
          on: m.id == s.machine,
          where: one_of(s.ticket_ref, ^refs) or one_of(s.id, ^asked),
          select: {m.name, s.ticket_ref, s.id}
      )

    started = MapSet.new(away, &{&1.machine, &1.id})
    found = for {name, ref, id} <- rows, {name, ref} in started or {name, id} in started, do: id

    found ++
      Repo.all(from s in LinkedSession, where: one_of(s.parent_session_id, ^found), select: s.id)
  end

  defp of_pulls(used, nil), do: used

  defp of_pulls(used, pulls) do
    numbers = pulls |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    links = Repo.all(from l in LinkedWork, where: l.pr_number in ^numbers)
    ids = for link <- links, WorkLinks.pull(link) in pulls, id = link.session_id, do: id

    # A worker goes on in a later session, and each can have helpers.
    workers =
      Repo.all(
        from s in LinkedSession,
          join: w in LinkedSession,
          on: w.machine == s.machine and w.ticket_ref == s.ticket_ref,
          where: one_of(w.id, ^ids),
          select: s.id
      )

    ids = Enum.uniq(ids ++ workers)

    helpers =
      Repo.all(from s in LinkedSession, where: one_of(s.parent_session_id, ^ids), select: s.id)

    from e in used, where: one_of(e.linked_session_id, ^(ids ++ helpers))
  end

  defp session_id(entry), do: entry.session_id || entry.linked_session_id

  defp row(entry, session, spans, logins) do
    {usd, unpriced} =
      case Entries.price(entry) do
        {:ok, usd} -> {usd, 0}
        :unknown -> {0.0, Entries.tokens(entry)}
      end

    %{
      day: DateTime.to_date(entry.bucket_at),
      personal?: entry.domain != "work",
      project: session[:project],
      ticket: session[:ticket],
      pull: pull(spans[session[:conversation]], entry.bucket_at),
      model: entry.model,
      harness: entry.harness,
      login: login(entry, logins),
      machine: entry.machine,
      usd: usd,
      unpriced: unpriced,
      turns: entry.turns,
      sessions: [session_id(entry)],
      tokens: Map.take(entry, @tokens)
    }
  end

  defp pull(nil, _at), do: nil

  defp pull(spans, at) do
    Enum.find_value(spans, fn %{from: from, to: to, pull: pull} ->
      if (from == nil or DateTime.compare(at, from) != :lt) and
           (to == nil or DateTime.before?(at, to)),
         do: pull
    end)
  end

  ## What a session was for

  # Each session with its conversation, project and ticket, those of linked machines too.
  defp known(ids) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()
    {sessions, workers} = own(ids, %{}, %{})
    projects = Map.new(Repo.all(Project), &{&1.id, &1})
    leading = Lineage.leading()

    here =
      Map.new(sessions, fn {id, session} ->
        top = top(session, sessions)
        key = Lineage.key_of(top)
        lead? = key in leading

        project =
          projects[session.project_id || top.project_id || workers[top.ticket_ref][:project_id]]

        known = %{
          conversation: key,
          lead?: lead?,
          project: if(top.kind in @ontic, do: :ontic, else: project && place(project)),
          project_name: project && project.name,
          ticket: if(!lead?, do: ticket(top, sessions, workers, [])),
          worked?: not lead?
        }

        {id, known}
      end)

    Map.merge(linked(ids, projects), here)
  end

  # The sessions of `ids`, those they help and those that started their workers.
  defp own([], sessions, workers), do: {sessions, workers}

  defp own(ids, sessions, workers) do
    found = Repo.all(from s in Session, where: one_of(s.id, ^ids))
    refs = for %{kind: :worker, ticket_ref: "" <> _ = ref} <- found, uniq: true, do: ref

    started =
      from(w in Worker,
        where: one_of(w.ticket_ref, ^refs),
        select: {w.ticket_ref, map(w, [:mode, :started_by_session_id, :project_id, :title])}
      )
      |> Repo.all()
      |> Map.new()

    sessions = Map.merge(sessions, Map.new(found, &{&1.id, &1}))
    helped = for %{kind: :helper} = s <- found, do: s.root_session_id || s.parent_session_id
    starters = for {_ref, %{mode: :prompt} = w} <- started, do: w.started_by_session_id

    (helped ++ starters)
    |> Enum.reject(&(&1 == nil or is_map_key(sessions, &1)))
    |> Enum.uniq()
    |> own(sessions, Map.merge(workers, started))
  end

  defp top(%{kind: :helper} = session, sessions),
    do: sessions[session.root_session_id || session.parent_session_id] || session

  defp top(session, _sessions), do: session

  defp ticket(%{kind: :worker, ticket_ref: ref}, sessions, workers, seen) do
    case workers[ref] do
      %{mode: :prompt, started_by_session_id: id} when is_map_key(sessions, id) ->
        if ref not in seen,
          do: sessions[id] |> top(sessions) |> ticket(sessions, workers, [ref | seen])

      %{mode: :prompt} ->
        nil

      _ticket ->
        ref
    end
  end

  defp ticket(_session, _sessions, _workers, _seen), do: nil

  # One project goes by one key on every machine.
  defp place(%{repo_key: "" <> _ = repo}), do: String.downcase(repo)
  defp place(%{slug: slug}), do: slug

  # Nobody says there who leads. So a chat there counts for a pull request only if it opened it.
  defp linked(ids, projects) do
    rows = Repo.all(from s in LinkedSession, where: one_of(s.id, ^ids))
    parents = for %{kind: "helper", parent_session_id: "" <> _ = id} <- rows, do: id
    parents = Repo.all(from s in LinkedSession, where: one_of(s.id, ^parents))
    sessions = Map.new(parents ++ rows, &{&1.id, &1})
    names = Map.new(projects, fn {_id, p} -> {place(p), p.name} end)

    Map.new(sessions, fn {id, session} ->
      top = linked_top(session, sessions)

      place =
        if top.repo_key || top.project_slug,
          do: place(%{repo_key: top.repo_key, slug: top.project_slug})

      known = %{
        conversation: "#{top.machine}:#{if(top.kind == "worker", do: top.ticket_ref) || top.id}",
        lead?: false,
        project: if(top.kind in Enum.map(@ontic, &Atom.to_string/1), do: :ontic, else: place),
        project_name: names[place] || top.project_name,
        ticket: if(top.kind == "worker", do: top.ticket_ref),
        worked?: if(top.kind == "chat", do: :opened, else: true)
      }

      {id, known}
    end)
  end

  defp linked_top(%{kind: "helper", parent_session_id: id} = session, sessions)
       when is_map_key(sessions, id) and id != session.id,
       do: sessions[id]

  defp linked_top(session, _sessions), do: session

  # The time of each conversation that worked on a pull request.
  defp spans(known, worked) do
    {ends, links} =
      worked |> WorkLinks.log() |> Enum.split_with(&(&1.event in [:merged, :closed]))

    ends = Enum.group_by(ends, &WorkLinks.pull/1)

    for {conversation, links} <-
          links
          |> Enum.filter(&works?(known[&1.session_id], &1.event))
          |> Enum.group_by(&known[&1.session_id].conversation),
        into: %{} do
      pulls = links |> Enum.map(&WorkLinks.pull/1) |> Enum.uniq()
      ends = Enum.flat_map(pulls, &Map.get(ends, &1, []))
      log = Enum.sort_by(links ++ ends, &{DateTime.to_unix(&1.at, :microsecond), &1.id})
      {conversation, WorkLinks.spans(log)}
    end
  end

  defp works?(%{worked?: :opened}, event), do: event == :opened
  defp works?(%{worked?: worked?}, _event), do: worked?
  defp works?(nil, _event), do: false

  ## Logins

  # An account goes by its key on every machine. Old rows name only the profile, which is that of
  # the one account it had since.
  defp logins(sums) do
    sums
    |> Enum.group_by(&profile/1, & &1.account_key)
    |> Map.new(fn {profile, keys} ->
      case keys |> Enum.reject(&is_nil/1) |> Enum.uniq() do
        [key] -> {profile, key}
        _none_or_several -> {profile, nil}
      end
    end)
  end

  defp profile(entry), do: {entry.machine, entry.harness, entry.profile}

  defp login(entry, logins) do
    key = entry.account_key || logins[profile(entry)]

    if key,
      do: "#{entry.harness}:#{key}",
      else: "#{entry.harness}/#{entry.profile}@#{entry.machine}"
  end

  ## Names

  defp names(rows, known, sums, logins) do
    tickets = for %{ticket: "" <> _ = ref} <- rows, uniq: true, do: ref
    pulls = for %{pull: {_, _} = pull} <- rows, uniq: true, do: pull

    %{
      project:
        for(
          {_id, %{project: "" <> _ = key, project_name: name}} <- known,
          into: %{},
          do: {key, name || key}
        ),
      ticket:
        from(w in Worker, where: one_of(w.ticket_ref, ^tickets), select: {w.ticket_ref, w.title})
        |> Repo.all()
        |> Map.new(),
      pull: titles(pulls),
      login: Map.new(sums, &{login(&1, logins), {&1.harness, &1.profile}}),
      machine: Map.new(Repo.all(from m in LinkedMachine, select: {m.id, m.name}))
    }
  end

  # A title is kept with the end of a pull request. An open one has it in its watch.
  defp titles(pulls) do
    numbers = pulls |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    open = Repo.all(from w in Watch, where: w.pr_number in ^numbers)
    there = Repo.all(from l in LinkedWork, where: l.pr_number in ^numbers and not is_nil(l.title))

    titled =
      for(w <- open, do: {{w.repo_slug, w.pr_number}, w.details["title"]}) ++
        for link <- there ++ WorkLinks.of(pulls), do: {WorkLinks.pull(link), link.title}

    for {pull, "" <> _ = title} <- titled, title != "", into: %{}, do: {pull, title}
  end

  ## Tables over the rows

  @doc """
  What each value of `field` used, the dearest first, with its `share` of the price of all rows.
  The share is nil when no row has a price. Tokens without a price are in no share. Rows that
  `Ontic.Usage.Specs.split/2` gave have `:spec` too.
  """
  @spec by([row()], field() | :spec) :: [sum()]
  def by(rows, field) when field in @fields or field == :spec do
    usd = total(rows).usd

    rows
    |> Enum.group_by(&Map.fetch!(&1, field))
    |> Enum.map(fn {key, rows} ->
      sum = total(rows)
      Map.merge(sum, %{key: key, share: if(usd > 0, do: sum.usd / usd)})
    end)
    |> Enum.sort_by(&{-&1.usd, -&1.all, inspect(&1.key)})
  end

  @doc "All rows together."
  @spec total([row()]) :: %{
          usd: float(),
          unpriced: non_neg_integer(),
          turns: non_neg_integer(),
          sessions: non_neg_integer(),
          tokens: %{atom() => non_neg_integer()},
          all: non_neg_integer()
        }
  def total(rows) do
    # A row can be a part of one.
    tokens = Map.new(@tokens, fn t -> {t, count(rows, & &1.tokens[t])} end)

    %{
      usd: Enum.reduce(rows, 0.0, &(&1.usd + &2)),
      unpriced: count(rows, & &1.unpriced),
      turns: count(rows, & &1.turns),
      sessions: length(ids(rows)),
      tokens: tokens,
      all: tokens.input + tokens.cache_read + tokens.cache_write + tokens.output
    }
  end

  defp count(rows, fun), do: rows |> Enum.reduce(0, &(fun.(&1) + &2)) |> round()

  defp ids(rows),
    do: for(%{sessions: ids} <- rows, id <- ids, id != nil, uniq: true, do: id)
end
