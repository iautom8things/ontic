defmodule Ontic.Ops.HostTelemetry.Working do
  @moduledoc """
  Which agents work on this machine and what their processes take of it. A session's tree is
  its harness (`Ontic.Runtime.harness_processes/0`), all that harness started, and what still
  runs in its process group.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Activity, Helpers, Repo}
  alias Ontic.Agents.{Agent, Presence}
  alias Ontic.Runtime.Session, as: Live
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker
  alias OnticWeb.Peer.Scope

  # The kernel counts CPU time in hundredths of a second, on every machine.
  @ticks 100
  @doing_ms 300
  @most 50
  @text 80

  @type proc :: %{
          ppid: integer(),
          pgid: integer(),
          ticks: non_neg_integer() | nil,
          cpu: float() | nil,
          rss: non_neg_integer()
        }
  @type trees :: %{String.t() => %{pos_integer() => proc()}}

  @typedoc """
  `slug` opens its thread under /chat, and is nil when it has none. `cpu` is its share of all
  cores, 0 to 1. `doing` is the step it takes now, and `command?` says that it is a command's.
  """
  @type t :: %{
          session_id: String.t(),
          slug: String.t() | nil,
          name: String.t(),
          harness: atom(),
          model: String.t() | nil,
          doing: String.t() | nil,
          command?: boolean(),
          cpu: float() | nil,
          rss: non_neg_integer(),
          domain: :work | :personal | nil
        }

  @doc "The processes of each session, by its id, from the harness's own and all there are."
  @spec trees([{String.t(), pos_integer()}], %{pos_integer() => proc()}) :: trees()
  def trees(roots, procs) do
    children = Enum.group_by(procs, fn {_pid, proc} -> proc.ppid end, &elem(&1, 0))
    groups = Enum.group_by(procs, fn {_pid, proc} -> proc.pgid end, &elem(&1, 0))

    for {id, root} <- roots, is_map_key(procs, root), into: %{} do
      {id, Map.take(procs, below([root | groups[root] || []], children, MapSet.new()))}
    end
  end

  defp below([], _children, seen), do: MapSet.to_list(seen)

  defp below([pid | rest], children, seen) do
    if pid in seen,
      do: below(rest, children, seen),
      else: below((children[pid] || []) ++ rest, children, MapSet.put(seen, pid))
  end

  @doc """
  What each tree takes: `{id, cpu, rss}`, the busiest first. The CPU is a share of all `cores`
  over the `passed` milliseconds since the trees `before`, or nil without them.
  """
  @spec used(trees(), trees() | nil, pos_integer() | nil, pos_integer()) ::
          [{String.t(), float() | nil, non_neg_integer()}]
  def used(trees, before, passed, cores) do
    for {id, procs} <- trees do
      rss = procs |> Enum.map(fn {_pid, proc} -> proc.rss end) |> Enum.sum()
      {id, cpu(procs, before && (before[id] || %{}), passed, cores), rss}
    end
    |> Enum.sort_by(fn {_id, cpu, rss} -> {cpu || 0.0, rss} end, :desc)
  end

  defp cpu(procs, before, passed, cores) do
    counted = for {pid, %{ticks: n}} when is_integer(n) <- procs, do: {pid, n}

    cond do
      # macOS says the percent of one core itself.
      counted == [] ->
        share(
          (procs |> Enum.map(fn {_pid, proc} -> proc.cpu || 0.0 end) |> Enum.sum()) / 100,
          cores
        )

      before != nil and passed != nil and passed > 0 ->
        # One that came since the last look brings all it used.
        ticks = for {pid, n} <- counted, do: max(n - ((before[pid] || %{})[:ticks] || 0), 0)
        share(Enum.sum(ticks) / @ticks / (passed / 1000), cores)

      true ->
        nil
    end
  end

  defp share(cores_used, cores), do: min(cores_used / cores, 1.0)

  @doc """
  The sessions among `used` that work now, with their names and what each does. One that only
  waits for its next message is left out, whatever memory it holds. Without `doing?` no
  session is asked for its step.
  """
  @spec name([{String.t(), float() | nil, non_neg_integer()}], boolean()) :: [t()]
  def name(used, doing? \\ true) do
    ids = for {id, _cpu, _rss} <- used, do: id
    rows = Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})

    busy =
      for {id, cpu, rss} <- used, row = rows[id], working?(row), do: {row, cpu, rss}

    busy = Enum.take(busy, @most)
    sessions = for {row, _cpu, _rss} <- busy, do: row
    names = names(sessions)
    domains = Scope.session_domains(sessions)
    doing = if doing?, do: doing(sessions), else: %{}

    for {row, cpu, rss} <- busy do
      {slug, name} = names[row.id]
      {step, command?} = doing[row.id] || {nil, false}

      %{
        session_id: row.id,
        slug: slug,
        name: name,
        harness: row.harness,
        model: row.model,
        doing: step,
        command?: command?,
        cpu: cpu,
        rss: rss,
        domain: domains[row.id]
      }
    end
  end

  # As its row in the sidebar says it, so that its machine counts the same ones there.
  defp working?(session), do: Presence.of(session) == :working

  defp names(sessions) do
    threads =
      titles(
        from(t in Thread, select: {t.id, t.title}),
        for(s <- sessions, s.thread_id, do: s.thread_id)
      )

    agents =
      titles(
        from(a in Agent, select: {a.id, {a.slug, a.name}}),
        for(s <- sessions, s.agent_id, do: s.agent_id)
      )

    refs = for %{kind: :worker, ticket_ref: "" <> _ = ref} <- sessions, uniq: true, do: ref

    workers =
      if refs == [],
        do: %{},
        else:
          Map.new(
            Repo.all(
              from w in Worker, where: w.ticket_ref in ^refs, select: {w.ticket_ref, w.title}
            )
          )

    Map.new(sessions, fn session ->
      {agent_slug, agent} = agents[session.agent_id] || {nil, nil}

      {slug, name} =
        case session do
          %{kind: :chat, thread_id: "" <> _ = id} -> {id, threads[id] || agent}
          %{kind: :chat} -> {agent_slug, agent}
          %{kind: :worker, ticket_ref: "" <> _ = ref} -> {ref, workers[ref] || ref}
          %{kind: :helper} -> {session.id, Helpers.title(session) || Helpers.label(session)}
          _no_thread -> {nil, session.title || agent}
        end

      {session.id, {slug, name || "Agent"}}
    end)
  end

  defp titles(_query, []), do: %{}
  defp titles(query, ids), do: Map.new(Repo.all(from r in query, where: r.id in ^Enum.uniq(ids)))

  @doc """
  What each of the live `sessions` does now by its id, as `step/2` has it. One that is too busy
  to say so in time says nothing.
  """
  @spec doing([Session.t()]) :: %{String.t() => {String.t() | nil, boolean()}}
  def doing(sessions) do
    sessions
    |> Task.async_stream(&{&1.id, step(Live.running_step(&1.id, @doing_ms), &1.status)},
      max_concurrency: 8,
      timeout: @doing_ms * 2,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, step} -> [step]
      _late -> []
    end)
    |> Map.new()
  end

  @doc ~s(What a running call reads as, and whether it is a command's: `{"mix test", true}`.)
  @spec step(%{name: String.t(), input: term()} | nil, atom()) :: {String.t() | nil, boolean()}
  def step(%{name: name, input: input}, _status) do
    case Activity.call(name, input) do
      %{plumbing?: true} -> {"Thinking", false}
      %{shell?: true, head: "" <> _ = head} when head != "" -> {cut(head), true}
      call -> {cut(Enum.join([call.running | List.wrap(call[:target])], " ")), false}
    end
  end

  def step(nil, :running), do: {"Thinking", false}
  def step(nil, _status), do: {nil, false}

  defp cut(text),
    do: if(String.length(text) > @text, do: String.slice(text, 0, @text - 1) <> "…", else: text)
end
