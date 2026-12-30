defmodule Ontic.Search.Transcripts do
  @moduledoc """
  The palette's Transcripts group (ontic.web.shell.req.palette_transcripts):
  what the owner and their agents said in recent threads, found without
  copying a word of it into the database.

  A query of 3 characters or more takes every chat and worker session of the
  last 30 days, of the focused domain in SQL, newest first, then reads each one's
  transcript to its end through `Ontic.Harness.History.Search`, the reader Find in
  this thread uses, 6 at a time. A long history that is not in the page cache takes
  as long as the disk needs, so `:progress` hears of the hits while the rest is
  read. The reading processes run at low priority and end with the caller. A thread
  shows once, at its newest match, since that is where its row lands, and those that
  hold the words whole come first (`Ontic.Search.Words`). Matching reads prose only
  and hides secret paths, as Find in this thread does.

  A search for another machine has to answer in time, so it takes `:deadline_ms` and
  says in `next` where the following one goes on.

  Each hit is `%{session:, agent:, worker:, thread:, project:, snippet:, whole:, at:, place:,
  path:, text:, by:, asked:, turn:, turn_session:}`. `text` holds more of the message than `snippet`, written
  `by` a `:person` or an `:agent`, `asked` is what the owner asked before that reply, and
  `turn` its number in the session `turn_session`, each nil when it is not known. It is the shape `OnticWeb.DomainFocus.domain_of/2` reads. `place` is `{:chat, slug}`
  or `{:session, id}`, and `path` opens it at the match through `?find=`.
  `OnticWeb.Peer.ReadController` sends the same hits to another of the owner's
  machines.
  """
  import Ecto.Query

  require Logger

  alias Ontic.Agents.Agent
  alias Ontic.Harness.History.Search
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Search.Words
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @min_chars 3
  @days 30
  @at_once 6
  @progress_ms 500

  @doc "How many days back the group searches."
  @spec days() :: pos_integer()
  def days, do: @days

  @doc "The shortest query the group searches."
  @spec min_chars() :: pos_integer()
  def min_chars, do: @min_chars

  @typedoc """
  What a search found and how far it came: `left` conversations are not read to the
  end yet, `failed` cannot be read, and `next` is the `:from` of the search that
  reads on, nil when none is left.
  """
  @type found :: %{
          hits: [map()],
          left: non_neg_integer(),
          failed: non_neg_integer(),
          next: non_neg_integer() | nil
        }

  @doc """
  Transcript hits for `query` under `domain` (`:work`, `:personal` or nil
  for every domain), whole words first, then newest session first. Options:

    * `:progress`, called with what was found so far, at the first hit and then
      every half second
    * `:deadline_ms`, after which it stops reading, `:infinity` by default
    * `:from`, how many of the newest conversations to pass over
    * `:reader`, who reads: a new search of the same reader ends the one before,
      which then answers that it read nothing
    * `:shared`, true to go by a session's project before its login, and to leave out Ontic's
      own agents, as a link with one domain does (`OnticWeb.Peer.Scope`), and what was said while
      the thread was in a project of the other domain
    * `:window`, a function of a session and a cursor that returns that session's
      page, instead of the transcript on disk
  """
  @spec scan(String.t(), :work | :personal | nil, keyword()) :: found()
  def scan(query, domain, opts \\ []) do
    case Keyword.pop(opts, :reader) do
      {nil, opts} -> read_all(query, domain, opts)
      {reader, opts} -> alone(reader, fn -> read_all(query, domain, opts) end)
    end
  end

  # An abandoned request is not told that its page went on, so the next one ends it.
  defp alone(reader, search) do
    task =
      Task.Supervisor.async_nolink(Ontic.Search.Tasks, fn ->
        take_over(reader)
        search.()
      end)

    case Task.yield(task, :infinity) do
      {:ok, found} -> found
      {:exit, _ended} -> %{hits: [], left: 1, failed: 0, next: nil}
    end
  end

  defp take_over(reader) do
    with {:error, {:already_registered, pid}} <-
           Registry.register(Ontic.Search.Readers, reader, nil) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> take_over(reader)
      end
    end
  end

  defp read_all(query, domain, opts) do
    query = String.trim(query)

    if String.length(query) < @min_chars do
      %{hits: [], left: 0, failed: 0, next: nil}
    else
      from = Keyword.get(opts, :from, 0)
      wait = Keyword.get(opts, :deadline_ms, :infinity)
      deadline = if wait == :infinity, do: :infinity, else: now() + wait

      rows =
        domain
        |> candidates(opts[:shared] == true)
        |> Enum.drop(from)
        |> Enum.with_index(from)

      progress = Keyword.get(opts, :progress, fn _found -> :ok end)

      # Unordered, so a long conversation holds back no hit of a short one.
      rows
      |> Task.async_stream(&read_safe(&1, opts[:window], query, deadline),
        max_concurrency: @at_once,
        ordered: false,
        timeout: wait,
        on_timeout: :kill_task
      )
      |> Enum.reduce({%{}, {:never, now()}}, fn
        {:ok, {at, read}}, {reads, told} ->
          reads = Map.put(reads, at, read)
          {reads, tell(reads, rows, read, told, progress)}

        {:exit, _timeout}, acc ->
          acc
      end)
      |> elem(0)
      |> found(rows)
    end
  end

  # At the first hit, then on a beat, so the page never redraws for each one.
  defp tell(reads, rows, read, {before, at} = told, progress) do
    first? = before == :never and match?({:done, [_ | _]}, read)

    if first? or now() - at >= @progress_ms do
      found = found(reads, rows)
      progress.(found)
      {if(found.hits == [], do: before, else: :told), now()}
    else
      told
    end
  end

  defp found(reads, rows) do
    states = for {_row, at} <- rows, do: {at, Map.get(reads, at, :left)}
    left = for {at, :left} <- states, do: at
    next = List.first(left)

    hits =
      for({_at, {:done, hits}} <- states, hit <- hits, do: hit)
      |> Enum.uniq_by(& &1.path)
      |> Enum.sort_by(&(not &1.whole))

    # What stands after `next` is read again from there, and counted then.
    failed =
      Enum.count(states, fn {at, read} -> read == :failed and (next == nil or at < next) end)

    %{hits: hits, left: length(left), failed: failed, next: next}
  end

  defp candidates(domain, shared?) do
    since = DateTime.add(DateTime.utc_now(), -@days, :day)

    query =
      from s in Session,
        left_join: a in Agent,
        on: a.id == s.agent_id,
        left_join: w in Worker,
        on: w.ticket_ref == s.ticket_ref,
        left_join: t in Thread,
        on: t.id == s.thread_id,
        where: s.kind in [:chat, :worker] and not is_nil(s.pointer),
        where: coalesce(s.started_at, s.inserted_at) >= ^since,
        left_join: p in Project,
        on:
          p.id == w.project_id or (is_nil(w.id) and p.id == t.project_id) or
            (is_nil(w.id) and is_nil(t.id) and p.id == s.project_id),
        order_by: [desc_nulls_last: s.started_at, desc: s.inserted_at, asc: s.harness_session_id],
        select: %{session: s, agent: a, worker: w, thread: t, project: p}

    query =
      cond do
        domain == nil -> query
        shared? -> shared(query, domain)
        true -> where(query, [s], s.domain == ^domain)
      end

    rows = Repo.all(query)

    if shared? and domain != nil,
      do: for(row <- rows, row = Map.put(row, :only, domain), own?(run(row), row), do: row),
      else: rows
  end

  # A worker and a thread say where they are now. Their session says where it began, and what was
  # said there then is of that project (`own?/2`).
  defp shared(query, domain) do
    own = OnticWeb.DomainFocus.own_agents()

    from [s, a, w, t, p] in query,
      where: p.domain == ^domain or (is_nil(p.id) and s.domain == ^domain),
      where: not is_nil(p.id) or is_nil(a.slug) or a.slug not in ^own,
      left_join: began in Project,
      on: began.id == s.project_id,
      select_merge: %{began: began.domain}
  end

  defp run(%{session: session, began: began}) do
    session
    |> Map.take([:id, :kind, :project_id, :domain])
    |> Map.merge(%{began: began, at: session.started_at || session.inserted_at})
  end

  # Whether what the session `run` holds may go to the link: it ran in the project its
  # thread or worker is in now, or in one of that domain on a login of it, as the pages of a linked
  # thread have it (`OnticWeb.ThreadLive.Remote.earlier/5`). A worker's says its project itself.
  defp own?(run, %{project: project, only: only} = row) do
    cond do
      project != nil and run.project_id == project.id -> true
      run.project_id == nil and run.kind == :worker and row.worker != nil -> true
      true -> (run.began || run.domain) == only and run.domain == only
    end
  end

  # A session that goes on from another by id shares its transcript, and the thread may have been
  # in a project of the other domain in between. Then only what was said in the sessions that may
  # go out matches: each message is of the last one that had started by then.
  defp keep(%{session: session, only: _domain} = row) do
    runs = runs(session)
    if not Enum.all?(runs, &own?(&1, row)), do: &said_in_own?(&1, runs, row)
  end

  defp keep(_row), do: nil

  defp said_in_own?(message, [first | _] = runs, row) do
    case parse_at(message[:at]) do
      nil ->
        false

      at ->
        runs
        |> Enum.take_while(&(DateTime.compare(&1.at, at) != :gt))
        |> List.last(first)
        |> own?(row)
    end
  end

  # Every session that wrote into the transcript of `session`, the oldest first.
  defp runs(%Session{harness: harness, harness_session_id: harness_id} = session) do
    ids = OnticWeb.ThreadLive.Thread.store_chain(session)
    started = dynamic([s], coalesce(s.started_at, s.inserted_at))

    same =
      if harness_id,
        do: dynamic([s], s.harness == ^harness and s.harness_session_id == ^harness_id),
        else: false

    Repo.all(
      from s in Session,
        left_join: p in Project,
        on: p.id == s.project_id,
        where: s.id in ^ids,
        or_where: ^same,
        order_by: ^started,
        select: {map(s, [:id, :kind, :project_id, :domain, :started_at, :inserted_at]), p.domain}
    )
    |> Enum.map(fn {s, began} ->
      Map.merge(s, %{began: began, at: s.started_at || s.inserted_at})
    end)
  end

  # The task is linked to the page that searches, so raising here would take the
  # page down.
  defp read_safe({row, at}, window, query, deadline) do
    Process.flag(:priority, :low)
    {at, read(row, window, query, deadline)}
  rescue
    error ->
      Logger.warning("Session #{row.session.id} not searched: #{inspect(error.__struct__)}")
      {at, :failed}
  end

  defp read(%{session: session} = row, window, query, deadline) do
    remaining = if deadline == :infinity, do: :infinity, else: deadline - now()

    if remaining <= 0 do
      :left
    else
      source = window || (&OnticWeb.ThreadLive.Thread.window(&1, &2, nil))

      opts = [
        session_id: session.id,
        deliveries: fn ->
          OnticWeb.ThreadLive.search_deliveries(OnticWeb.ThreadLive.Thread.resume_chain(session))
        end,
        words: true,
        max: 1,
        positions: false,
        budget_ms: remaining,
        keep: keep(row)
      ]

      opts = if window, do: opts, else: [{:session, session} | opts]

      case Search.run(&source.(session, &1), query, opts) do
        %{failed?: true} -> :failed
        %{matches: [], more?: true} -> :left
        %{matches: matches} -> {:done, Enum.map(matches, &hit(&1, row, query, opts))}
      end
    end
  end

  defp hit(match, row, query, opts) do
    at = parse_at(Map.get(match.message, :at))

    row
    |> Map.merge(Search.passage(match.message, query))
    |> Map.merge(turn(row.session, at))
    |> Map.merge(%{
      snippet: match.snippet,
      whole: Words.match(match.message.text, query) == :whole,
      at: at,
      asked: if(opts[:session], do: Search.asked(row.session, match, opts)),
      place: place(row),
      path: path(place(row)) <> "?" <> URI.encode_query(find: query)
    })
  end

  # A session that goes on from another by id shares its transcript.
  defp turn(_session, nil), do: %{turn: nil, turn_session: nil}

  defp turn(session, at) do
    ids = OnticWeb.ThreadLive.Thread.store_chain(session)

    Repo.one(
      from t in Turn,
        where: t.session_id in ^ids and t.started_at <= ^at,
        order_by: [desc: t.started_at],
        limit: 1,
        select: %{turn: t.seq, turn_session: t.session_id}
    ) || turn(session, nil)
  end

  @doc """
  What a hit's thread is called, as the rail names it, and its agent's name. For a reader that
  may not know the agent, `named?` is false: a thread with no title goes by its project then.
  """
  @spec names(map(), boolean()) :: {String.t(), String.t()}
  def names(hit, named? \\ true) do
    agent = if named?, do: (hit.agent && hit.agent.name) || "Unknown agent", else: "Another agent"
    untitled = if named? or hit.project == nil, do: agent, else: hit.project.name

    cond do
      hit.worker && hit.worker.title -> {hit.worker.title, agent}
      hit.thread -> {Ontic.Threads.label(hit.thread, untitled), agent}
      true -> {agent, agent}
    end
  end

  defp place(%{session: %Session{thread_id: id}}) when is_binary(id), do: {:chat, id}

  defp place(%{session: %Session{kind: :worker, ticket_ref: ref}}) when is_binary(ref),
    do: {:chat, ref}

  defp place(%{agent: %Agent{slug: slug}}), do: {:chat, slug}
  defp place(%{session: session}), do: {:session, session.id}

  defp path({:chat, slug}), do: "/chat/" <> slug
  defp path({:session, id}), do: "/sessions/" <> id

  defp parse_at(%DateTime{} = at), do: at

  defp parse_at(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> time
      _error -> nil
    end
  end

  defp parse_at(_at), do: nil

  defp now, do: System.monotonic_time(:millisecond)
end
