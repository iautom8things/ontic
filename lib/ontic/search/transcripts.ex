defmodule Ontic.Search.Transcripts do
  @moduledoc """
  The palette's Transcripts group (ontic.web.shell.req.palette_transcripts):
  what the owner and their agents said in recent threads, found without
  copying a word of it into Postgres.

  A query of 3 characters or more takes the chat and worker sessions of the
  last 30 days, of the focused domain in SQL, at most 500, newest first, then
  reads each one's transcript through `Ontic.Harness.History.Search`, the
  reader Find in this thread uses, 6 at a time. One 4 second deadline covers
  the whole search and each session has a soft budget (400 ms by default),
  so a single huge transcript never starves the rest. A thread shows once, at
  its newest match, since that is where its row lands, and those that hold the
  words whole come first (`Ontic.Search.Words`). `scan/3` also counts
  the conversations it did not finish, so the palette can say so. Matching reads prose only and hides secret paths, as Find in
  this thread does.

  Each hit is `%{session:, agent:, worker:, thread:, snippet:, whole:, at:, place:, path:}`,
  the shape `OnticWeb.DomainFocus.domain_of/2` reads. `place` is `{:chat, slug}`
  or `{:session, id}`, and `path` opens it at the match through `?find=`.
  `OnticWeb.Peer.ReadController` sends the same hits to another of the owner's
  machines.
  """
  import Ecto.Query

  require Logger

  alias Ontic.Agents.Agent
  alias Ontic.Harness.History.Search
  alias Ontic.Repo
  alias Ontic.Search.Words
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @min_chars 3
  @sessions 500
  @days 30
  @deadline_ms 4_000
  @per_session_budget_ms 400

  @doc "How many days back the group searches."
  @spec days() :: pos_integer()
  def days, do: @days

  @doc "The shortest query the group searches."
  @spec min_chars() :: pos_integer()
  def min_chars, do: @min_chars

  @doc """
  Transcript hits for `query` under `domain` (`:work`, `:personal` or nil
  for every domain), whole words first, then newest session first. Options: `:window`, a function
  of a session and a cursor that returns that session's page (default
  uses `Search`'s fast raw-line prefilter with `Thread.window/3` fallback),
  `:deadline_ms` (total budget, default 4,000), and `:per_session_budget_ms`
  (soft budget per session, default 400).
  """
  @spec search(String.t(), :work | :personal | nil, keyword()) :: [map()]
  def search(query, domain, opts \\ []), do: scan(query, domain, opts).hits

  @doc "`search/3`'s hits, and in `left` how many conversations it did not read to the end."
  @spec scan(String.t(), :work | :personal | nil, keyword()) ::
          %{hits: [map()], left: non_neg_integer()}
  def scan(query, domain, opts \\ []) do
    query = String.trim(query)

    if String.length(query) < @min_chars do
      %{hits: [], left: 0}
    else
      custom_window = Keyword.get(opts, :window)
      window = custom_window || (&OnticWeb.ThreadLive.Thread.window(&1, &2, nil))
      use_fast? = is_nil(custom_window)
      deadline = now() + Keyword.get(opts, :deadline_ms, @deadline_ms)
      per_session_budget = Keyword.get(opts, :per_session_budget_ms, @per_session_budget_ms)

      {rows, more} = domain |> candidates() |> Enum.split(@sessions)

      read =
        rows
        |> Task.async_stream(
          &read_safe(&1, window, use_fast?, query, deadline, per_session_budget),
          max_concurrency: 6,
          ordered: true,
          timeout: max(deadline - now(), 1),
          on_timeout: :kill_task
        )
        |> Enum.map(fn
          {:ok, read} -> read
          {:exit, _timeout} -> :left
        end)

      hits = for {hits, _done?} <- read, hit <- hits, do: hit
      left = Enum.count(read, &(&1 == :left or match?({[], false}, &1)))
      hits = hits |> Enum.uniq_by(& &1.path) |> Enum.sort_by(&(not &1.whole))
      %{hits: hits, left: left + length(more)}
    end
  end

  defp candidates(domain) do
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
        order_by: [desc_nulls_last: s.started_at, desc: s.inserted_at],
        limit: @sessions + 1,
        select: %{session: s, agent: a, worker: w, thread: t}

    query = if domain, do: where(query, [s], s.domain == ^domain), else: query
    Repo.all(query)
  end

  # A transcript that cannot be read counts as not finished. The task is linked
  # to the page that searches, so raising here would take the page down.
  defp read_safe(row, window, use_fast?, query, deadline, budget) do
    read(row, window, use_fast?, query, deadline, budget)
  rescue
    error ->
      Logger.warning("Session #{row.session.id} not searched: #{inspect(error.__struct__)}")
      :left
  end

  defp read(%{session: session} = row, window, use_fast?, query, deadline, per_session_budget) do
    remaining = deadline - now()

    if remaining <= 0 do
      :left
    else
      budget = min(remaining, per_session_budget)

      search_opts =
        [
          session_id: session.id,
          deliveries: fn ->
            OnticWeb.ThreadLive.search_deliveries(
              OnticWeb.ThreadLive.Thread.resume_chain(session)
            )
          end,
          words: true,
          max: 1,
          budget_ms: budget
        ] ++ if(use_fast?, do: [session: session], else: [])

      result = Search.run(&window.(session, &1), query, search_opts)

      hits =
        for match <- result.matches do
          Map.merge(row, %{
            snippet: match.snippet,
            whole: Words.match(match.message.text, query) == :whole,
            at: parse_at(Map.get(match.message, :at)),
            place: place(row),
            path: path(place(row)) <> "?" <> URI.encode_query(find: query)
          })
        end

      {hits, not result.more?}
    end
  end

  @doc "What a hit's thread is called, as the rail names it, and its agent's name."
  @spec names(map()) :: {String.t(), String.t()}
  def names(hit) do
    agent = (hit.agent && hit.agent.name) || "Unknown agent"

    cond do
      hit.worker && hit.worker.title -> {hit.worker.title, agent}
      hit.thread -> {Ontic.Threads.label(hit.thread, agent), agent}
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
