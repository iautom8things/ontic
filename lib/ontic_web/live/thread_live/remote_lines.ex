defmodule OnticWeb.ThreadLive.RemoteLines do
  @moduledoc """
  The lines of a thread's transcript that are neither a message nor a call, as its page on
  another of the owner's machines shows them (ontic.web.threads.req.linked_lines): a helper that
  answered, a worker that failed to start, a swarm, a fresh session that took over, and a deploy.

  The machine of the thread writes the words, so a page of an older Ontic shows them too. Each
  goes as a `system` entry. `open` names the thread it leads to. `inner` keeps one from a link
  that sees an opened project alone.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Context.Checkpoint
  alias Ontic.{Repo, Runtime, Swarms}
  alias Ontic.Sessions.Session
  alias OnticWeb.{ThreadComponents, ThreadGuard, ThreadLive}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{Entries, RemoteSwarm, Thread}

  @doc "What a helper or a council told the thread, as its one line, or nil for any other message."
  @spec told(map()) :: map() | nil
  def told(%{sender: %{via: "helpers.answer", session_id: id}, text: text} = entry) do
    with {^id, words, outcome} <- ThreadLive.helper_said(text) do
      harness = Repo.one(from s in Session, where: s.id == ^id, select: s.harness)

      line(entry.id, words, entry[:at], %{"open" => id, "helper" => outcome, "harness" => harness})
    end
  end

  def told(%{sender: %{via: "helpers.council", session_id: nil}, text: text} = entry),
    do:
      line(
        entry.id,
        text |> String.split("\n", parts: 2) |> hd(),
        entry[:at],
        Map.put(room(entry.id), "helper", "council")
      )

  def told(_message), do: nil

  # A page that knows council rooms opens this one from its line.
  defp room("sent-council-" <> id), do: %{"council" => id}
  defp room(_id), do: %{}

  @doc """
  `entries` with the swarm on each call that began one, and the worker on each that started one
  which failed. A link that serves `only` one domain hears of none of the other.
  """
  @spec with_started([map()], Scope.reach()) :: [map()]
  def with_started(entries, only) do
    refs = for %{type: :worker_start, ticket_ref: ref} <- entries, do: ref

    failed =
      refs
      |> ThreadGuard.failed_starts()
      |> Map.filter(fn {ref, _view} -> Scope.member?(only, %{kind: :worker, id: ref}) end)

    Enum.map(entries, fn
      %{type: :worker_start, ticket_ref: ref} = entry when is_map_key(failed, ref) ->
        Map.put(entry, :failed, failed[ref])

      %{type: :swarm, swarm_id: id} = entry ->
        swarm = Swarms.get(id)

        if swarm && RemoteSwarm.of_domain?(swarm, only),
          do: Map.merge(entry, %{swarm: swarm, card: RemoteSwarm.json(id, only)}),
          else: entry

      entry ->
        entry
    end)
  end

  @doc "The lines of the calls `starts` in a live session, and the workers that have not failed."
  @spec settle([map()], Scope.reach()) :: {[map()], [map()]}
  def settle([], _only), do: {[], []}

  def settle(starts, only) do
    starts = with_started(starts, only)
    left = for %{type: :worker_start} = start <- starts, !start[:failed], do: start
    {Enum.flat_map(starts, &started/1), left}
  end

  @doc """
  The line of a worker the thread started that failed, or of a swarm it began, by the entry of
  the call. None for a worker that runs: its own row says what it does.
  """
  @spec started(map()) :: [map()]
  def started(%{type: :worker_start, failed: %{worker: worker, session: session}} = entry) do
    name = "The worker #{worker.title || entry.ticket_ref}"

    # One that never got a session has no thread to open, so the line says why.
    {words, more} =
      if session,
        do: {"#{name} stopped early.", %{"open" => entry.ticket_ref}},
        else: {String.trim("#{name} did not start. #{why(worker.error)}"), %{}}

    # A page that knows `worker` draws its card in place of the words (`RemoteWorkers`).
    more = Map.merge(more, %{"inner" => true, "worker" => entry.ticket_ref})
    [line(entry.id, words, entry.at, more)]
  end

  def started(%{type: :swarm, swarm: swarm} = entry) do
    n = swarm.id |> Swarms.members() |> Enum.count(&(&1.role != :coordinator))
    words = "Started a swarm of #{if n == 1, do: "1 agent", else: "#{n} agents"} on #{swarm.goal}"
    more = %{"icon" => "hero-user-group-micro", "swarm" => entry.card}
    [line(entry.id, words, entry.at, Map.put(more, "inner", true))]
  end

  def started(_unknown_or_running), do: []

  @doc "The entry of a call that just started a worker or a swarm in the live session `id`, or nil."
  @spec start(Entries.t(), map(), String.t()) :: map() | nil
  def start(
        state,
        %{at: at, event: {:tool_updated, %{call_id: call, result: %{status: :completed}}}},
        id
      ) do
    with run when is_binary(run) <- state.calls[call],
         %{calls: calls} <- state.runs[run],
         %{tool: tool} when tool in ["workers.start", "swarm.start"] <-
           Enum.find(calls, &(&1.call_id == call)),
         %{output: output} <- Runtime.Session.call_detail(id, call) do
      if tool == "swarm.start",
        do: Entries.swarm_entry(call, output, at),
        else: Entries.worker_start_entry(call, output, at)
    else
      _other -> nil
    end
  end

  def start(_state, _stamped, _id), do: nil

  @doc "The line where session `id` went on from another with what it remembers, or none."
  @spec fresh(String.t() | nil) :: [map()]
  def fresh(nil), do: []

  def fresh(id) do
    query = from s in Session, where: s.id == ^id, select: {s.handoff_from_id, s.started_at}

    case Repo.one(query) do
      {"" <> _ = from, at} ->
        carried =
          with %{carried_stats: %{} = stats} <- Checkpoint.latest_for_session(from), do: stats

        summary = ThreadComponents.continuity_summary(carried)

        # A page that knows `carried` draws the divider of a thread here, with View memory.
        [
          line("continuity-" <> id, "Fresh session. #{summary}.", at, %{
            "inner" => true,
            "carried" => summary
          })
        ]

      _own_start ->
        []
    end
  end

  @doc """
  Puts the deploys that the sessions `chain` asked for at their place among `entries`, and takes
  off the message that told the agent the same. `top?` and `end?` say whether the page holds the
  first and the last entry.
  """
  @spec place_deploys([map()], [String.t()], boolean(), boolean()) :: [map()]
  def place_deploys(entries, chain, top?, end?) do
    last = entries |> Enum.reverse() |> Enum.find_value(& &1[:at])

    lines =
      for %{at: at} = line <- Thread.ship_receipts(chain),
          !line[:verifying?],
          end? or (last != nil and DateTime.compare(at, last) != :gt),
          do: Map.put(line, :inner?, true)

    # One that no page places still shows as the message.
    first = Enum.find_value(entries, & &1[:at])
    here = Enum.filter(lines, &(top? or (first != nil and DateTime.compare(&1.at, first) != :lt)))
    {placed, _none, _live} = Entries.place_deploys(entries, here, true, MapSet.new(here, & &1.id))
    placed
  end

  @doc """
  Where the card of a pull request stands: after the turn whose call began to watch it in the
  session `id`, and after a message its watch sent. The reading machine has the pull request's
  state from its snapshot, so this names the watch alone, or the pull request where a stored
  message lost the watch.
  """
  @spec pull_requests(map(), String.t() | nil) :: [map()]
  def pull_requests(%{type: :run, calls: calls, at: at}, id) when is_list(calls) do
    for %{tool: "pr.watch", status: :completed} = call <- calls,
        watch = call[:pr_watch_id] || began(id, call.call_id),
        uniq: true,
        do: pull_request(watch, %{"watch" => watch}, at)
  end

  def pull_requests(%{type: :sent, at: at} = entry, _id) do
    case {ThreadLive.sent_pr_watch_id(entry), ThreadLive.sent_pr_key(entry)} do
      {nil, nil} -> []
      {nil, {repo, n}} -> [pull_request("#{repo}-#{n}", %{"repo" => repo, "number" => n}, at)]
      {watch, _key} -> [pull_request(watch, %{"watch" => watch}, at)]
    end
  end

  def pull_requests(_entry, _id), do: []

  defp began(nil, _call), do: nil

  defp began(id, call) do
    with %{output: output} <- Runtime.Session.call_detail(id, call),
         do: Entries.pr_watch_id_from_output(output)
  end

  defp pull_request(key, names, at),
    do: Map.merge(names, %{"id" => "pr-" <> key, "type" => "pull_request", "at" => at})

  defp why(nil), do: ""
  defp why(error), do: error |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 300)

  defp line(id, text, at, more),
    do: Map.merge(%{"id" => id, "type" => "system", "text" => text, "at" => at}, more)
end
