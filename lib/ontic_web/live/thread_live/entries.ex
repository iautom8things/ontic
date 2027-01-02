defmodule OnticWeb.ThreadLive.Entries do
  @moduledoc """
  A thread's entries as data, with no process or database
  (ontic.web.threads.req.entries_and_chips, req.reattach_once,
  req.one_line_tool_rows, req.evidence_fold).

  An entry is a map with a DOM `id`, a `type` and an `at`:

    * `:you` - the owner's bubble, `you-<message id>`, with `text` and
      `queued`
    * `:thought` - one plain-text preview from the running turn, never stored
    * `:agent` - the agent's message, `msg-<harness message id>`, with
      `text` growing as deltas arrive and `head?`
    * `:made_up` - the messages the model made up after a reply's text
      (`Ontic.Harness.ACP.MadeUp`), `made-up-<harness message id>`, right
      after that text. `text` is nil until the message is done.
    * `:run` - what a finished turn did, one per turn, after its last
      message: `run-<first call id>`, or `run-m-<reply's message id>` for
      a turn that called nothing. It holds every call of the turn, each as
      `Ontic.Activity`'s words and its status, `evidence` (the turn's
      Evidence items, `evidence/1`), `command` (the name of the leading
      command Ontic sent the harness to start the turn, as the session
      reported it live (`command/2`), never guessed from the text), `reply`
      (the turn's last message, which
      Copy reply copies), `head?`, `pinned` (the failed call that ended
      the turn), `done?`, `at` (the turn's end) and `since` (the time
      its head line shows). It never holds raw input or output.
    * `:ask` and `:hold` - a stored call's hold, as its object, right where
      the call ran (`reattach/4` only)
    * `:files` - the files a `thread.show_file` call showed the owner,
      `files-<call id>`, right where the call ran, as soon as it finishes,
      live, from storage and in the session reader: `files` (each
      file's `path`, `name`, `from` and `to`), `missed` (a line per
      file it could not show), `caption` and `head?`. It holds no file
      text; the page reads the lines where they lie as it draws them.
    * `:terminal` - the terminal a completed `terminal.open` call opened,
      `terminal-<call id>`, right where the call ran, in the thread only:
      `terminal` (its `id` and `title`) and `head?`
    * `:part` - a chart from a completed `thread.show_part` call
    * `:council` - the council a completed `helpers.council` call asked,
      `council-<council id>`, right where the call ran, live and from
      storage (`reattach/4` only): `council_id` and `call_id`. The page
      adds its members as it draws it.
    * `:swarm` - the swarm a completed `swarm.start` call began,
      `swarm-<swarm id>`, right where the call ran, live and from
      storage (`reattach/4` only): `swarm_id` and `call_id`
    * `:proposal` - the Move into project card of a completed
      `thread.propose_project` call, `proposal-<item id>`, right where the
      call ran, live and from storage (`reattach/4` only): `proposal_id`
      and `call_id`
    * `:system` - a line from Ontic, `sys-<key>`, with `text`
    * `:switch` - where the thread moved to another harness, profile,
      model, effort or service tier (`switch/2`), `switch-<key>`, with
      `harness`, `profile`, `model`, `effort`, `service_tier` and `at`,
      the moment it took over

  While a turn runs its calls gather in the state for live Evidence, and
  `live/1` words the one work row the page shows for them. The run comes
  out when the turn ends, so it lands under the reply and moves nothing
  above it. `head?` marks the turn's first visible agent-side entry, the
  one that draws the agent's header: its first message, or the run of a
  turn that wrote nothing. Text that is empty after trimming opens no
  message.

  A call's status is :running, :waiting (an ask waits on the owner), :held (a
  hold waits on them), :completed, :failed, :denied or :stopped, the same
  live and stored: live, a denied approval gives :denied and a call still
  running when its turn ends gives :stopped; stored, a hold matched by
  tool_use_id gives :waiting, :held or :denied, a harness's declined call
  gives :denied, and an interrupted call or one with no result in a
  finished turn gives :stopped.

  What a program runs by itself is one kind of item: a subagent or a
  workflow (`work_started` to `work_done`), or a background command,
  monitor, timer or loop (`job_started` to `job_done`), which a run lists
  under `jobs` and `live_jobs/1` gives while it goes on. Both never add an
  entry while they run: `live_work/1` lists them for the
  workbench's Lineage, and they stay there after their turn ends
  until each finishes. A turn's run carries its `subagents`. One that
  finishes after its turn ended queues `{run id, subagent}` in `settled`,
  which the page takes with `take_settled/1` and folds into the run with
  `settle_run/2`. `stop_work/2` stops what is left when the session ends.

  `reattach/4` builds what a page shows when it mounts or reconnects on a
  live session: the finished messages from storage, then the running
  turn's ring. A message in both, matched by harness message id, comes from
  the ring alone. Where the ring carries no message id, storage gives the
  turns before the running one and the running turn's prompt, and the ring
  gives the rest of the running turn. Storage holds that prompt once it
  holds as many prompts as the running turn's place among them; before then
  it gives every turn it holds. `step/2` folds one stamped event into the
  state and answers the entries it adds or changes; an event whose seq the
  page has seen does nothing, so a ring event and its broadcast never show
  twice.
  """

  alias Ontic.{Activity, Attachments, Messages}
  alias Ontic.Agents.Presence
  alias Ontic.Harness.{Subagent, Workflow}
  alias Ontic.Runtime.{Inbox, Notices}
  alias Ontic.Threads.{Provenance, Said}
  alias OnticWeb.Components.Marks
  alias OnticWeb.Markdown
  alias OnticWeb.ThreadComponents

  @marker ~r/\[\[(f-\w+)\]\]/

  # The start of a marker the text may still be finishing: a prefix of one
  # that runs to the end of the text.
  @open_marker ~r/\[(?:\[(?:f(?:-\w*\]?)?)?)?\z/

  defstruct msgs: %{},
            thought: nil,
            made_up: nil,
            seq: 0,
            turn: nil,
            n: 0,
            text?: false,
            last_at: nil,
            run: nil,
            runs: %{},
            calls: %{},
            requests: %{},
            head?: false,
            last: nil,
            reply: nil,
            texts: [],
            head_at: nil,
            command: nil,
            open?: false,
            work: %{},
            work_order: [],
            turn_work: [],
            work_runs: %{},
            last_run_id: nil,
            settled: [],
            images: %{},
            plan: []

  @type t :: %__MODULE__{}

  @typedoc """
  A harness subagent as the page shows it, live in Lineage and settled
  in its turn's run (`run.subagents`).
  """
  @type subagent :: %{
          work_id: String.t(),
          name: String.t() | nil,
          agent_type: String.t() | nil,
          call_id: String.t() | nil,
          background?: boolean(),
          status: :running | :completed | :failed | :stopped,
          last_action: String.t() | nil,
          tool_uses: non_neg_integer() | nil,
          tokens: non_neg_integer() | nil,
          duration_ms: non_neg_integer() | nil,
          summary: String.t() | nil,
          started_at: DateTime.t() | nil,
          ended_at: DateTime.t() | nil,
          kind: :subagent | :workflow | :command | :monitor | :timer | :loop
        }

  # The calls that start a subagent, on every harness.
  @spawn_tools ~w(Agent Task invoke_subagent spawn_agent)
  @updates ~w(model effort tokens tool_uses last_action every last_at rounds)a
  @summary_max 240
  # What an agent's head line can stand over.
  @answers ~w(agent run part images files terminal)a
  @type entry :: map()

  @doc """
  A switch divider (ontic.web.threads.req.switch_dividers): where the
  thread moved to `run`'s harness, model and effort, at `run.at`. `key`
  names it: the session that took over, so storage and a page that saw the
  switch live agree only on reload, or a live switch's own key.
  """
  @spec switch(map(), String.t()) :: map()
  def switch(run, key) do
    %{
      id: "switch-" <> key,
      type: :switch,
      harness: run.harness,
      profile: Map.get(run, :profile),
      model: run.model,
      effort: run.effort,
      service_tier: Map.get(run, :service_tier),
      access_program: Map.get(run, :access_program),
      at: run.at
    }
    |> then(&if(run[:reroute?], do: Map.put(&1, :reroute?, true), else: &1))
  end

  @doc """
  A continuity divider entry marking where a fresh rotated session
  (`handoff_from_id`) took over with carried world memory.
  """
  @spec continuity(map(), map()) :: map()
  def continuity(session, stats) do
    %{
      id: "continuity-" <> session.id,
      type: :continuity,
      session: session,
      stats: stats,
      at: nil
    }
  end

  @doc """
  Places the continuity divider at the handoff seam — right before the first
  entry timestamped at or after `session.started_at`. When all entries belong
  to the prior session (the new session has no entries yet), the divider sits
  at the bottom where the reader is. When there are no prior-session entries
  above it, it sits at the top.
  """
  @spec place_continuity([map()], map() | nil, map()) :: [map()]
  def place_continuity(
        entries,
        %{handoff_from_id: from_id, started_at: started_at} = session,
        stats
      )
      when is_binary(from_id) do
    divider = continuity(session, stats)

    case started_at do
      %DateTime{} ->
        {before, rest} =
          Enum.split_while(entries, fn entry ->
            case entry[:at] do
              %DateTime{} = at -> DateTime.compare(at, started_at) == :lt
              _ -> true
            end
          end)

        before ++ [divider | rest]

      _ ->
        [divider | entries]
    end
  end

  def place_continuity(entries, _session, _stats), do: entries

  @doc """
  Places each switch (`Ontic.Threads.switches/1`) as a divider before the
  first entry that came after it. A switch before every dated entry goes
  first only when `top?`, the page that reaches the thread's start;
  otherwise an earlier page carries it. One after every entry goes last.
  """
  @spec place_switches([map()], [map()], boolean()) :: [map()]
  def place_switches(entries, switches, top?) do
    first = Enum.find_value(entries, & &1[:at])

    switches
    |> Enum.filter(&(top? or (first != nil and DateTime.compare(&1.at, first) == :gt)))
    |> Enum.reduce(entries, fn run, entries ->
      {before, rest} = Enum.split_while(entries, &(&1[:at] == nil or not after?(&1.at, run.at)))
      before ++ [divider(run) | rest]
    end)
  end

  @doc """
  Places a divider where another model answered than before inside one session
  (`Ontic.Threads.Provenance.reroutes/1`), above the message that began that turn. `answers`
  are the turns of the conversation, so one that belongs to a later page waits for it.
  """
  @spec place_reroutes([map()], [map()], boolean()) :: [map()]
  def place_reroutes(entries, answers, top?) do
    first = Enum.find_value(entries, & &1[:at])
    last = entries |> Enum.reverse() |> Enum.find_value(& &1[:at])
    next = last && Enum.find_value(answers, &(&1.at && DateTime.after?(&1.at, last) && &1.at))

    answers
    |> Provenance.reroutes()
    |> Enum.filter(
      &(last != nil and (top? or DateTime.after?(&1.at, first)) and
          (next == nil or not DateTime.after?(&1.at, next)))
    )
    |> Enum.reduce(entries, fn run, entries ->
      {before, rest} = Enum.split_while(entries, &(&1[:at] == nil or not after?(&1.at, run.at)))
      # A message can be a moment older than the turn it began.
      {asked, before} = before |> Enum.reverse() |> Enum.split_while(&(&1.type == :you))
      Enum.reverse(before) ++ [divider(run) | Enum.reverse(asked)] ++ rest
    end)
  end

  @doc """
  Each entry of an agent with what answered its turn: `answer`, the harness of that turn, and
  as `note` its harness and model where the thread runs on another one `now`
  (`Ontic.Threads.Provenance.current/2`, ontic.web.threads.req.turn_provenance). A plain
  thread, whose `mark` is `:harness`, speaks as its harness: there `name` is the one that
  answered, and `note` the model alone. A helper's `name` is what that turn ran on.
  """
  @spec answered([map()], [map()], map(), term()) :: [map()]
  def answered(entries, answers, now, mark) do
    newest_first = Enum.reverse(answers)

    Enum.map(entries, fn
      %{type: type, at: %DateTime{} = at} = entry when type in @answers ->
        case Enum.find(newest_first, &(&1.at && not DateTime.after?(&1.at, at))) do
          nil -> entry
          answer -> Map.put(entry, :answer, told(answer, now, mark))
        end

      entry ->
        entry
    end)
  end

  # A helper goes by what it runs, so a turn from before a pick keeps the name it had then.
  defp told(%{helper?: true} = answer, now, _mark) do
    moved? = Provenance.earlier?(answer, %{harness: answer.harness, model: answer.asked})

    note =
      if moved? and Provenance.earlier?(answer, now), do: ThreadComponents.answer_words(answer)

    %{harness: answer.harness, name: Ontic.Helpers.label(answer.asked, answer.effort), note: note}
  end

  defp told(answer, now, :harness) do
    earlier? = answer.model != nil and Provenance.earlier?(answer, now)
    note = if earlier?, do: ThreadComponents.model_alone(answer)
    %{harness: answer.harness, name: Marks.harness_text(answer.harness), note: note}
  end

  defp told(answer, now, _own) do
    note = if Provenance.earlier?(answer, now), do: ThreadComponents.answer_words(answer)
    %{harness: answer.harness, name: nil, note: note}
  end

  defp divider(%{came: _} = move), do: move(move)
  defp divider(run), do: switch(run, run.id)

  @doc """
  The line where the thread went on in another project or folder
  (`Ontic.Threads.moves/1`), with what of the conversation came along.
  """
  @spec move(map()) :: map()
  def move(%{id: id, at: at, project: project, folder: folder, came: came} = move) do
    came =
      case came do
        :all -> "The whole conversation came along."
        :summary -> "A summary of the conversation came along."
        :none -> "The conversation did not come along."
      end

    %{
      id: "sys-move-" <> id,
      type: :system,
      text: "#{moved(move[:from])} #{project || "no project"}, #{folder}. #{came}",
      icon: "hero-folder-micro",
      at: at
    }
  end

  @doc "How a line about a move starts, with the machine the thread came from."
  @spec moved(String.t() | nil) :: String.t()
  def moved(nil), do: "Moved to"
  def moved(from), do: "Moved here from #{from} to"

  @doc """
  Place restart and deploy lines without reordering the transcript. Carry
  only lines before this window to the next page, including gaps between
  pages. Verification is live status and never starts a historical day.
  """
  def place_deploys(entries, lines, top?, receipt_ids) do
    first = Enum.find_value(entries, & &1[:at])
    {live, history} = Enum.split_with(lines, & &1[:verifying?])

    {here, earlier} =
      Enum.split_with(history, &(top? or (first != nil and after?(&1.at, first))))

    entries = Enum.reject(entries, &covered_deploy?(&1, receipt_ids))

    {place(entries, here), earlier, live}
  end

  @doc """
  Puts the line each failed turn left (`OnticWeb.ThreadLive.Thread.failed_turns/1`) in its
  place among a page's `entries`: the words the open page showed, or for a turn from before
  Ontic kept them only that it failed. A page starts and ends between two turns, so a turn
  is on the one that holds its time. `top?` is the first page of the transcript, `end?`
  its last.
  """
  @spec place_failed([map()], [map()], boolean(), boolean()) :: [map()]
  def place_failed(entries, [], _top?, _end?), do: entries

  def place_failed(entries, turns, top?, end?) do
    first = Enum.find_value(entries, & &1[:at])
    last = entries |> Enum.reverse() |> Enum.find_value(& &1[:at])

    lines =
      for turn <- turns,
          top? or after?(turn.ended_at, first),
          end? or begun_by?(turn, last),
          do: failed_line(turn)

    place(entries, lines)
  end

  # A harness can write its times in whole seconds.
  defp begun_by?(%{started_at: at}, %DateTime{} = last),
    do: DateTime.compare(at, DateTime.add(last, 1)) == :lt

  defp begun_by?(_turn, _last), do: false

  defp failed_line(turn) do
    %{
      id: failed_id("#{turn.session_id}-#{turn.seq}"),
      type: :system,
      text:
        turn.stop_detail ||
          "#{Marks.harness_text(turn.harness)} ended the turn with an error #{Ontic.Stamp.at(turn.ended_at)}.",
      at: turn.ended_at,
      failed?: true
    }
  end

  defp failed_id(turn), do: "sys-failed-" <> turn

  defp place(entries, lines) do
    Enum.reduce(lines, entries, fn line, acc ->
      {before, rest} = Enum.split_while(acc, &(not after?(&1[:at], line.at)))
      before ++ [line | rest]
    end)
  end

  @doc "Only hide the inbox delivery whose own deploy already has a system line."
  def covered_deploy?(%{type: :sent, sender: %{via: "deploy"}, id: "sent-" <> mid}, ids),
    do: MapSet.member?(ids, "sys-" <> mid)

  def covered_deploy?(_entry, _ids), do: false

  defp after?(%DateTime{} = at, %DateTime{} = switch_at),
    do: DateTime.compare(at, switch_at) != :lt

  defp after?(_at, _switch_at), do: false

  @doc "A fresh state, past `seq`."
  @spec new(non_neg_integer()) :: t()
  def new(seq \\ 0), do: %__MODULE__{seq: seq}

  @doc """
  What the work row says while a turn runs: `%{text: words, call: the
  running call or nil, waiting?: boolean}`. A call waiting on an ask reads Waiting on you, a
  running call its running words ("Running the backoff tests"), a message
  still open after the latest call reads Writing, since its text may wait
  in the session's pace before it shows, and anything else Thinking.
  Plumbing calls never show.
  """
  @spec live(t()) :: %{text: String.t(), call: map() | nil, waiting?: boolean()}
  def live(%__MODULE__{} = state) do
    calls =
      case open_run(state) do
        nil -> []
        run -> visible_calls(run)
      end

    running = Activity.live_text(calls)

    cond do
      Enum.any?(calls, &(&1.status in [:waiting, :held])) ->
        %{text: Presence.word(:waiting), call: nil, waiting?: true}

      running.call != nil ->
        %{text: running.text, call: running.call, waiting?: false}

      state.last == :text and Enum.any?(state.msgs, fn {_key, m} -> m.head? != nil end) ->
        %{text: "Writing", call: nil, waiting?: false}

      true ->
        %{text: "Thinking", call: nil, waiting?: false}
    end
  end

  @doc """
  Marks the turn the session just started with the leading command Ontic
  sent its harness (the session's `{:command, %{name: name}}`), so its run
  reads "Ran /name". A harness's own turn_started for that turn keeps it;
  one the agent started drops it.
  """
  @spec command(t(), String.t()) :: t()
  def command(%__MODULE__{} = state, name) when is_binary(name), do: %{state | command: name}

  @doc "The active turn's inspectable work, counting only settled steps."
  def progress(state) do
    with run when not is_nil(run) <- open_run(state),
         [_ | _] = calls <- evidence_calls(run) do
      finished =
        calls
        |> Activity.named()
        |> Enum.filter(&(&1.status in [:completed, :failed, :denied, :stopped]))

      last =
        finished
        |> Enum.reverse()
        |> Enum.max_by(&(&1[:ended_at] || ~U[1970-01-01 00:00:00Z]), DateTime, fn -> nil end)

      run =
        Map.merge(run, %{
          subagents: Enum.filter(state.turn_work, &agents?/1),
          jobs: Enum.reject(state.turn_work, &agents?/1)
        })

      %{run: run, done: length(finished), last: last}
    else
      _ -> nil
    end
  end

  def evidence_calls(run), do: Enum.reject(work_calls(run), &Map.has_key?(&1, :recipient_id))

  @doc "The running turn's run, still gathering calls, or nil."
  @spec open_run(t()) :: map() | nil
  def open_run(%__MODULE__{run: nil}), do: nil
  def open_run(%__MODULE__{run: id, runs: runs}), do: runs[id]

  @doc """
  What a finished turn's evidence row names: `%{refs: n, commands: n,
  facts: n}`, its Evidence items, the calls it ran (plumbing left out) and
  the facts those calls wrote, with `subagents: n` only when it ran any,
  or nil when it holds none of them. A call that started one of the
  turn's subagents counts as the subagent, not as a command, and a Code
  Mode script counts by the calls it ran (`Ontic.Activity.named/1`). `plan` is
  the step list the turn ended with, when it kept one.
  """
  @spec tally(map()) ::
          %{
            required(:refs) => non_neg_integer(),
            required(:commands) => non_neg_integer(),
            required(:facts) => non_neg_integer(),
            optional(:subagents) => pos_integer(),
            optional(:plan) => [Activity.plan_step()]
          }
          | nil
  def tally(%{type: :run} = run) do
    subagents = length(Map.get(run, :subagents, []))

    counts = %{
      refs: length(Map.get(run, :evidence, [])),
      commands:
        run
        |> evidence_calls()
        |> Activity.named()
        |> length(),
      facts: length(run_refs(run))
    }

    counts = if subagents > 0, do: Map.put(counts, :subagents, subagents), else: counts
    plan = Map.get(run, :plan, [])

    cond do
      plan != [] -> Map.put(counts, :plan, plan)
      counts.refs + counts.commands + counts.facts + subagents > 0 -> counts
      true -> nil
    end
  end

  @doc "Calls the thread can show on its work row, pinned line and evidence list."
  @spec visible_calls(map()) :: [map()]
  def visible_calls(run) do
    Enum.reject(run.calls, &(&1[:plumbing?] || hidden_write?(run[:write_scope], &1)))
  end

  @doc """
  A run's calls as its Work lists them: plumbing left out, and the calls
  that started a subagent the run lists on its own.
  """
  @spec work_calls(map()) :: [map()]
  def work_calls(run) do
    spawned = MapSet.new(Map.get(run, :subagents, []), & &1.call_id)

    Enum.reject(visible_calls(run), fn call ->
      call[:name] in @spawn_tools and MapSet.member?(spawned, call.call_id)
    end)
  end

  @doc "The subagents and workflows running now, in the order they started."
  @spec live_work(t()) :: [subagent()]
  def live_work(%__MODULE__{} = state), do: state |> live_items() |> Enum.filter(&agents?/1)

  @doc """
  The program's own agents for the workbench (ontic.web.threads.req.lineage): the running ones,
  then those the open turn or else the last one finished. `runs` are the page's.
  """
  @spec own_agents(t(), %{String.t() => map()}) :: [subagent()]
  def own_agents(%__MODULE__{} = state, runs) do
    last = if state.open?, do: state.turn_work, else: (runs[state.last_run_id] || %{})[:subagents]

    (live_work(state) ++ Enum.filter(last || [], &agents?/1))
    |> Enum.uniq_by(& &1.work_id)
  end

  @doc """
  What else the program runs by itself now: its background commands,
  monitors, timers and loops, in the order they started.
  """
  @spec live_jobs(t()) :: [subagent()]
  def live_jobs(%__MODULE__{} = state), do: state |> live_items() |> Enum.reject(&agents?/1)

  @doc "Whether the program goes on by itself: an agent, a command, a monitor or a loop. A timer only waits."
  @spec works?(t()) :: boolean()
  def works?(%__MODULE__{} = state), do: Enum.any?(live_items(state), &(&1.kind != :timer))

  defp live_items(%{work: work, work_order: order}), do: Enum.map(order, &work[&1])

  @doc """
  A run as its Activity shows it now: what still runs in its latest state,
  and, in the `latest?` turn, the jobs earlier turns left running, so
  nothing goes on unseen.
  """
  @spec with_live(map(), t(), boolean()) :: map()
  def with_live(run, state, latest?) do
    now = fn items -> Enum.map(items, &(state.work[&1.work_id] || &1)) end
    own = now.(Map.get(run, :jobs, []))
    listed = MapSet.new(own, & &1.work_id)

    earlier =
      if latest?, do: Enum.reject(live_jobs(state), &(&1.work_id in listed)), else: []

    Map.merge(run, %{subagents: now.(Map.get(run, :subagents, [])), jobs: earlier ++ own})
  end

  @doc """
  The item `id` names, of the open turn, still running or settled in one of `runs`, or an
  agent of a workflow, which then carries that workflow's id as
  `workflow_id`. nil when the page holds none.
  """
  @spec find_work(t(), map(), String.t()) :: map() | nil
  def find_work(state, runs, id) do
    items =
      live_items(state) ++
        state.turn_work ++
        Enum.flat_map(Map.values(runs), &(Map.get(&1, :subagents, []) ++ Map.get(&1, :jobs, [])))

    Enum.find(items, &(&1.work_id == id)) ||
      Enum.find_value(items, fn item ->
        agent = item.workflow && Enum.find(item.workflow.agents, &(&1[:id] == id))
        agent && Map.merge(agent, %{work_id: id, kind: :subagent, workflow_id: item.work_id})
      end)
  end

  defp agents?(%{kind: kind}), do: kind in [:subagent, :workflow]

  # Where a run lists an item.
  defp list(item), do: if(agents?(item), do: :subagents, else: :jobs)

  @doc "What a session (`Ontic.Runtime.info/1`) knows of its program's own work, for `reattach/6`."
  @spec work_snapshot(map()) :: %{
          live: [map()],
          finished: [map()],
          began: DateTime.t() | nil
        }
  def work_snapshot(info) do
    turn = Map.get(info, :current_turn) || %{}

    %{
      began: turn[:started_at],
      live: Map.get(info, :work, []) ++ Map.get(info, :jobs, []),
      finished: Map.get(info, :finished_work, []) ++ Map.get(info, :finished_jobs, [])
    }
  end

  @doc """
  The subagents that finished after their turn ended, as `{run id,
  subagent}` in the order they finished, and the state without them.
  """
  @spec take_settled(t()) :: {[{String.t(), subagent()}], t()}
  def take_settled(%__MODULE__{settled: settled} = state),
    do: {Enum.reverse(settled), %{state | settled: []}}

  @doc "A run with one of its subagents in its latest state, added when new."
  @spec settle_run(map(), subagent()) :: map()
  def settle_run(run, item) do
    run
    |> Map.put(list(item), put_work(Map.get(run, list(item), []), item))
    |> Map.update(:calls, [], &settle_calls(&1, [item]))
  end

  # A call that goes on by itself has the state of what it started.
  defp settle_calls(calls, jobs) do
    states =
      for %{call_id: id} = job when id != nil <- jobs, into: %{}, do: {id, job}

    Enum.map(calls, fn call ->
      case states[call[:call_id]] do
        %{status: status} = job when call.status in [:running, :stopped] ->
          %{call | status: status, ended_at: job.ended_at}

        _none ->
          call
      end
    end)
  end

  @doc """
  The session ended or died: every subagent still running stops at `at`,
  in its turn's run or queued in `settled`, and none is live.
  """
  @spec stop_work(t(), DateTime.t()) :: t()
  def stop_work(%__MODULE__{} = state, at) do
    Enum.reduce(state.work_order, state, fn id, state ->
      {state, []} = on(state, {:work_done, %{work_id: id, status: :stopped}}, at)
      state
    end)
  end

  @doc """
  A turn's Evidence: the items of every Evidence or References section its
  messages hold (`OnticWeb.Markdown.evidence/1`), in order. A turn whose
  messages hold none gives the paths and ids its last message names in
  inline code, each once, with nothing said about it.
  """
  @spec evidence([String.t()]) :: [%{ref: String.t(), what: String.t() | nil}]
  def evidence([]), do: []

  def evidence(texts) do
    case Enum.flat_map(texts, &elem(Markdown.evidence(&1), 1)) do
      [] -> named(List.last(texts))
      items -> items
    end
  end

  @fence_line ~r/\A[ \t]*(`{3,}|~{3,})(.*)\z/
  @inline_code ~r/`([^`\n]+)`/

  defp named(text) do
    text = text |> String.split("\n") |> outside_fences() |> Enum.join("\n")

    for [_, code] <- Regex.scan(@inline_code, text),
        ref = String.trim(code),
        Markdown.ref_kind(ref) != :code,
        uniq: true,
        do: %{ref: ref, what: nil}
  end

  # The lines outside fences, in one pass. A fence opens on a line of three
  # or more backticks or tildes at any indent, since a list item indents its
  # fences, and closes on a line of the same mark at least as long. One
  # left open runs to the end.
  defp outside_fences(lines) do
    {kept, _open} =
      Enum.reduce(lines, {[], nil}, fn line, {kept, open} ->
        case {open, fence(line)} do
          {nil, nil} -> {[line | kept], nil}
          {nil, {run, _info}} -> {kept, run}
          {open, {run, ""}} -> {kept, if(closes?(run, open), do: nil, else: open)}
          {open, _} -> {kept, open}
        end
      end)

    Enum.reverse(kept)
  end

  # A backtick fence's info string holds no backtick: ```x``` is inline code.
  defp fence(line) do
    with [run, info] <- Regex.run(@fence_line, line, capture: :all_but_first),
         false <- String.starts_with?(run, "`") and String.contains?(info, "`") do
      {run, String.trim(info)}
    else
      _ -> nil
    end
  end

  defp closes?(run, open),
    do: binary_part(run, 0, 1) == binary_part(open, 0, 1) and byte_size(run) >= byte_size(open)

  @doc """
  A stored call (`Ontic.Harness.message`'s `tools` item) as the call
  detail reads it: name, input, output, the status the thread shows for it
  (:denied, :stopped, :failed or :completed, and :stopped for a call with
  no result) and its times, with the `script_id` of the Code Mode script
  that ran it.
  """
  @spec stored_raw(map()) :: map()
  def stored_raw(tool) do
    %{
      name: tool.name,
      input: Map.get(tool, :input),
      output: Map.get(tool, :output),
      status: with(:none <- stored_status(tool), do: :stopped),
      started_at: time(Map.get(tool, :started_at)),
      ended_at: time(Map.get(tool, :ended_at)),
      truncated?: tool[:truncated?] == true
    }
    |> script_of(tool)
  end

  # Claude stamps a script's calls with the script's end, so they carry no
  # time of their own; `script_id` says so and places them under it.
  defp script_of(call, %{script_id: id}) when is_binary(id), do: Map.put(call, :script_id, id)
  defp script_of(call, _tool), do: call

  @doc """
  The call detail's words from its raw record: `Ontic.Activity`'s words,
  with its result's (the hint, the error line) once the call settled.
  """
  @spec raw_words(map()) :: map()
  def raw_words(%{name: name, input: input, status: status} = raw) do
    call = Activity.call(name, input)

    if status in [:completed, :failed] do
      opts = [truncated?: Map.get(raw, :truncated?) == true]
      Map.merge(call, Activity.result(call, input, Map.get(raw, :output), status, opts))
    else
      Map.put(call, :status, status)
    end
  end

  @doc """
  The entries of a live session from storage's `messages` and the running
  turn's `ring` (stamped events, in seq order), and the state that keeps
  extending the ring's open message and gathering its turn's calls.
  `running` is the running turn's place among the prompts storage holds
  (1 for the harness session's first), or nil when no turn runs. `holds`
  are the session's ask, tool and draft holds, pending and settled, which
  give stored calls their waiting, held and denied statuses, and each
  stands as its object right where its call ran. `work_snapshot` is the
  session's subagents (`live` and `finished`, as `Ontic.Runtime.info/1`
  gives them): a stored turn's subagents take their latest state from it,
  and the live ones are kept, each settling into its turn's run
  when it finishes. Its `began` is when the running turn did: where storage
  names no message as the ring does (agy numbers its steps), an answer
  stored since then is the ring's own.
  """
  @spec reattach([map()], [map()], pos_integer() | nil, [map()]) :: {[entry()], t()}
  @spec reattach([map()], [map()], pos_integer() | nil, [map()], non_neg_integer()) ::
          {[entry()], t()}
  @spec reattach([map()], [map()], pos_integer() | nil, [map()], non_neg_integer(), map()) ::
          {[entry()], t()}
  def reattach(
        messages,
        ring,
        running,
        holds \\ [],
        before \\ 0,
        work_snapshot \\ %{live: [], finished: []}
      ) do
    ids = MapSet.new(for %{event: {_kind, %{message_id: id}}} when is_binary(id) <- ring, do: id)

    calls =
      MapSet.new(
        for %{event: {kind, %{call_id: id}}} <- ring,
            kind in [:tool_started, :tool_updated],
            do: id
      )

    began = work_snapshot[:began]

    # The last stored turn stays open only once storage holds the running
    # turn's prompt; before then every stored turn is finished.
    {stored, running?} =
      cond do
        not is_integer(running) ->
          {messages, false}

        MapSet.size(ids) == 0 ->
          through_prompt(messages, running)

        Enum.any?(messages, &MapSet.member?(ids, &1.message_id)) ->
          {Enum.reject(messages, &MapSet.member?(ids, &1.message_id)), true}

        began ->
          {Enum.reject(messages, &(&1.role == :assistant and since?(&1, began))),
           Enum.any?(messages, &(starts_turn?(&1) and since?(&1, began)))}

        true ->
          {messages, false}
      end

    {from_storage, open} = stored_entries(stored, calls, index(holds), running?, true, before)
    {from_storage, state} = rework(from_storage, open, work_snapshot, is_integer(running))

    {state, from_ring} =
      Enum.reduce(ring, {state, []}, fn stamped, {state, acc} ->
        {state, changed} = step(state, stamped)
        gone = dropped(stamped)
        {state, acc |> Enum.reject(&(&1.id in gone)) |> merge(changed)}
      end)

    {upgrade(from_storage, from_ring), state}
  end

  @doc "The ids of the entries a stamped event takes off the page."
  @spec dropped(map()) :: [String.t()]
  def dropped(%{event: {:message_dropped, %{message_id: id}}}),
    do: ["msg-" <> id, "made-up-" <> id]

  def dropped(_stamped), do: []

  # A ring entry under a stored entry's id, such as a stored Read's
  # picture a later thread.show_image captions, takes that entry's place,
  # so no id shows twice.
  defp upgrade(from_storage, from_ring) do
    by_id = Map.new(from_ring, &{&1.id, &1})
    stored = MapSet.new(from_storage, & &1.id)

    Enum.map(from_storage, &Map.get(by_id, &1.id, &1)) ++
      Enum.reject(from_ring, &MapSet.member?(stored, &1.id))
  end

  @doc """
  The entries of finished stored messages for the session reader: each
  turn's messages and the files a `thread.show_file` call showed, where
  it ran, then its run, calls with no result stopped. A turn that called
  nothing has no run there.
  """
  @spec stored([map()], [map()]) :: [entry()]
  def stored(messages, holds \\ []) do
    {entries, nil} = stored_entries(messages, MapSet.new(), index(holds), false, false, 0)
    Enum.reject(entries, &match?(%{type: :run, calls: []}, &1))
  end

  # Once storage holds the running turn's prompt, the `n`th, it is the last
  # one, and what follows it is the running turn's, which the ring gives.
  # Before then storage holds only finished turns.
  defp through_prompt(messages, n) do
    prompts = for {m, i} <- Enum.with_index(messages), starts_turn?(m), do: i

    if length(prompts) >= n,
      do: {Enum.take(messages, List.last(prompts) + 1), true},
      else: {messages, false}
  end

  defp since?(message, began) do
    at = at(message)
    at != nil and within_turn?(%{started_at: began, next_at: nil}, at)
  end

  # A message read during a turn belongs to that turn.
  defp starts_turn?(m), do: m.role == :user and not is_map_key(m, :mid_turn)

  defp index(holds), do: Enum.reduce(holds, %{}, &index_hold(&2, &1))

  @doc false
  def index_hold(index, hold) do
    index = Map.put(index, {:ref, hold.ref}, hold)

    case hold.payload && hold.payload["tool_use_id"] do
      id when is_binary(id) ->
        key = {:call, id}

        Map.update(index, key, hold, fn current ->
          if hold.n <= current.n, do: hold, else: current
        end)

      _ ->
        index
    end
  end

  # The live state picks up where storage left the running turn: its
  # calls so far, its messages' text and whether a message took its head.
  defp seed(nil), do: new()

  defp seed(open) do
    run = open.run

    %{
      new()
      | run: run && run.id,
        runs: if(run, do: %{run.id => run}, else: %{}),
        calls: if(run, do: Map.new(run.calls, &{&1.call_id, run.id}), else: %{}),
        head?: open.head?,
        head_at: open.head_at,
        last: open.last,
        reply: open.reply,
        texts: open.texts,
        turn_work: Map.get(open, :subagents, []) ++ Map.get(open, :jobs, []),
        images: Map.get(open, :images, %{}),
        plan: Enum.reduce((run && run.calls) || [], [], &(&1[:plan_steps] || &2))
    }
  end

  # The stored runs' subagents take what the session knows of them, and
  # its live subagents are kept, each tied to the run it settles in.
  defp rework(entries, open, snapshot, running?) do
    live = Enum.map(Map.get(snapshot, :live, []), &work_item(&1, :running))
    finished = Enum.map(Map.get(snapshot, :finished, []), &work_item(&1, &1[:status]))
    known = Map.new(finished ++ live, &{&1.work_id, &1})
    jobs = Enum.reject(Enum.reverse(finished) ++ live, &agents?/1)

    entries =
      Enum.map(entries, fn
        %{type: :run} = run ->
          run |> Map.put(:subagents, known_work(run, known)) |> put_jobs(run.calls, jobs)

        entry ->
          entry
      end)

    open =
      open &&
        %{open | subagents: known_work(open, known)}
        |> put_jobs((open.run && open.run.calls) || [], jobs)

    runs = for %{type: :run} = run <- entries, do: run
    last = List.last(runs)

    state = %{seed(open) | open?: running?, last_run_id: last && last.id}

    state =
      Enum.reduce(live, state, fn item, state ->
        state = %{state | work: Map.put(state.work, item.work_id, item)}
        state = %{state | work_order: state.work_order ++ [item.work_id]}

        cond do
          open && Enum.any?(open.subagents ++ open.jobs, &(&1.work_id == item.work_id)) ->
            state

          run = Enum.find(runs, &owns_work?(&1, item)) ->
            %{state | work_runs: Map.put(state.work_runs, item.work_id, run.id)}

          running? ->
            %{state | turn_work: state.turn_work ++ [item]}

          true ->
            state
        end
      end)

    {entries, state}
  end

  # The jobs a run's own calls started.
  defp put_jobs(run, calls, jobs) do
    ids = MapSet.new(calls, & &1.call_id)
    jobs = Enum.filter(jobs, &(&1.call_id != nil and &1.call_id in ids))
    run = Map.put(run, :jobs, jobs)

    case run do
      %{calls: calls} -> %{run | calls: settle_calls(calls, jobs)}
      _open -> run
    end
  end

  defp known_work(run, known) do
    Enum.map(Map.get(run, :subagents, []), fn item ->
      case Map.fetch(known, item.work_id) do
        {:ok, now} -> Map.merge(item, present(now))
        :error -> item
      end
    end)
  end

  defp owns_work?(run, item) do
    Enum.any?(Map.get(run, :subagents, []), &(&1.work_id == item.work_id)) or
      (item.call_id != nil and Enum.any?(run.calls, &(&1.call_id == item.call_id)))
  end

  # A subagent in the page's shape from a session's work item or event.
  defp work_item(info, status) do
    kind = info[:shows] || if(info[:workflow], do: :workflow, else: :subagent)
    kind = if Map.has_key?(info, :job_id) and kind == :subagent, do: :command, else: kind

    %{
      work_id: info[:work_id] || info.job_id,
      kind: kind,
      workflow: info[:workflow],
      command: info[:command],
      every: info[:every],
      next_at: info[:next_at],
      last_at: info[:last_at],
      rounds: info[:rounds],
      name: info[:name],
      agent_type: info[:agent_type],
      model: info[:model],
      effort: info[:effort],
      call_id: info[:call_id],
      background?: info[:background?] == true,
      status: status,
      last_action: info[:last_action],
      tool_uses: info[:tool_uses],
      tokens: info[:tokens],
      duration_ms: info[:duration_ms],
      summary: info[:summary],
      started_at: info[:started_at],
      ended_at: info[:ended_at]
    }
  end

  defp present(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  # A stored call that started a subagent, as the subagent: its id from the
  # result Claude or Codex wrote, or the agentId line in its output, else
  # the call's own id, as agy's live launch has it. Its name and type read
  # as the live launch reads them (Ontic.Harness.Subagent.identity/3).
  defp stored_work(%{name: name} = tool, call) when name in @spawn_tools do
    meta = Map.get(tool, :subagent_meta) || %{}
    input = if is_map(Map.get(tool, :input)), do: tool.input, else: %{}
    output = Map.get(tool, :output)

    # A background subagent's result says only that it started; with no
    # later word from the session it reads done.
    status =
      case {meta[:status], call.status} do
        {nil, :failed} -> :failed
        {nil, status} when status in [:stopped, :denied] -> :stopped
        {nil, _call} -> :completed
        {status, _call} -> status
      end

    %{
      kind: :subagent,
      workflow: nil,
      work_id: meta[:agent_id] || agent_id(output) || tool.call_id,
      call_id: tool.call_id,
      model: meta[:model] || text(input["model"]),
      effort: meta[:effort],
      background?: input["run_in_background"] == true,
      status: status,
      last_action: nil,
      tool_uses: meta[:tool_uses],
      tokens: meta[:tokens],
      duration_ms: meta[:duration_ms],
      summary: if(meta[:status] == :completed, do: clip(output)),
      started_at: call.started_at,
      ended_at: call.ended_at
    }
    |> Map.merge(Subagent.identity(%{"name" => meta[:name]}, input, nil))
  end

  # A stored workflow, by the task id its launch gave. Its agents come from
  # the session, or from what the program wrote down once it is opened.
  defp stored_work(%{name: "Workflow"} = tool, call) do
    output = Map.get(tool, :output)

    with true <- is_binary(output),
         [id] <- Regex.run(~r/\bTask ID: (\S+)/, output, capture: :all_but_first) do
      name = Regex.run(~r/^Summary: (.+)/m, output, capture: :all_but_first)

      %{
        work_id: id,
        name: name && hd(name),
        workflow: %{phases: [], agents: []},
        call_id: tool.call_id,
        background?: true,
        started_at: call.started_at
      }
      |> work_item(:completed)
    else
      _none -> nil
    end
  end

  defp stored_work(_tool, _call), do: nil

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp agent_id(output) when is_binary(output) do
    case Regex.run(~r/agentId: ([A-Za-z0-9_-]+)/, output, capture: :all_but_first) do
      [id] -> id
      nil -> nil
    end
  end

  defp agent_id(_output), do: nil

  defp clip(text) when is_binary(text) do
    text = text |> String.replace(~r/\s+/, " ") |> String.trim()

    cond do
      text == "" -> nil
      String.length(text) > @summary_max -> String.slice(text, 0, @summary_max - 1) <> "…"
      true -> text
    end
  end

  defp clip(_text), do: nil

  ## Storage

  # The stored messages folded turn by turn, the same way step/2 folds the
  # live stream: a prompt starts a turn, its calls gather in one run, and
  # the run comes after the turn's last message. With `objects?` a call's
  # hold stands as its object where the call ran. The running turn's
  # stored part comes back as the seed of the live state, not as a run.
  defp stored_entries(messages, ring_calls, holds, running?, objects?, before) do
    last_prompt =
      messages |> Enum.with_index() |> Enum.filter(&starts_turn?(elem(&1, 0))) |> List.last()

    last_prompt = if last_prompt, do: elem(last_prompt, 1), else: -1

    {acc, st} =
      messages
      |> Enum.with_index()
      |> Enum.reduce({[], turn(before, false, MapSet.new())}, fn
        {%{role: :user, mid_turn: true} = m, _i}, {acc, st} ->
          {[m |> stored_prompt() |> Map.merge(%{turn: st.turn, read_at: at(m)}) | acc], st}

        {%{role: :user} = m, i}, {acc, st} ->
          acc = finish_stored(acc, st)
          # A wake starts its turn with no bubble, as the live turn opened
          # (ontic.web.threads.req.wake_quiet).
          acc =
            if Map.has_key?(m, :wake),
              do: acc,
              else: Enum.reduce(stored_prompts(m), acc, &[Map.put(&1, :turn, st.turn + 1) | &2])

          next = turn(st.turn + 1, running? and i == last_prompt, st.shown)
          {acc, Map.merge(next, Map.take(m, [:session_id, :turn_seq]))}

        {%{role: :compaction} = m, _i}, {acc, st} ->
          {[compact_entry(m) | acc], st}

        {m, _i}, {acc, st} ->
          stored_message(m, acc, st, ring_calls, holds, objects?)
      end)

    if st.open?,
      do: {Enum.reverse(acc), order_turn(st)},
      else: {acc |> finish_stored(st) |> Enum.reverse(), nil}
  end

  @doc """
  The divider where the harness compacted the context
  (ontic.web.threads.req.compact_divider): its trigger, the tokens before
  and after it when known, and whether a summary opens from it.
  """
  @spec compact_entry(map()) :: entry()
  def compact_entry(m) do
    %{
      id: "compact-" <> m.message_id,
      type: :compact,
      compact_id: m.message_id,
      trigger: m[:trigger],
      pre_tokens: m[:pre_tokens],
      post_tokens: m[:post_tokens],
      summary?: m[:summary?] == true,
      at: at(m)
    }
  end

  defp turn(n, open?, shown),
    do: %{
      turn: n,
      run: nil,
      head?: false,
      last: nil,
      open?: open?,
      texts: [],
      reply: nil,
      head_at: nil,
      shown: shown,
      subagents: [],
      jobs: [],
      images: %{}
    }

  @doc "Matches a history prompt to its inbox delivery, when the turn has one."
  def prompt_delivery(deliveries, %{message_id: id} = prompt) do
    at = at(prompt)
    Enum.find(deliveries, &(&1.message_id == id)) || Enum.find(deliveries, &within_turn?(&1, at))
  end

  @doc "The deliveries of the notices that ran as one turn, in their order."
  def notice_deliveries(deliveries, %{started_at: start}, n) do
    deliveries
    |> Enum.filter(&(&1.started_at == start and &1.via in Notices.vias()))
    |> Enum.take(n)
  end

  defp within_turn?(
         %{started_at: start, next_at: next},
         %DateTime{microsecond: {_, precision}} = at
       ) do
    # A harness can log the prompt in the same tick as the more precise Ontic turn start.
    unit = 10 ** (6 - precision)
    first_tick = div(DateTime.to_unix(start, :microsecond), unit)
    prompt_tick = div(DateTime.to_unix(at, :microsecond), unit)

    first_tick <= prompt_tick and
      (is_nil(next) or prompt_tick < div(DateTime.to_unix(next, :microsecond), unit))
  end

  defp within_turn?(_delivery, nil), do: false

  @doc """
  The id of the entry a stored prompt draws as, after `prompt_senders`
  has matched it to its inbox delivery, so Find lands on the same entry
  the thread drew (ontic.web.threads.req.thread_find).
  """
  @spec prompt_entry_id(map(), String.t()) :: String.t()
  def prompt_entry_id(m, query) do
    case stored_prompts(m) do
      [entry] ->
        entry.id

      [_line | notices] ->
        Enum.find(notices, hd(notices), &Ontic.Search.Words.match(&1.text, query)).id
    end
  end

  # A prompt draws as one entry. Notices that ran as one turn draw as a line and
  # one entry each, under the ids they had when the agent read them.
  defp stored_prompts(m) do
    case Notices.read(prompt_text(m.text, m[:via])) do
      nil ->
        [stored_prompt(m)]

      texts ->
        deliveries = m[:notices] || []
        id = m[:inbox_message_id] || m.message_id

        notices =
          for {text, i} <- Enum.with_index(texts) do
            delivery = Enum.at(deliveries, i)
            id = if delivery, do: delivery.message_id, else: "#{id}-#{i}"
            sent_prompt(id, text, at(m), Inbox.remote_sender(delivery))
          end

        [notices_line(id, length(texts), at(m)) | notices]
    end
  end

  @doc "The line above the notices that ran as one turn (ontic.web.threads.req.notices_together)."
  def notices_line(id, n, at),
    do: %{
      id: "sys-notices-" <> id,
      type: :system,
      tone: "quiet",
      text: Notices.line(n),
      at: at
    }

  # Harness history stores every prompt as user-role. The stamp or inbox
  # delivery distinguishes a peer or system turn from the owner's bubble.
  defp stored_prompt(m) do
    text = prompt_text(m.text, m[:via])
    id = Map.get(m, :inbox_message_id, m.message_id)

    case sent_prompt(id, text, at(m), m[:sender]) do
      nil -> manual_prompt(m, text)
      entry -> entry
    end
  end

  @doc """
  A delivered peer or system prompt, without the wire header. A sender
  from another machine, read from its inbox row, names that machine.
  """
  def sent_prompt(id, text, at, sender \\ nil) do
    case {Inbox.stamped(text), sender} do
      {{_stamped, body}, %{instance: _} = remote} -> sent_entry(id, remote, body, at)
      {{stamped, body}, _sender} -> sent_entry(id, stamped, body, at)
      {nil, nil} -> nil
      {nil, sender} -> sent_entry(id, sender, text, at)
    end
  end

  defp sent_entry(id, sender, body, at),
    do: %{id: "sent-" <> id, type: :sent, sender: sender, text: body, at: at}

  defp manual_prompt(m, text) do
    if text == OnticWeb.ThreadLive.retry_text() do
      %{
        id: "sys-retry-" <> m.message_id,
        type: :system,
        icon: "hero-arrow-path-micro",
        tone: "quiet",
        text: "You retried the interrupted turn.",
        at: at(m)
      }
    else
      %{
        id: "you-s-" <> m.message_id,
        attachments: Map.get(m, :attachments, []),
        type: :you,
        text: text,
        at: at(m),
        queued: false
      }
    end
  end

  # A stored thread.show_file call's files stand right after it, in the
  # thread and in the session reader, which is the only page a helper's
  # files show on.
  defp stored_shown(acc, st, call, at, input) do
    kind = shown_kind(call)

    # The session reader has no workbench to open it in.
    if kind && not (kind == :terminal and st[:session_id] != nil) do
      {entry, upgrades, images} = once(st.images, shown_entry(call, false, at, input))
      acc = Enum.reduce(upgrades, acc, &replace_entry(&2, &1))

      case entry do
        nil ->
          {acc, %{st | images: images}}

        entry ->
          {head?, st} = take_head(st, at)
          entry = %{entry | head?: head?}

          entry =
            if entry.type == :part or (entry.type == :files and st[:session_id] != nil),
              do: Map.put(entry, :session_id, st[:session_id]),
              else: entry

          {[entry | acc], %{st | images: remember(images, entry)}}
      end
    else
      {acc, st}
    end
  end

  defp replace_entry(acc, %{id: id} = entry),
    do: Enum.map(acc, &if(&1.id == id, do: entry, else: &1))

  # Each picture shows once a turn (ontic.web.threads.req.image_once):
  # `seen` maps an attachment id to the entry that shows it. A picture the
  # turn already showed leaves the new entry; one with nothing new left
  # stands for nothing. A caption the new entry gives fills the earlier
  # entry's empty one, so thread.show_image or media.generate_image after a
  # Read of the same file upgrades that Read's picture in place, under its
  # own id, in the stored thread and the live one alike. `shown` names those
  # that an agent showed on purpose, and the earlier entry takes them over.
  # Returns the entry to show or nil, the earlier entries to show again, and
  # `seen`.
  @spec once(map(), entry()) :: {entry() | nil, [entry()], map()}
  defp once(seen, %{type: :images} = entry) do
    {again, fresh} = Enum.split_with(entry.images, &Map.has_key?(seen, image_id(&1)))

    {upgrades, seen} =
      again
      |> Enum.map(&seen[image_id(&1)])
      |> Enum.uniq_by(& &1.id)
      |> Enum.map(&{&1, upgraded(&1, entry)})
      |> Enum.reject(fn {earlier, now} -> earlier == now end)
      |> Enum.map_reduce(seen, fn {_earlier, now}, seen -> {now, remember(seen, now)} end)

    case fresh do
      [] -> {nil, upgrades, seen}
      fresh -> {%{entry | images: fresh}, upgrades, seen}
    end
  end

  defp once(seen, entry), do: {entry, [], seen}

  defp upgraded(earlier, entry) do
    mine = Enum.map(earlier.images, &image_id/1)
    shown = Enum.uniq(earlier.shown ++ Enum.filter(entry.shown, &(&1 in mine)))
    %{earlier | caption: earlier.caption || entry.caption, shown: shown}
  end

  defp remember(seen, %{type: :images, images: images} = entry),
    do: Enum.reduce(images, seen, &Map.put(&2, image_id(&1), entry))

  defp remember(seen, _entry), do: seen

  defp image_id(%{id: id}), do: id
  defp image_id(%{"id" => id}), do: id

  # A stored helpers.council call's council stands right after it, in the
  # thread only: the session reader keeps the call's line.
  defp stored_council(acc, call, at) do
    case council_entry(call, at) do
      nil -> acc
      entry -> [entry | acc]
    end
  end

  # A stored thread.propose_project call's card stands right after it, in
  # the thread only.
  defp stored_proposal(acc, %{status: :completed, proposal_id: id, call_id: call_id}, at),
    do: [proposal(call_id, id, at) | acc]

  defp stored_proposal(acc, _call, _at), do: acc

  # A stored workers.start call's card stands right after it in the parent thread.
  defp stored_worker_start(acc, %{status: :completed, worker_ref: ref, call_id: call_id}, at),
    do: [worker_start(call_id, ref, at) | acc]

  defp stored_worker_start(acc, _call, _at), do: acc

  # A stored swarm.start call's card stands right after it, in the thread only.
  defp stored_swarm(acc, %{status: :completed, swarm_id: id, call_id: call_id}, at),
    do: [swarm(call_id, id, at) | acc]

  defp stored_swarm(acc, _call, _at), do: acc

  defp stored_message(m, acc, st, ring_calls, holds, objects?) do
    st = Map.merge(st, Map.take(m, [:session_id, :turn_seq]))

    {acc, st} =
      if is_binary(m.text) and String.trim(m.text) != "" do
        {head?, st} = take_head(st, at(m))

        entry = %{
          id: "msg-" <> m.message_id,
          type: :agent,
          text: m.text,
          at: at(m),
          done: true,
          head?: head?
        }

        {[entry | acc], %{st | last: :text, texts: [m.text | st.texts], reply: entry}}
      else
        {acc, st}
      end

    acc =
      case m do
        %{made_up: text} -> [made_up(m.message_id, text, at(m)) | acc]
        _said -> acc
      end

    acc = if m[:stopped], do: [stopped(m) | acc], else: acc

    m
    |> Map.get(:tools, [])
    |> Enum.reject(&MapSet.member?(ring_calls, &1.call_id))
    |> Enum.reduce({acc, st}, fn tool, {acc, st} ->
      {call, hold} = stored_call(tool, m, holds)

      run =
        case st.run do
          nil -> new_run(call, st.turn, at(m))
          run -> %{run | calls: [call | run.calls]}
        end

      # A decision stands where it was asked, and its call goes on by itself.
      asked = hold || (call[:asked_ref] && Map.get(holds, {:ref, call.asked_ref}))
      {acc, st} = if objects?, do: object(acc, st, asked), else: {acc, st}
      {acc, st} = stored_shown(acc, st, call, call.ended_at || at(m), Map.get(tool, :input))
      acc = if objects?, do: stored_council(acc, call, call.ended_at || at(m)), else: acc
      acc = if objects?, do: stored_proposal(acc, call, call.ended_at || at(m)), else: acc
      acc = if objects?, do: stored_worker_start(acc, call, call.ended_at || at(m)), else: acc
      acc = if objects?, do: stored_swarm(acc, call, call.ended_at || at(m)), else: acc
      st = add_stored_work(st, stored_work(tool, call))
      {acc, %{st | run: run, last: {:call, call.call_id}}}
    end)
  end

  # One subagent per id: Codex's rollout can hold its start twice.
  defp add_stored_work(st, nil), do: st

  # The second start keeps the first, adding the model and effort it named.
  defp add_stored_work(st, item) do
    if Enum.any?(st.subagents, &(&1.work_id == item.work_id)) do
      models = Map.take(item, [:model, :effort]) |> present()

      subagents =
        Enum.map(st.subagents, fn
          %{work_id: id} = known when id == item.work_id ->
            Map.merge(known, Map.reject(models, fn {key, _value} -> known[key] != nil end))

          known ->
            known
        end)

      %{st | subagents: subagents}
    else
      %{st | subagents: st.subagents ++ [item]}
    end
  end

  # A hold stands once, as its object, where the first call it owns ran.
  defp object(acc, st, %{kind: kind} = hold) do
    entry = hold_entry(hold)

    if kind in Presence.hold_kinds() and not MapSet.member?(st.shown, entry.id),
      do: {[entry | acc], %{st | shown: MapSet.put(st.shown, entry.id)}},
      else: {acc, st}
  end

  defp object(acc, st, _hold), do: {acc, st}

  defp stored_call(tool, m, holds) do
    name = tool.name
    input = Map.get(tool, :input)
    call = Activity.call(name, input)
    output = Map.get(tool, :output)
    harness = stored_status(tool)

    result =
      if harness in [:completed, :failed],
        do: Activity.result(call, input, output, harness, truncated?: tool[:truncated?] == true),
        else: %{status: harness}

    call =
      call
      |> Map.merge(result)
      |> Map.put(:images, Map.get(tool, :images, []))
      |> Map.merge(Attachments.shown_image(call.tool, output))
      |> Map.merge(%{
        call_id: tool.call_id,
        name: name,
        owner?: Map.has_key?(result, :hold_ref),
        started_at: time(Map.get(tool, :started_at)) || at(m),
        ended_at: time(Map.get(tool, :ended_at))
      })
      |> script_of(tool)
      |> sent_message_id(
        if(call.tool in ["messages.send", "messages.reply"], do: Messages.result_id(output))
      )
      |> council_id(output)
      |> proposal_id(output)
      |> worker_ref(output)
      |> swarm_id(output)
      |> pr_watch_id(output)
      |> written()

    hold =
      Map.get(holds, {:call, tool.call_id}) ||
        (call[:hold_ref] && Map.get(holds, {:ref, call.hold_ref}))

    {held(call, hold), hold}
  end

  defp stored_status(tool) do
    cond do
      Map.get(tool, :denied) -> :denied
      Map.get(tool, :stopped) -> :stopped
      Map.get(tool, :error) -> :failed
      is_binary(Map.get(tool, :output)) -> :completed
      true -> :none
    end
  end

  # A call a hold owns reads the hold's state.
  defp held(call, nil), do: call
  defp held(call, hold), do: owned(call, hold)

  # A finished stored turn leaves its run; calls with no result read
  # stopped.
  defp finish_stored(acc, st) do
    case ended(order_turn(st), nil, [:none, :running]) do
      nil -> acc
      run -> [run | put_reply_actions(acc, run)]
    end
  end

  defp put_reply_actions(entries, %{id: run, reply: %{id: message}}) do
    case Enum.split_while(entries, &(&1.id != message)) do
      {before, [reply | after_reply]} -> before ++ [Map.put(reply, :reply_run, run) | after_reply]
      {_before, []} -> entries
    end
  end

  defp put_reply_actions(entries, _run), do: entries

  defp order_turn(st) do
    run = st.run && Map.update!(st.run, :calls, &Enum.reverse/1)
    %{st | run: run, texts: Enum.reverse(st.texts)}
  end

  # The run a finished turn leaves under its last message: every call it
  # ran, those in `stop` statuses stopped, the failure nothing came after
  # pinned, its Evidence and its reply, at the turn's end. A turn that
  # said nothing and called nothing but plumbing leaves none.
  defp ended(%{run: run, reply: reply} = turn, at, stop) do
    # A call that goes on by itself did not stop.
    left = for %{status: :running, call_id: id} <- Map.get(turn, :jobs, []), do: id

    calls =
      for call <- (run && run.calls) || [] do
        if call.status in stop and call.call_id not in left,
          do: %{call | status: :stopped, ended_at: call.ended_at || at},
          else: call
      end

    visible? = Enum.any?(calls, &(not Map.get(&1, :plumbing?, false)))

    if not visible? and reply == nil do
      nil
    else
      key = reply && String.replace_prefix(reply.id, "msg-", "")

      %{
        id: if(run, do: run.id, else: "run-m-" <> key),
        type: :run,
        turn: if(run, do: run.turn, else: turn[:turn]),
        head?: visible? and not turn.head?,
        open?: false,
        done?: true,
        pinned: pinned(calls, turn.last),
        at: at || (reply && reply.at) || (run && run.at),
        since: turn[:head_at] || (run && run.at),
        calls: calls,
        evidence: evidence(turn.texts),
        reply: reply && Map.take(reply, [:id]),
        command: turn[:command],
        subagents: Map.get(turn, :subagents, []),
        jobs: Map.get(turn, :jobs, []),
        plan: Map.get(turn, :plan, [])
      }
      |> Map.merge(Map.take(turn, [:session_id, :turn_seq]))
    end
  end

  defp pinned(calls, {:call, id}) do
    case Enum.find(calls, &(&1.call_id == id)) do
      %{status: :failed} -> id
      _ -> nil
    end
  end

  defp pinned(_calls, _last), do: nil

  defp take_head(%{head?: true} = st, _at), do: {false, st}
  defp take_head(st, at), do: {true, %{st | head?: true, head_at: at}}

  @doc false
  def prompt_text(text, "pm.workspace") do
    body =
      if String.starts_with?(text, "<ontic-context>\nPM workspace."),
        do: text,
        else: prompt_text(text)

    Inbox.Row.owner_text(%{via: "pm.workspace", text: body})
  end

  def prompt_text(text, _via), do: prompt_text(text)

  @doc false
  def prompt_text("<ontic-context>" <> _ = text) do
    case String.split(text, "</ontic-context>", parts: 2) do
      [_context, rest] -> String.trim_leading(rest, "\n")
      [_whole] -> text
    end
  end

  def prompt_text(text) when is_binary(text) do
    case Said.without_launch_lines(text) do
      ^text -> text
      block -> prompt_text(block)
    end
  end

  def prompt_text(_text), do: ""

  defp at(%{at: at}), do: time(at)
  defp at(_message), do: nil

  defp time(%DateTime{} = at), do: at

  defp time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp time(_at), do: nil

  # Later versions of an entry replace earlier ones in place.
  defp merge(acc, changed) do
    Enum.reduce(changed, acc, fn entry, acc ->
      case Enum.find_index(acc, &(&1.id == entry.id)) do
        nil -> acc ++ [entry]
        i -> List.replace_at(acc, i, entry)
      end
    end)
  end

  ## Runs

  defp new_run(call, turn, at) do
    %{
      id: "run-" <> call.call_id,
      type: :run,
      turn: turn,
      head?: false,
      open?: true,
      done?: false,
      pinned: nil,
      at: call[:started_at] || at,
      calls: [call]
    }
  end

  @doc "Whether a run draws anything: it has a call that is not plumbing, or a subagent."
  @spec visible?(map()) :: boolean()
  def visible?(%{calls: calls} = run),
    do:
      Enum.any?(calls, &(not Map.get(&1, :plumbing?, false))) or
        Map.get(run, :subagents, []) != []

  ## The live stream

  @doc """
  Folds one stamped event into `state`: `{state, entries}`, the entries
  the event adds or changes, in order. An event at or below the state's
  seq is one the page already shows and changes nothing. A call changes
  only the state, which `live/1` reads, until its turn ends and the run
  comes out.
  """
  @spec step(t(), map()) :: {t(), [entry()]}
  def step(%__MODULE__{seq: seen} = state, %{seq: seq}) when seq <= seen, do: {state, []}

  def step(state, %{seq: seq, at: at, event: {:thinking_delta, info}} = stamped) do
    entry =
      state.thought ||
        %{
          id: "thought-#{stamped[:session_id]}-#{seq}",
          type: :thought,
          at: at,
          text: "",
          message_id: info.message_id,
          live?: true
        }

    separator = if entry.message_id == info.message_id and entry.live?, do: "", else: "\n\n"

    entry = %{
      entry
      | text: entry.text <> separator <> info.text,
        message_id: info.message_id,
        live?: true
    }

    {%{state | seq: seq, last_at: at, thought: entry}, [entry]}
  end

  def step(state, %{seq: seq, at: at, event: event} = stamped) do
    {state, changed} = on(%{state | seq: seq, last_at: at}, event, at)

    case stamped do
      %{session_id: id, turn_seq: turn} ->
        {state,
         Enum.map(changed, fn
           %{type: :run} = run -> Map.put(run, :turn_key, {id, turn})
           entry -> entry
         end)}

      _ ->
        {state, changed}
    end
  end

  @doc """
  Ends the running turn as its turn_done would, for a session that ended
  with no turn event: its open messages finish and its run comes out.
  """
  @spec finish(t(), DateTime.t()) :: {t(), [entry()]}
  def finish(
        %__MODULE__{msgs: msgs, run: nil, reply: nil, thought: nil, made_up: nil} = state,
        _at
      )
      when msgs == %{},
      do: {state, []}

  def finish(%__MODULE__{} = state, at), do: on(state, {:turn_done, %{}}, at)

  @doc """
  Opens the turn a session moved into running. Claude, Codex and ACP stamp
  no turn_started on a prompted turn, so without this a subagent it starts
  would settle in the turn before.
  """
  @spec open_turn(t()) :: t()
  def open_turn(%__MODULE__{} = state), do: %{state | open?: true}

  defp on(state, {:turn_started, info}, _at) do
    {%{
       state
       | turn: Map.get(info, :turn, (state.turn || 0) + 1),
         open?: true,
         thought: nil,
         command: if(Map.get(info, :by) == :agent, do: nil, else: state.command),
         text?: false,
         n: state.n + 1,
         head?: false,
         head_at: nil,
         run: nil,
         runs: %{},
         calls: %{},
         requests: %{},
         last: nil,
         reply: nil,
         texts: [],
         images: %{},
         plan: []
     }, []}
  end

  defp on(
         %{thought: %{message_id: id, live?: true} = entry} = state,
         {:thinking, %{message_id: id, on: false}},
         _at
       ) do
    entry = %{entry | live?: false}
    {%{state | thought: entry}, [entry]}
  end

  # A delta costs the size of the delta: the message's fact refs come from
  # the new text alone, and once the message shows text it is never trimmed
  # again (ontic.web.threads.req.paced_page).
  defp on(state, {:text_delta, %{message_id: id, text: text}}, at) do
    key = id || "t#{state.turn}-#{state.n}"
    msg = Map.get(state.msgs, key, %{text: "", at: at, head?: nil, refs: [], scan: 0})
    msg = cite(%{msg | text: msg.text <> (text || "")})

    if msg.head? == nil and String.trim(msg.text) == "" do
      {%{state | msgs: Map.put(state.msgs, key, msg)}, []}
    else
      {msg, state} =
        case msg.head? do
          nil ->
            {head?, state} = take_live_head(state, msg.at)
            {%{msg | head?: head?}, state}

          _ ->
            {msg, state}
        end

      {%{state | msgs: Map.put(state.msgs, key, msg), text?: true, last: :text},
       [agent(key, msg, false)]}
    end
  end

  # The line shows at once, and what it holds once the message is done, so a
  # long made-up part does not go to the page again with each piece.
  defp on(state, {:made_up_delta, %{message_id: id, text: text}}, at) do
    case state.made_up do
      %{message_id: ^id} = open ->
        {%{state | made_up: %{open | text: open.text <> text}}, []}

      _none ->
        open = %{message_id: id, text: text, at: at}
        {%{state | made_up: open, last: :text}, [made_up(id, nil, at)]}
    end
  end

  defp on(%{made_up: %{message_id: id} = open} = state, {:message_done, %{message_id: id}}, at) do
    {state, changed} = on(%{state | made_up: nil}, {:message_done, %{message_id: id}}, at)
    {state, changed ++ [made_up(id, open.text, open.at)]}
  end

  defp on(state, {:message_done, %{message_id: id}}, _at) do
    key = id || "t#{state.turn}-#{state.n}"

    case Map.pop(state.msgs, key) do
      {%{head?: head?} = msg, msgs} when head? != nil ->
        entry = agent(key, msg, true)

        {%{
           state
           | msgs: msgs,
             n: state.n + 1,
             reply: entry,
             texts: state.texts ++ [msg.text]
         }, [entry]}

      {_none, msgs} ->
        {%{state | msgs: msgs, n: state.n + 1}, []}
    end
  end

  # The next try takes the place of a reply the harness stopped, its name and mark too.
  defp on(state, {:message_dropped, %{message_id: id}}, _at) do
    {msg, msgs} = Map.pop(state.msgs, id)
    state = %{state | msgs: msgs, made_up: nil}
    state = if msg && msg.head?, do: %{state | head?: false, head_at: nil}, else: state
    {state, []}
  end

  defp on(state, {:tool_started, %{call_id: id, name: name} = info}, at) do
    words = Map.get(info, :call) || Activity.call(name, Map.get(info, :input) || %{})

    call =
      Map.merge(words, %{
        call_id: id,
        name: name,
        status: :running,
        owner?: false,
        started_at: at,
        ended_at: nil
      })

    run =
      case open_run(state) do
        nil -> new_run(call, state.turn, at)
        run -> %{run | calls: run.calls ++ [call]}
      end

    {%{
       state
       | run: run.id,
         runs: Map.put(state.runs, run.id, run),
         calls: Map.put(state.calls, id, run.id),
         n: state.n + 1,
         last: {:call, id},
         plan: call[:plan_steps] || state.plan
     }, []}
  end

  # One that comes after its turn ended has no bar to change.
  defp on(%{open?: true} = state, {:plan, %{steps: steps}}, _at),
    do: {%{state | plan: steps}, []}

  defp on(state, {:tool_updated, %{call_id: id} = info}, at) do
    before = find_call(state, id)
    {state, []} = updated(state, info, at)
    call = find_call(state, id)

    if shown_kind(call) && !shown_kind(before) do
      {entry, upgrades, images} = once(state.images, shown_entry(call, false, at, nil))

      case entry do
        nil ->
          {%{state | images: images}, upgrades}

        entry ->
          {head?, state} = take_live_head(state, at)
          entry = %{entry | head?: head?}
          {%{state | images: remember(images, entry)}, upgrades ++ [entry]}
      end
    else
      {state, []}
    end
  end

  defp on(state, {:approval_requested, %{call_id: id} = info}, _at) do
    state = %{state | requests: Map.put(state.requests, info[:request_id], id)}
    update_call(state, id, &%{&1 | status: :waiting, owner?: true})
  end

  defp on(state, {:approval_resolved, %{request_id: request} = info}, at) do
    id =
      Map.get(state.requests, request) ||
        Enum.find_value(state.runs, fn {_rid, run} ->
          Enum.find_value(run.calls, &(&1.status == :waiting && &1.call_id))
        end)

    if info[:decision] == :deny,
      do: update_call(state, id, &%{&1 | status: :denied, ended_at: at}),
      else: update_call(state, id, &%{&1 | status: :running})
  end

  defp on(state, {:notice, %{text: text, failed: turn}}, at),
    do: {state, [%{id: failed_id(turn), type: :system, text: text, at: at}]}

  defp on(state, {:notice, %{text: text}}, at),
    do: {state, [%{id: "sys-n#{state.seq}", type: :system, text: text, at: at}]}

  # The turn ended: its open messages finish, and its run comes out under
  # the last of them, with calls still running stopped.
  defp on(state, {kind, _info}, at) when kind in [:turn_done, :turn_failed] do
    open =
      for {key, %{head?: head?} = msg} <- Enum.sort_by(state.msgs, &elem(&1, 1).at, DateTime),
          head? != nil,
          do: {key, msg}

    thoughts =
      if state.thought && state.thought.live?, do: [%{state.thought | live?: false}], else: []

    made_up =
      for %{message_id: id, text: text, at: at} <- List.wrap(state.made_up),
          do: made_up(id, text, at)

    completed = Enum.map(open, fn {key, msg} -> agent(key, msg, true) end)
    reply = List.last(completed) || state.reply
    completed = if completed == [] and reply, do: [reply], else: completed

    turn = %{
      run: open_run(state),
      reply: reply,
      texts: state.texts ++ Enum.map(open, &elem(&1, 1).text),
      head?: state.head?,
      head_at: state.head_at,
      last: state.last,
      turn: state.turn,
      command: state.command,
      subagents: Enum.filter(state.turn_work, &agents?/1),
      jobs: Enum.reject(state.turn_work, &agents?/1),
      plan: state.plan
    }

    run = ended(turn, at, [:running, :waiting])
    state = left_running(state, run)

    {%{
       state
       | msgs: %{},
         thought: nil,
         made_up: nil,
         runs: %{},
         calls: %{},
         requests: %{},
         run: nil,
         text?: false,
         n: state.n + 1,
         head?: false,
         head_at: nil,
         last: nil,
         reply: nil,
         texts: [],
         command: nil,
         images: %{},
         plan: []
     }, thoughts ++ put_reply_actions(completed, run) ++ made_up ++ List.wrap(run)}
  end

  defp on(state, {:compacted, %{message_id: id} = info}, at),
    do: {state, [compact_entry(Map.merge(%{at: at}, %{info | message_id: id}))]}

  defp on(state, {:work_started, %{kind: :helper}}, _at), do: {state, []}

  defp on(state, {:job_started, %{job_id: id} = info}, at),
    do: on(state, {:work_started, Map.put(info, :work_id, id)}, at)

  defp on(state, {:job_updated, %{job_id: id} = info}, at),
    do: on(state, {:work_updated, Map.put(info, :work_id, id)}, at)

  defp on(state, {:job_done, %{job_id: id} = info}, at),
    do: on(state, {:work_done, Map.put(info, :work_id, id)}, at)

  # A subagent shows in Lineage, never in the entries, while it runs. The
  # program's other work shows in its turn's Activity alone.
  defp on(state, {:work_started, %{work_id: id} = info}, at) do
    item = work_item(Map.put_new(info, :started_at, at), :running)
    order = if Map.has_key?(state.work, id), do: state.work_order, else: state.work_order ++ [id]
    state = %{state | work: Map.put(state.work, id, item), work_order: order}

    state =
      cond do
        state.open? ->
          %{state | turn_work: put_work(state.turn_work, item)}

        state.last_run_id ->
          %{state | work_runs: Map.put(state.work_runs, id, state.last_run_id)}

        true ->
          state
      end

    {state, []}
  end

  defp on(state, {:work_updated, %{work_id: id} = info}, _at) do
    case state.work do
      %{^id => item} ->
        update = Map.take(info, @updates)
        workflow = Workflow.merge(item.workflow, info[:workflow])
        item = item |> Map.merge(present(update)) |> Map.put(:workflow, workflow)
        # A loop between two rounds may not know its next one.
        item = if Map.has_key?(info, :next_at), do: %{item | next_at: info.next_at}, else: item

        turn_work =
          if Enum.any?(state.turn_work, &(&1.work_id == id)),
            do: put_work(state.turn_work, item),
            else: state.turn_work

        {%{state | work: Map.put(state.work, id, item), turn_work: turn_work}, []}

      _ ->
        {state, []}
    end
  end

  # A subagent that finishes is live no more and settles in its turn's
  # run: the open turn's, or, after that turn ended, the queued settle.
  defp on(state, {:work_done, %{work_id: id} = info}, at) do
    case Map.pop(state.work, id) do
      {nil, _work} ->
        {state, []}

      {item, work} ->
        done =
          info |> Map.take([:status, :summary, :tokens, :tool_uses, :duration_ms]) |> present()

        duration =
          info[:duration_ms] ||
            (item.started_at && DateTime.diff(at, item.started_at, :millisecond))

        workflow =
          item.workflow |> Workflow.merge(info[:workflow]) |> Workflow.close(info[:status])

        item =
          item
          |> Map.merge(done)
          |> Map.merge(%{ended_at: at, duration_ms: duration, workflow: workflow, next_at: nil})

        {run_id, runs} = Map.pop(state.work_runs, id)

        state = %{
          state
          | work: work,
            work_order: List.delete(state.work_order, id),
            work_runs: runs
        }

        cond do
          Enum.any?(state.turn_work, &(&1.work_id == id)) ->
            {%{state | turn_work: put_work(state.turn_work, item)}, []}

          run_id || state.last_run_id ->
            {%{state | settled: [{run_id || state.last_run_id, item} | state.settled]}, []}

          true ->
            {state, []}
        end
    end
  end

  defp on(state, _event, _at), do: {state, []}

  defp put_work(list, %{work_id: id} = item) do
    if Enum.any?(list, &(&1.work_id == id)),
      do: Enum.map(list, &if(&1.work_id == id, do: item, else: &1)),
      else: list ++ [item]
  end

  # The turn ended: its subagents still running settle in its run later.
  defp left_running(state, nil), do: %{state | turn_work: [], open?: false}

  defp left_running(state, run) do
    runs =
      for %{status: :running, work_id: id} <- state.turn_work,
          into: state.work_runs,
          do: {id, run.id}

    %{state | turn_work: [], open?: false, work_runs: runs, last_run_id: run.id}
  end

  defp updated(state, %{call_id: id, status: status} = info, at) do
    update_call(state, id, fn call ->
      result =
        Map.get(info, :result) ||
          Activity.result(call, %{}, Map.get(info, :output) || Map.get(info, :summary), status)

      done? = result.status in [:completed, :failed, :denied]

      result =
        if call.status == :denied and result.status == :failed,
          do: %{result | status: :denied},
          else: result

      call
      |> Map.merge(result)
      |> then(&if(info[:images] in [nil, []], do: &1, else: Map.put(&1, :images, info.images)))
      |> Map.put(:status, if(call.status == :denied, do: :denied, else: result.status))
      |> Map.put(:owner?, call.owner? or Map.has_key?(result, :hold_ref))
      |> Map.put(:ended_at, if(done?, do: at, else: call.ended_at))
      |> sent_message_id(info[:sent_message_id])
      |> written()
    end)
  end

  defp sent_message_id(call, nil), do: call
  defp sent_message_id(call, id), do: Map.put(call, :sent_message_id, id)

  defp stopped(m) do
    %{
      id: "sys-stopped-" <> m.message_id,
      type: :system,
      icon: "hero-stop-circle-micro",
      text: "This reply was stopped halfway.",
      at: at(m)
    }
  end

  defp made_up(id, text, at), do: %{id: "made-up-" <> id, type: :made_up, text: text, at: at}

  defp agent(key, msg, done),
    do: %{
      id: "msg-" <> key,
      type: :agent,
      text: msg.text,
      at: msg.at,
      done: done,
      head?: msg.head? == true,
      refs: msg.refs
    }

  # The refs a growing message cites, read from `scan` on: the end of the
  # text the last delta left, or the start of a marker it left unfinished,
  # so a marker split across deltas counts once, whole. `refs` reads the
  # same as `refs/1` over the whole text.
  defp cite(%{text: text, scan: from} = msg) do
    new = binary_part(text, from, byte_size(text) - from)

    scan =
      case Regex.run(@open_marker, new, return: :index) do
        [{at, _len}] -> from + at
        nil -> byte_size(text)
      end

    %{msg | refs: Enum.uniq(msg.refs ++ refs(new)), scan: scan}
  end

  defp find_call(state, id) do
    with rid when is_binary(rid) <- state.calls[id],
         %{} = run <- state.runs[rid] do
      Enum.find(run.calls, &(&1.call_id == id))
    else
      _ -> nil
    end
  end

  # A finished thread.show_file call that showed a file or could not.
  defp shown_kind(%{tool: "thread.show_file", status: :completed} = call) do
    if Map.get(call, :shown, []) != [] or Map.get(call, :missed, []) != [], do: :files
  end

  defp shown_kind(%{status: :completed, opened: %{}}), do: :terminal
  defp shown_kind(%{status: :completed, part_ref: %{}}), do: :part

  defp shown_kind(%{status: :completed, images: [_ | _]} = call),
    do: if(Attachments.inline_images?(call[:tool]), do: :images)

  defp shown_kind(_call), do: nil

  defp shown_entry(%{opened: terminal} = call, head?, at, _input),
    do: %{
      id: "terminal-" <> call.call_id,
      type: :terminal,
      terminal: terminal,
      head?: head?,
      at: at
    }

  defp shown_entry(%{part_ref: %{} = ref} = call, head?, at, input) do
    %{
      id: "part-" <> call.call_id,
      type: :part,
      call_id: call.call_id,
      ref: ref,
      input: input,
      mode: "chart",
      head?: head?,
      at: at
    }
  end

  defp shown_entry(%{images: [_ | _] = images} = call, head?, at, _input) do
    %{
      id: "images-" <> call.call_id,
      type: :images,
      images: images,
      shown: if(Attachments.shows?(call[:tool]), do: Enum.map(images, &image_id/1), else: []),
      caption: call[:caption],
      head?: head?,
      at: at
    }
  end

  defp shown_entry(call, head?, at, _input),
    do: %{
      id: "files-" <> call.call_id,
      type: :files,
      call_id: call.call_id,
      files: Map.get(call, :shown, []),
      missed: Map.get(call, :missed, []),
      caption: call[:caption],
      head?: head?,
      at: at
    }

  @council_id ~r/"council_id"\s*:\s*"([0-9a-f]{8}-[0-9a-f-]{27})"/

  # A helpers.council call's result names its council.
  defp council_id(%{tool: "helpers.council"} = call, output) when is_binary(output) do
    case Regex.run(@council_id, output, capture: :all_but_first) do
      [id] -> Map.put(call, :council_id, id)
      nil -> call
    end
  end

  defp council_id(call, _output), do: call

  defp council_entry(%{status: :completed, council_id: id, call_id: call_id}, at),
    do: council(call_id, id, at)

  defp council_entry(_call, _at), do: nil

  @doc """
  The `:council` entry of helpers.council call `call_id`, from its raw
  output, or nil when the output names no council. A live event carries
  no raw output, so the page reads it from the session's call cache.
  """
  @spec council_entry(String.t(), String.t() | nil, DateTime.t() | nil) :: entry() | nil
  def council_entry(call_id, output, at) do
    case council_id(%{tool: "helpers.council"}, output) do
      %{council_id: id} -> council(call_id, id, at)
      _none -> nil
    end
  end

  @proposal_id ~r/"proposal_id"\s*:\s*"([0-9a-f]{8}-[0-9a-f-]{27})"/

  # A thread.propose_project call's result names its proposal.
  defp proposal_id(%{tool: "thread.propose_project"} = call, output) when is_binary(output) do
    case Regex.run(@proposal_id, output, capture: :all_but_first) do
      [id] -> Map.put(call, :proposal_id, id)
      nil -> call
    end
  end

  defp proposal_id(call, _output), do: call

  @doc """
  The `:proposal` entry of thread.propose_project call `call_id`, from its
  raw output, or nil when the output names no proposal: the Move into
  project card, `proposal-<item id>`, with `proposal_id` and `call_id`.
  The page adds the proposal's state as it draws it.
  """
  @spec proposal_entry(String.t(), String.t() | nil, DateTime.t() | nil) :: entry() | nil
  def proposal_entry(call_id, output, at) do
    case proposal_id(%{tool: "thread.propose_project"}, output) do
      %{proposal_id: id} -> proposal(call_id, id, at)
      _ -> nil
    end
  end

  defp proposal(call_id, id, at),
    do: %{id: "proposal-" <> id, type: :proposal, proposal_id: id, call_id: call_id, at: at}

  @swarm_id ~r/"swarm"\s*:\s*"([0-9a-f]{8}-[0-9a-f-]{27})"/

  # A swarm.start call's result names its swarm.
  defp swarm_id(%{tool: "swarm.start"} = call, output) when is_binary(output) do
    case Regex.run(@swarm_id, output, capture: :all_but_first) do
      [id] -> Map.put(call, :swarm_id, id)
      nil -> call
    end
  end

  defp swarm_id(call, _output), do: call

  @doc """
  The `:swarm` entry of swarm.start call `call_id`, from its raw output, or nil when the
  output names no swarm: its card, `swarm-<swarm id>`, with `swarm_id` and `call_id`.
  """
  @spec swarm_entry(String.t(), String.t() | nil, DateTime.t() | nil) :: entry() | nil
  def swarm_entry(call_id, output, at) do
    case swarm_id(%{tool: "swarm.start"}, output) do
      %{swarm_id: id} -> swarm(call_id, id, at)
      _none -> nil
    end
  end

  defp swarm(call_id, id, at),
    do: %{id: "swarm-" <> id, type: :swarm, swarm_id: id, call_id: call_id, at: at}

  @worker_ref ~r/"(?:ticket_ref|ticket)"\s*:\s*"([^"]+)"/

  defp worker_ref(%{tool: "workers.start"} = call, output) when is_binary(output) do
    case Regex.run(@worker_ref, output, capture: :all_but_first) do
      [ref] -> Map.put(call, :worker_ref, ref)
      nil -> call
    end
  end

  defp worker_ref(call, _output), do: call

  @doc """
  Extracts the watched PR watch UUID from a completed `pr.watch` tool output,
  or `nil` when absent. Strictly for human-facing inline receipts.
  """
  @spec pr_watch_id_from_output(String.t() | nil) :: String.t() | nil
  def pr_watch_id_from_output(output) when is_binary(output) do
    case Jason.decode(output) do
      {:ok, %{"watch" => %{"id" => id}}} when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  def pr_watch_id_from_output(_), do: nil

  defp pr_watch_id(%{tool: "pr.watch"} = call, output) when is_binary(output) do
    case pr_watch_id_from_output(output) do
      id when is_binary(id) -> Map.put(call, :pr_watch_id, id)
      nil -> call
    end
  end

  defp pr_watch_id(call, _output), do: call

  @doc """
  The `:worker_start` entry of a `workers.start` call, from its raw output,
  or nil when the output names no ticket/adhoc ref.
  """
  @spec worker_start_entry(String.t(), String.t() | nil, DateTime.t() | nil) :: entry() | nil
  def worker_start_entry(call_id, output, at) do
    case worker_ref(%{tool: "workers.start"}, output) do
      %{worker_ref: ref} -> worker_start(call_id, ref, at)
      _ -> nil
    end
  end

  defp worker_start(call_id, ref, at),
    do: %{
      id: "worker-start-" <> call_id,
      type: :worker_start,
      ticket_ref: ref,
      call_id: call_id,
      at: at
    }

  defp council(call_id, id, at),
    do: %{id: "council-" <> id, type: :council, council_id: id, call_id: call_id, at: at}

  defp update_call(state, nil, _fun), do: {state, []}

  defp update_call(state, id, fun) do
    with rid when is_binary(rid) <- state.calls[id],
         %{} = run <- state.runs[rid] do
      calls = Enum.map(run.calls, &if(&1.call_id == id, do: fun.(&1), else: &1))
      {%{state | runs: Map.put(state.runs, rid, %{run | calls: calls})}, []}
    else
      _ -> {state, []}
    end
  end

  # A write that created a file reads "Created".
  defp written(%{created?: true, verb: "Wrote"} = call),
    do: %{call | verb: "Created", clause: "created #{call[:file]}"}

  defp written(call), do: call

  defp take_live_head(%{head?: true} = state, _at), do: {false, state}
  defp take_live_head(state, at), do: {true, %{state | head?: true, head_at: at}}

  @doc """
  A run with the holds its calls own (an ask or draft by the call id it
  stores, a draft by the hold ref its result names) as `holds`, call id
  => the hold's entry (`hold_entry/1`). A call a hold owns is an owner
  line: waiting while its ask is pending, held while another hold is,
  denied once denied, and once settled what the call did, stopped for an
  ask withdrawn before the owner answered.
  """
  @spec attach_holds(map(), map() | [map()]) :: map()
  def attach_holds(run, holds) when is_list(holds), do: attach_holds(run, index(holds))

  def attach_holds(run, holds) do
    run = run |> Map.put(:questions, open_questions(run, holds)) |> attach(holds)
    Map.update!(run, :holds, &Map.new(&1, fn {id, hold} -> {id, hold_entry(hold)} end))
  end

  # How many questions the run's calls asked that still wait on the owner.
  defp open_questions(run, holds) do
    for(
      call <- run.calls,
      hold = holds[{:call, call.call_id}] || holds[{:ref, call[:asked_ref]}],
      Ontic.Holds.Hold.asking?(hold) and hold.kind in [:question, :decision_ask],
      uniq: true,
      do: hold.id
    )
    |> length()
  end

  @doc "A hold as the entry the page shows: an ask or a hold object."
  @spec hold_entry(Ontic.Holds.Hold.t()) :: map()
  def hold_entry(%{kind: :ask} = hold),
    do: %{id: "ask-" <> hold.ref, type: :ask, hold: hold, at: hold.inserted_at}

  def hold_entry(%{kind: :question} = hold),
    do: %{id: "question-" <> hold.ref, type: :question, hold: hold, at: hold.inserted_at}

  def hold_entry(hold),
    do: %{id: "hold-" <> hold.ref, type: :hold, hold: hold, at: hold.inserted_at}

  @doc "Whether `hold` belongs to one of `calls`, by the call id it keeps or the ref the call answered."
  @spec owned?(Ontic.Holds.Hold.t(), [map()]) :: boolean()
  def owned?(hold, calls) do
    id = hold.payload && hold.payload["tool_use_id"]

    Enum.any?(calls, fn call ->
      (is_binary(id) and call.call_id == id) or hold.ref in [call[:hold_ref], call[:asked_ref]]
    end)
  end

  defp attach(run, holds) do
    found =
      for call <- run.calls,
          hold = holds[{:call, call.call_id}] || holds[{:ref, call[:hold_ref]}],
          into: %{},
          do: {call.call_id, hold}

    calls =
      Enum.map(run.calls, fn call ->
        case found[call.call_id] do
          nil ->
            call

          hold ->
            owned(call, hold)
        end
      end)

    # A decision's call goes on by itself, so it only says what became of the decision.
    asked =
      for %{asked_ref: "" <> _ = ref} = call <- run.calls,
          hold = holds[{:ref, ref}],
          into: %{},
          do: {call.call_id, hold}

    run |> Map.put(:calls, calls) |> Map.put(:holds, Map.merge(asked, found))
  end

  # An owner line reads its hold's state, worked out from what the call
  # itself did (`own`, kept on the call the first time a hold attaches), so
  # it reads the same live and stored however often its hold changes. An
  # ask waits while pending, any other hold holds, and a denial denies. An
  # ask or a tool hold stands in front of its call: allowed, the ask reads
  # what the call did (still running until it reports, stopped with no
  # result) and a tool hold's blocked call reads done, since it runs again
  # on the owner's word; withdrawn, nothing ran. A draft's call ran and made
  # the hold, so once settled it reads what it did.
  defp owned(call, hold) do
    own = Map.get(call, :own, call.status)

    Map.merge(call, %{
      own: own,
      status: hold_status(own, hold),
      owner?: true,
      hold_ref: hold.ref,
      made?: made?(own, hold),
      called_off?: called_off?(hold)
    })
  end

  # An ask or a tool hold stands in front of its call, so taken back it never ran.
  defp called_off?(%{kind: kind, status: status}),
    do: status == :withdrawn and kind in [:ask, :tool]

  # The call itself ran and made what the owner decides on.
  defp made?(_own, %{kind: :question}), do: true

  defp made?(own, %{kind: kind}),
    do: own == :completed and kind in [:draft, :decision_ask, :routine_proposal]

  defp hold_status(_own, %{kind: kind, status: :pending}) when kind in [:ask, :question],
    do: :waiting

  defp hold_status(_own, %{status: :pending}), do: :held
  defp hold_status(_own, %{status: :denied}), do: :denied

  defp hold_status(_own, %{kind: kind, status: :withdrawn}) when kind in [:ask, :question, :tool],
    do: :stopped

  defp hold_status(_own, %{kind: :tool}), do: :completed
  defp hold_status(:none, %{kind: kind}) when kind in [:ask, :question], do: :stopped

  defp hold_status(own, %{kind: kind})
       when kind in [:ask, :question] and own in [:waiting, :held],
       do: :running

  defp hold_status(own, _hold) when own in [:none, :waiting, :held], do: :completed
  defp hold_status(own, _hold), do: own

  @doc "The fact refs an agent message cites."
  @spec refs(String.t()) :: [String.t()]
  def refs(text),
    do: @marker |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.uniq()

  @doc "A raw call can only show when all its facts are visible together."
  def hidden_write?(%{focus: focus}, %{detail_incomplete?: true}) when focus != :all, do: true

  def hidden_write?(%{visible: visible}, %{detail_refs: refs}),
    do: not Enum.all?(refs, &(&1 in visible))

  def hidden_write?(_, _), do: false

  @doc "The written refs the row and drawer may show in the current focus."
  @spec run_refs(map()) :: [String.t()]
  def run_refs(%{write_scope: %{visible: visible}} = run),
    do: Enum.filter(written_refs(run), &(&1 in visible))

  def run_refs(run), do: written_refs(run)

  @doc "Original call refs, so a focus switch can restore writes without replaying the turn."
  def written_refs(%{calls: calls}),
    do: calls |> Enum.flat_map(&Map.get(&1, :refs, [])) |> Enum.uniq()
end
