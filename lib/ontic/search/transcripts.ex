defmodule Ontic.Search.Transcripts do
  @moduledoc """
  The palette's Transcripts group (ontic.web.shell.req.palette_transcripts):
  what the owner and their agents said in recent threads, found without
  copying a word of it into Postgres.

  A query of 3 characters or more picks the 20 most recent chat and
  worker sessions of the last 30 days, of the focused domain in SQL, then
  reads each one's transcript through `Ontic.Harness.History.Search`, the
  reader Find in this thread uses, 4 at a time and at most 3 matches
  each. One 400 ms deadline covers the whole search and each session is
  capped at a per-session soft budget (120 ms by default), so a single
  huge transcript never starves the remaining sessions or holds the
  palette. Matching reads prose only and hides secret paths, as Find in
  this thread does.

  Each hit is `%{session:, agent:, worker:, snippet:, at:, path:}`, the
  shape `OnticWeb.DomainFocus.domain_of/2` reads, with `path` opening its
  thread at the match through `?find=`.
  """
  import Ecto.Query

  alias Ontic.Agents.Agent
  alias Ontic.Harness.History.Search
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @min_chars 3
  @sessions 20
  @days 30
  @per_session 3
  @deadline_ms 400
  @per_session_budget_ms 120

  @doc "The shortest query the group searches."
  @spec min_chars() :: pos_integer()
  def min_chars, do: @min_chars

  @doc """
  Transcript hits for `query` under `domain` (`:work`, `:personal` or nil
  for every domain), newest session first. Options: `:window`, a function
  of a session and a cursor that returns that session's page (default
  uses `Search`'s fast raw-line prefilter with `Thread.window/3` fallback),
  `:deadline_ms` (total budget, default 400), and `:per_session_budget_ms`
  (soft budget per session, default 120).
  """
  @spec search(String.t(), :work | :personal | nil, keyword()) :: [map()]
  def search(query, domain, opts \\ []) do
    query = String.trim(query)

    if String.length(query) < @min_chars do
      []
    else
      custom_window = Keyword.get(opts, :window)
      window = custom_window || (&OnticWeb.ThreadLive.Thread.window(&1, &2, nil))
      use_fast? = is_nil(custom_window)
      deadline = now() + Keyword.get(opts, :deadline_ms, @deadline_ms)
      per_session_budget = Keyword.get(opts, :per_session_budget_ms, @per_session_budget_ms)

      domain
      |> candidates()
      |> Task.async_stream(
        &read(&1, window, use_fast?, query, deadline, per_session_budget),
        max_concurrency: 4,
        ordered: true,
        timeout: max(deadline - now(), 1),
        on_timeout: :kill_task
      )
      |> Enum.flat_map(fn
        {:ok, hits} -> hits
        {:exit, _timeout} -> []
      end)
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
        where: s.kind in [:chat, :worker] and not is_nil(s.pointer),
        where: coalesce(s.started_at, s.inserted_at) >= ^since,
        order_by: [desc_nulls_last: s.started_at, desc: s.inserted_at],
        limit: @sessions,
        select: %{session: s, agent: a, worker: w}

    query = if domain, do: where(query, [s], s.domain == ^domain), else: query
    Repo.all(query)
  end

  defp read(%{session: session} = row, window, use_fast?, query, deadline, per_session_budget) do
    remaining = deadline - now()

    if remaining <= 0 do
      []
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
          max: @per_session,
          budget_ms: budget
        ] ++ if(use_fast?, do: [session: session], else: [])

      result = Search.run(&window.(session, &1), query, search_opts)

      for match <- result.matches do
        Map.merge(row, %{
          snippet: match.snippet,
          at: parse_at(Map.get(match.message, :at)),
          path: path(row) <> "?" <> URI.encode_query(find: query)
        })
      end
    end
  end

  defp path(%{session: %Session{thread_id: id}}) when is_binary(id), do: "/chat/" <> id

  defp path(%{session: %Session{kind: :worker, ticket_ref: ref}}) when is_binary(ref),
    do: "/chat/" <> ref

  defp path(%{agent: %Agent{slug: slug}}), do: "/chat/" <> slug
  defp path(%{session: session}), do: "/sessions/" <> session.id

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
