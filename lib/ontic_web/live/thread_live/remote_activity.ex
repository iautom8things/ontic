defmodule OnticWeb.ThreadLive.RemoteActivity do
  @moduledoc """
  Activity of a thread on another of the owner's machines
  (ontic.web.threads.req.remote_activity), both ends of it.

  The machine that runs the thread answers one turn at a time (`turn/2`): the
  words of its calls as `Ontic.Activity` wrote them, what its program runs by
  itself and its sources, never a call's input or output. A call's own record
  comes when the owner opens it (`call/2`), and so does an agent's transcript
  or what a background command printed (`work/3`). The machine the owner looks from turns both back
  into what `OnticWeb.ThreadComponents.evidence_drawer/1` draws for a thread of
  its own.
  """

  alias Ontic.{Activity, Family, Helpers, Runtime}
  alias Ontic.Ops.Disk
  alias Ontic.Runtime.Session, as: Live
  alias Ontic.Sessions.Session
  alias Ontic.Turns.Evidence
  alias OnticWeb.Peer.Scope
  alias OnticWeb.{EvidenceSource, ThreadGuard, WorkerCards}
  alias OnticWeb.ThreadLive.{Entries, Remote, RemoteHolds, RemoteNames, Thread}

  # How many pages of a thread's history one read looks for a turn in, and how many reads in a
  # row look for it.
  @windows 60
  @reads 40
  @output_max 256 * 1024
  # How much more of a long output one tap reads.
  @read_on_max 2 * 1024 * 1024

  @harnesses ~w(claude codex antigravity grok)a

  @texts ~w(call_id name tool verb running clause many icon target prep said head hint error
            script_id service file)a
  @numbers ~w(files adds dels)a
  @flags ~w(shell? script? write? mono? created? plumbing? made? called_off?)a
  @statuses ~w(queued running completed failed denied stopped waiting held)a

  # What `Ontic.Activity.words/1` reads.
  @step ~w(verb running target prep called_off? made? status)a
  @receipt_numbers ~w(retained brief read cited decisions changed)a
  @receipt_refs ~w(cited_refs context_refs changed_cited_refs changed_context_refs)a

  @work_texts ~w(work_id name agent_type call_id summary command every last_action model effort)a
  @work_numbers ~w(tool_uses tokens duration_ms rounds)a
  @work_times ~w(started_at ended_at next_at last_at)a
  @kinds ~w(subagent workflow command monitor timer loop)a
  @agent_texts ~w(id name phase model last_action prompt answer)a
  @agent_numbers ~w(index tokens tool_uses duration_ms)a

  ## The machine that runs the thread

  @doc """
  The turn `run_id` of `thread`, or the running or newest one of its conversation for nil, as
  JSON. A link finds none in what `Remote.page/2` keeps from it, by its `reach` (`Scope.reach/1`).
  The facts the turn wrote and cited go along as far as `focus` reaches, what the asking key
  serves, and a call that wrote one outside it stays here.
  """
  @spec turn(
          Thread.t(),
          String.t() | nil,
          Scope.reach(),
          OnticWeb.DomainFocus.focus() | :none
        ) :: map() | nil
  def turn(%Thread{} = thread, run_id, reach, focus \\ :none),
    do: thread |> look(run_id, nil, reach, focus) |> elem(0)

  @doc """
  `turn/4` from the page before `cursor` on, or from the newest. One read looks through
  #{@windows} pages at most. With more of them it answers no turn and the cursor to look on from.
  """
  @spec look(Thread.t(), String.t() | nil, String.t() | nil, Scope.reach(), term()) ::
          {map() | nil, String.t() | nil}
  def look(%Thread{} = thread, run_id, cursor, reach, focus) do
    id = Runtime.lookup(thread.key)

    case find(thread, id, run_id, Remote.window(cursor), {reach, focus}, windows()) do
      %{} = run ->
        session = Remote.session(thread, id)
        run = Entries.attach_holds(run, Thread.call_holds(thread, run.calls))
        [run] = scoped([run], id || (session && session.id), focus)
        run = run |> cited(thread.project, focus) |> put_helpers(thread, reach)

        json =
          run
          |> run_json()
          |> Map.put("reader", reader(run, id, reach))
          |> Map.put("holds", RemoteHolds.of_calls(run, thread, focus, reach))

        {json, nil}

      {:further, window} ->
        {nil, Remote.cursor(window)}

      nil ->
        {nil, nil}
    end
  end

  defp windows, do: Ontic.Env.get(:activity_windows, @windows)

  # A source with the number the drawer names it by, and the name of its file where one opens.
  defp shown(item, i, project, focus) do
    item = Map.put(item, :source_index, i)
    if file = file(item, project, focus), do: Map.put(item, :file, file.name), else: item
  end

  defp file(_item, _project, :none), do: nil

  defp file(item, project, focus),
    do:
      EvidenceSource.preview(
        %{remote: nil, thread: %{project: project}, domain_focus: focus},
        item
      )

  @doc """
  The lines of the file that the source `index` of the turn `run_id` cites, as JSON, under the
  checks a thread's own Activity makes. The turn is looked for from the page before `cursor` on.
  Nil for a source that shows no file, so no other file of the project can be asked for.
  """
  @spec source(Thread.t(), String.t(), String.t(), String.t() | nil, atom(), term()) ::
          map() | nil
  def source(%Thread{project: project} = thread, run_id, index, cursor, only, focus) do
    id = Runtime.lookup(thread.key)

    with %{evidence: items} <-
           find(thread, id, run_id, Remote.window(cursor), {only, focus}, windows()),
         %{} = item <- EvidenceSource.at(items, index),
         %{} = file <- file(item, project, focus) do
      case EvidenceSource.excerpt(file, project) do
        {:ok, excerpt} -> Map.put(excerpt, :name, file.name)
        {:error, why} -> %{name: file.name, error: why}
      end
    else
      _none -> nil
    end
  end

  # Where the session reader has the turn: its session and its number there. The reader opens no
  # session of an opened project.
  defp reader(_run, _id, {:opened, _only}), do: nil

  defp reader(run, id, only) do
    place =
      case run do
        %{turn_key: {_session, _seq} = key} -> key
        %{done?: false, turn: turn} when is_integer(turn) and is_binary(id) -> {id, turn}
        _unknown -> nil
      end

    with {session, turn} <- place,
         true <- Scope.session?(only, session),
         do: %{"session" => session, "turn" => turn},
         else: (_none -> nil)
  end

  defp find(_thread, _id, nil, {:session, _before, _cursor}, _served, _left), do: nil
  defp find(_thread, _id, nil, _window, _served, 0), do: nil
  defp find(_thread, _id, _run_id, window, _served, 0), do: {:further, window}

  defp find(thread, id, run_id, window, {reach, focus} = served, left) do
    {runs, cursor, state} = Remote.runs(thread, id, window, reach)
    newest = window == nil && List.last(runs)

    run =
      if run_id,
        do: Enum.find(runs, &(&1.id == run_id)),
        else: runs |> Enum.reverse() |> Enum.find(&(Entries.tally(&1) || cites?(&1, focus)))

    cond do
      run -> Entries.with_live(run, state, run == newest)
      cursor -> find(thread, id, run_id, cursor, served, left - 1)
      true -> nil
    end
  end

  # A turn that only cited facts has its evidence too.
  defp cites?(%{turn_key: key}, focus) when focus != :none,
    do: match?(%{cited: n} when n > 0, Evidence.receipts([key], focus)[key])

  defp cites?(_run, _focus), do: false

  @doc """
  The turns among `entries` with the facts their calls wrote that `focus` may read, as a thread's
  own page scopes them, so its evidence line counts what its Activity lists. `session` wrote those
  that name no session.
  """
  @spec scoped([map()], String.t() | nil, OnticWeb.DomainFocus.focus() | :none) :: [map()]
  def scoped(entries, session, focus) do
    writes =
      for %{type: :run, calls: calls} = run <- entries,
          refs = for(%{detail_refs: refs} <- calls, do: refs),
          refs != [],
          into: %{},
          do: {run.id, {writer(run) || session, refs |> List.flatten() |> Enum.uniq()}}

    pairs =
      for {_run, {id, refs}} <- writes, id != nil, focus != :none, ref <- refs, do: {id, ref}

    visible = Evidence.visible_writes(pairs, focus)

    for entry <- entries do
      case writes[entry.id] do
        {id, refs} ->
          allowed = Enum.filter(refs, &MapSet.member?(visible, {id, &1}))
          Map.put(entry, :write_scope, %{visible: allowed, focus: focus, refs: refs})

        nil ->
          entry
      end
    end
  end

  defp writer(%{turn_key: {session, _seq}}), do: session
  defp writer(_run), do: nil

  # What it cited and had in its context, with the words of each fact.
  defp cited(run, project, focus) do
    key = run[:turn_key]
    receipt = if key && focus != :none, do: Evidence.receipts([key], focus)[key]
    read = if receipt, do: receipt.cited_refs ++ receipt.context_refs, else: []
    refs = Enum.uniq(Entries.run_refs(run) ++ read)
    facts = if focus == :none, do: %{}, else: Thread.facts(refs, nil, focus)
    facts = Map.new(facts, fn {ref, fact} -> {ref, Remote.fact_json(fact)} end)
    sources = run[:evidence] || []

    Map.merge(run, %{
      evidence:
        for({item, i} <- EvidenceSource.counted(sources), do: shown(item, i, project, focus)),
      receipt: receipt,
      facts: facts,
      names: sources |> EvidenceSource.names() |> RemoteNames.of(focus),
      tickets: sources |> EvidenceSource.tickets() |> Remote.tickets_json(focus)
    })
  end

  # The helper each call of the turn asked, by the call, as far as the link may know of it. The
  # page of a helper opens over no link of an opened project.
  defp put_helpers(run, _thread, {:opened, _only}), do: Map.put(run, :helpers, %{})

  defp put_helpers(run, thread, only) do
    helpers =
      for %{tool: "helpers.ask", call_id: id} <- run[:calls] || [],
          %{"output" => output} <- [call(thread, id, only)],
          %{kind: :helper} = helper <- [output |> Helpers.id_in() |> Thread.session()],
          Scope.member?(only, helper),
          into: %{},
          do: {id, helper.id}

    Map.put(run, :helpers, helpers)
  end

  @doc """
  The helpers and council members that the sessions of `thread` asked and that still owe their
  answer, as JSON, newest first, as the thread's own Activity lists them. Only those `seen` keeps cross the link, by what they run and their
  title, never their brief, answer or login. A link that serves `only` one domain hears of
  none that a session asked whose conversation stays here.
  """
  @spec helpers(Thread.t(), ([Session.t()] -> [Session.t()]), atom()) :: [map()]
  def helpers(%Thread{} = thread, seen, only) do
    session = Remote.session(thread, Runtime.lookup(thread.key))

    session
    |> Thread.helpers(Remote.reached(thread, session, only))
    |> Enum.filter(&Helpers.answering?(&1.id))
    |> seen.()
    |> Enum.map(&helper_json/1)
    |> Enum.reverse()
  end

  @doc """
  The workers and running flows that `thread` started, as its own Activity picks them, by ref
  and id. The rest of each is in this machine's snapshot. A link that serves `only` one domain
  hears of no other.
  """
  @spec started(Thread.t(), atom()) :: map()
  def started(%Thread{} = thread, only) do
    active = Ontic.Flows.Run.active_statuses()

    %{
      "workers" =>
        for(
          view <- ThreadGuard.delegated_workers(thread),
          only == nil or WorkerCards.worker_domain(view) == only,
          do: view.worker.ticket_ref
        ),
      "flows" =>
        for(
          run <- ThreadGuard.thread_flows(thread, session_id: Runtime.lookup(thread.key)),
          run.status in active and Scope.flow?(only, run),
          do: run.id
        )
    }
  end

  @doc """
  What the thread of session `id` started and still runs, by name, for the offer after Stop
  (ontic.web.threads.req.stop_what_it_started). A link that serves `only` one domain hears of
  no other.
  """
  @spec running(String.t() | nil, atom()) :: [String.t()]
  def running(nil, _only), do: []

  def running(id, only),
    do: id |> Family.below(see: &Scope.member?(only, &1)) |> Enum.map(&member_name(&1, only))

  # A link for one domain hears of no third machine.
  defp member_name(%{label: label}, only) when only != nil, do: label
  defp member_name(member, _only), do: member.name

  @doc """
  Stops what `running/2` names, or with `kind` "helper" its helpers and what those started, and
  nothing that the link may not know of. Answers how many stopped and what still runs.
  """
  @spec stop_started(String.t() | nil, term(), atom()) :: map()
  def stop_started(nil, _kind, _only), do: %{"stopped" => 0, "started" => []}

  def stop_started(id, kind, only) do
    helpers = if kind == "helper", do: [only: :helper], else: []
    {count, left} = Family.stop(id, [see: &Scope.member?(only, &1)] ++ helpers)
    %{"stopped" => count, "started" => Enum.map(left, &member_name(&1, only))}
  end

  @doc """
  The helpers and council seats that session `id` waits on, as JSON. `ended` just answered, and
  its watcher can be there for a moment yet. A link that serves `only` one domain hears of no
  other.
  """
  @spec waits(String.t() | nil, atom(), String.t() | nil) :: [map()]
  def waits(id, only, ended \\ nil)
  def waits(nil, _only, _ended), do: []

  def waits(id, only, ended) do
    for helper <- Helpers.answering(id),
        helper.id != ended,
        Scope.session?(only, helper.id) do
      %{
        "id" => helper.id,
        "label" => Helpers.label(helper),
        "harness" => helper.harness,
        "since" => helper.started_at || helper.inserted_at
      }
    end
  end

  defp helper_json(%Session{} = helper) do
    %{
      "id" => helper.id,
      "title" => helper.title,
      "label" => Helpers.label(helper),
      "harness" => helper.harness,
      "council" => helper.council_topic,
      "council_id" => helper.council_id,
      # An older Ontic lists the others too, and reads it.
      "state" => "running",
      "since" => helper.started_at || helper.inserted_at
    }
  end

  @doc """
  What `id`, a piece of the program's own work in `thread`, holds, as JSON:
  the end of what a `"job"` printed, or an agent's transcript. A `"thought"` is all the running
  turn has thought so far.
  """
  @spec work(Thread.t(), String.t(), String.t() | nil) :: map()
  def work(%Thread{} = thread, _id, "thought") do
    live = Runtime.lookup(thread.key)

    case live && Remote.join(live) do
      {%{thought: %{text: text}}, _entries, _status, _late?} ->
        size = byte_size(text)
        output = String.byte_slice(text, max(size - @output_max, 0), @output_max)
        %{"state" => "ok", "output" => output, "truncated" => size > @output_max}

      _over ->
        %{"state" => "gone"}
    end
  end

  def work(%Thread{} = thread, id, kind) do
    session = Remote.session(thread, Runtime.lookup(thread.key))

    read =
      if kind == "job",
        do: Thread.job_output(session, id),
        else: Thread.subagent_transcript(session, id)

    case read do
      {:ok, {output, cut?}} ->
        %{"state" => "ok", "output" => output, "truncated" => cut?}

      {:ok, %{workflow: %{} = workflow}} ->
        %{"state" => "ok", "workflow" => workflow_json(workflow)}

      {:ok, %{messages: messages} = transcript} ->
        %{
          "state" => "ok",
          "messages" => Enum.map(messages, &message_json/1),
          "truncated" => transcript[:truncated?] == true
        }

      {:error, reason} when reason in [:gone, :unsupported] ->
        %{"state" => "gone"}

      {:error, reason} ->
        Map.merge(%{"state" => "error"}, why(reason))
    end
  end

  # Why a read failed, for the words of the other machine. Any other reason can name a path.
  defp why({:stalled, ms}) when is_integer(ms), do: %{"reason" => "stalled", "ms" => ms}
  defp why(reason) when reason in [:eacces, :eperm], do: %{"reason" => "denied"}
  defp why(_reason), do: %{}

  defp message_json(message) do
    tools = for tool <- message.tools, do: Map.take(tool, [:name, :input, :output, :error])
    %{"role" => message.role, "text" => message.text, "tools" => tools}
  end

  @doc "What goes on beside the turn, as JSON: the rows of the strip, and whether anything works."
  @spec beside(Entries.t()) :: map()
  def beside(state) do
    rows = for item <- Entries.live_work(state), do: item |> Map.delete(:workflow) |> work_json()
    %{"work" => rows, "works" => Entries.works?(state)}
  end

  @doc """
  The call `call_id` of `thread` with what it was asked and what came back, as JSON. The output
  comes in pieces of 256 KB, this one `from` a byte on, and `next` says where the one after it
  begins. A live session keeps only the start of a long output, so that comes from the record.
  """
  @spec call(Thread.t(), String.t(), Scope.reach(), non_neg_integer()) :: map() | nil
  def call(%Thread{} = thread, call_id, reach, from \\ 0) do
    id = Runtime.lookup(thread.key)

    stored = fn ->
      thread
      |> Remote.conversations(id, reach)
      |> Enum.find_value(&Thread.stored_call(&1, call_id))
    end

    live = id && Live.call_detail(id, call_id)
    cut? = live != nil and (live[:truncated?] == true or live[:input_truncated?] == true)
    whole? = live != nil and (!cut? or live.status in [:running, :waiting])

    case if(whole?, do: nil, else: stored.()) do
      %{} = tool -> tool |> Entries.stored_raw() |> raw_json(from)
      nil -> live && raw_json(live, from)
    end
  end

  defp raw_json(raw, from) do
    output = if is_binary(raw[:output]), do: raw.output, else: ""
    size = byte_size(output)
    piece = String.byte_slice(output, min(from, size), @output_max)
    till = from + byte_size(piece)
    next = if piece != "" and till < size, do: till

    %{
      "name" => raw.name,
      "input" => raw[:input],
      "input_truncated" => raw[:input_truncated?] == true,
      "output" => piece,
      "truncated" => raw[:truncated?] == true or next != nil,
      "size" => size,
      "next" => next,
      "status" => raw[:status],
      "started_at" => raw[:started_at],
      "ended_at" => raw[:ended_at]
    }
  end

  @doc "A finished step of the running turn, as the work row says it."
  @spec step_json(map()) :: map()
  def step_json(call),
    do: call |> Map.take(@step) |> Map.reject(fn {_key, value} -> value in [nil, false] end)

  @doc "How many facts a turn cited, and which of them changed since, as JSON."
  @spec receipt_json(map()) :: map()
  def receipt_json(receipt),
    do:
      Map.take(receipt, [:cited, :decisions, :changed, :changed_cited_refs, :changed_context_refs])

  @doc false
  def run_json(run) do
    shown = Entries.run_refs(run)

    %{
      "id" => run.id,
      "at" => run.at,
      "since" => run[:since],
      "done" => run[:done?] != false,
      "calls" => run |> Entries.visible_calls() |> Enum.map(&call_json(&1, shown)),
      "subagents" => for(item <- run[:subagents] || [], do: work_json(item)),
      "jobs" => for(item <- run[:jobs] || [], do: work_json(item)),
      "sources" =>
        for(item <- run[:evidence] || [], do: Map.take(item, [:ref, :what, :source_index, :file])),
      "plan" => run[:plan] || [],
      "facts" => run[:facts] || %{},
      "names" => run[:names] || [],
      "tickets" => run[:tickets] || [],
      "helpers" => run[:helpers] || %{},
      "receipt" =>
        run[:receipt] && Map.take(run.receipt, [:cited_only | @receipt_numbers ++ @receipt_refs])
    }
  end

  @doc """
  Whom `call` wrote to, as JSON: the agent, where it can be opened, and whether it was read or
  where it stands (`OnticWeb.ThreadLive.SentCalls.for_link/3`).
  """
  @spec sent_json(map()) :: map()
  def sent_json(call) do
    state = call[:recipient_state]

    %{
      "call_id" => call.call_id,
      "name" => call.target,
      "verb" => call.verb,
      "mark" => Remote.mark_json(call.recipient_mark),
      "session_id" => call.recipient_id,
      "instance" => call[:recipient_instance],
      "state" => state && %{"kind" => state.kind, "words" => state.words},
      # Whether anybody knows if it was read, and when it was.
      "tracked" => is_map_key(call, :read_at),
      "delivery" => call[:delivery_id],
      "read_at" => call[:read_at]
    }
  end

  @doc "The turns among `entries`, as JSON, with a message that nobody read yet."
  @spec unread([map()]) :: [map()]
  def unread(entries),
    do: for(%{"sent" => sent} = run <- entries, Enum.any?(sent, &unread?/1), do: run)

  @doc "Those of the turns `runs` (`unread/1`) with a message that was read since, with when."
  @spec read_since([map()]) :: [map()]
  def read_since(runs) do
    ids =
      for %{"sent" => sent} <- runs, message <- sent, unread?(message), do: message["delivery"]

    read = Ontic.Messages.read(ids)

    for %{"sent" => sent} = run <- runs,
        now =
          Enum.map(sent, &if(at = read[&1["delivery"]], do: %{&1 | "read_at" => at}, else: &1)),
        now != sent,
        do: %{run | "sent" => now}
  end

  defp unread?(message),
    do: message["tracked"] and message["read_at"] == nil and message["delivery"] != nil

  @doc "What a turn's evidence holds, in numbers and the states of its plan."
  @spec tally_json(map()) :: map()
  def tally_json(tally) do
    tally
    |> Map.take([:refs, :commands, :facts, :subagents])
    |> Map.put(:plan, for(step <- tally[:plan] || [], do: step.status))
  end

  @doc false
  def call_json(call, shown) do
    call
    |> Map.take(
      @texts ++ @numbers ++ @flags ++ [:family, :status, :started_at, :ended_at, :paths]
    )
    |> Map.put(:key, :erlang.phash2(call.key))
    |> Map.put(:refs, for(ref <- Map.get(call, :refs, []), ref in shown, do: ref))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp work_json(item) do
    item
    |> Map.take(@work_texts ++ @work_numbers ++ @work_times ++ [:kind, :status])
    |> Map.put(:workflow, item[:workflow] && workflow_json(item.workflow))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp workflow_json(workflow) do
    agents =
      for agent <- workflow.agents,
          do: Map.take(agent, @agent_texts ++ @agent_numbers ++ [:status, :started_at])

    %{
      "phases" => workflow.phases,
      "agents" => agents,
      "untold" => workflow[:untold?] == true
    }
  end

  ## The machine the owner looks from

  @doc "A turn the machine `instance` sent, as the drawer draws it."
  @spec run(map(), String.t()) :: map()
  def run(%{"id" => id} = json, instance) do
    [names] = RemoteNames.read([json], instance)
    tickets = Remote.named_tickets(json["tickets"], instance)
    helpers = if is_map(json["helpers"]), do: json["helpers"], else: %{}
    holds = RemoteHolds.by_call(json["holds"], instance)

    %{
      holds: holds,
      names: names,
      tickets: Map.new(tickets, fn {{:ticket, key}, ticket} -> {key, ticket} end),
      helpers:
        for({call, id} <- helpers, {:ok, id} <- [Ecto.UUID.cast(id)], into: %{}, do: {call, id}),
      id: id,
      type: :run,
      at: time(json["at"]),
      since: time(json["since"]),
      done?: json["done"] != false,
      reader: place(json["reader"]),
      calls:
        for(
          %{"call_id" => id} = call <- list(json["calls"]),
          do: call |> call_words() |> Map.put(:owner?, owned?(holds[id]))
        ),
      subagents: rows(json["subagents"]),
      jobs: rows(json["jobs"]),
      plan: Activity.plan_steps(%{"plan" => json["plan"]}) || [],
      facts: Remote.cited_facts(json["facts"]),
      receipt: receipt(json["receipt"]),
      evidence:
        for(
          %{"ref" => ref} = item when is_binary(ref) <- list(json["sources"]),
          do: source_words(%{ref: ref, what: text(item["what"])}, item)
        )
    }
  end

  defp owned?(%{hold: %{kind: kind}}), do: kind != :decision_ask
  defp owned?(_none), do: false

  # An older Ontic numbers no source and opens no file.
  defp source_words(source, item) do
    given = %{source_index: number(item["source_index"]), file: text(item["file"])}
    Map.merge(source, Map.reject(given, fn {_key, value} -> value == nil end))
  end

  @doc "A file's lines that `instance` sent, as `OnticWeb.EvidenceSource.excerpt/2` answers them."
  @spec excerpt(term(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def excerpt(
        {:ok, {:ok, %{"lines" => lines, "from" => from, "to" => to, "total" => total}}},
        _on
      )
      when is_list(lines) and is_integer(from) and is_integer(to) and is_integer(total),
      do: {:ok, %{lines: texts(lines), from: from, to: to, total: total}}

  def excerpt({:ok, {:ok, %{"error" => "" <> why}}}, _on), do: {:error, why}

  def excerpt({:ok, {:error, why}}, _on)
      when why == :not_found or elem(why, 0) in [:refused, :closed],
      do: {:error, "Preview unavailable."}

  def excerpt(_failed, instance), do: {:error, "#{instance} did not answer. Open it again."}

  defp place(%{"session" => session, "turn" => turn}) when is_integer(turn) do
    with {:ok, id} <- Ecto.UUID.cast(session), do: {id, turn}, else: (_none -> nil)
  end

  defp place(_older), do: nil

  @doc """
  Reads the turn `run`, or the running or newest one for nil, with `read`, which takes a turn and
  the cursor to look from. A turn far back takes more than one read, and `"at"` is where it stood.

  `had` is what the page has of it (`had/1`), so nothing is looked for twice. For a turn that is
  over, or that was nowhere, one read of the newest page tells of the helpers, and `"turn"` is
  `:kept`.
  """
  @spec read_turn(String.t() | nil, had(), read()) :: {:ok, map()} | {:error, term()}
  def read_turn(nil, _had, read), do: read.(nil, nil)

  def read_turn(run, nil, read) do
    with {:ok, %{"turn" => nil, "next" => "" <> _ = next} = first} <- read.(run, nil),
         {:ok, turn, at} <- read_back(run, read, next, @reads),
         do: {:ok, Map.merge(first, %{"turn" => turn, "at" => at})}
  end

  def read_turn(run, had, read) do
    with {:ok, newest} <- read.(nil, nil) do
      case {newest["turn"], had} do
        {%{"id" => ^run}, _had} -> {:ok, newest}
        {_another, {:at, at}} -> read_at(run, at, newest, read)
        _over -> {:ok, Map.put(newest, "turn", :kept)}
      end
    end
  end

  defp read_at(run, at, newest, read) do
    with {:ok, answer} <- read.(run, at),
         do: {:ok, Map.merge(newest, %{"turn" => answer["turn"] || :kept, "at" => at})}
  end

  defp read_back(_run, _read, _cursor, 0), do: {:ok, nil, nil}

  defp read_back(run, read, cursor, left) do
    case read.(run, cursor) do
      {:ok, %{"turn" => nil, "next" => "" <> _ = next}} -> read_back(run, read, next, left - 1)
      {:ok, answer} -> {:ok, answer["turn"], cursor}
      failed -> failed
    end
  end

  @typedoc "Not looked for yet, over or nowhere, or where a turn stands whose work goes on."
  @type had :: nil | :over | {:at, String.t() | nil}
  @type read :: (String.t() | nil, String.t() | nil -> {:ok, map()} | {:error, term()})

  @doc "What an open Activity has of its turn, for `read_turn/3`."
  @spec had(map()) :: had()
  def had(%{state: :none}), do: :over
  def had(%{run: %{done?: false}} = activity), do: {:at, activity[:at]}

  def had(%{run: %{subagents: agents, jobs: jobs}} = activity) do
    if Enum.any?(agents ++ jobs, &(&1.status == :running)),
      do: {:at, activity[:at]},
      else: :over
  end

  def had(_activity), do: nil

  @doc "What a turn cited, as another machine sent it whole or as its evidence line marks it."
  @spec receipt(term()) :: map() | nil
  def receipt(%{} = json) do
    numbers = Map.new(@receipt_numbers, &{&1, number(json[Atom.to_string(&1)]) || 0})
    refs = Map.new(@receipt_refs, &{&1, texts(json[Atom.to_string(&1)])})
    numbers |> Map.merge(refs) |> Map.put(:cited_only, json["cited_only"] == true)
  end

  def receipt(_none), do: nil

  @doc "What `tally_json/1` said, or nil from an older Ontic."
  @spec tally(term()) :: map() | nil
  def tally(%{"refs" => refs, "commands" => commands, "facts" => facts} = json)
      when is_integer(refs) and is_integer(commands) and is_integer(facts) do
    plan = for status <- list(json["plan"]), do: %{"content" => "step", "status" => status}
    steps = Activity.plan_steps(%{"plan" => plan}) || []

    tally = %{
      refs: refs,
      commands: commands,
      facts: facts,
      subagents: number(json["subagents"]) || 0
    }

    if steps == [], do: tally, else: Map.put(tally, :plan, steps)
  end

  def tally(_older), do: nil

  @doc "What `sent_json/1` said on the machine `instance`, for `ThreadComponents.call_line/1`."
  @spec sent(term(), String.t()) :: [map()]
  def sent(json, instance) do
    for %{"call_id" => id, "name" => name} = row <- list(json), is_binary(id), is_binary(name) do
      session = with "" <> _ = id <- row["session_id"], {:ok, id} <- Ecto.UUID.cast(id), do: id
      session = if is_binary(session), do: session
      # An agent on this machine opens here, any other on its own machine.
      machine = text(row["instance"])

      %{
        call_id: id,
        verb: text(row["verb"]) || "Sent to",
        target: name,
        icon: "hero-paper-airplane-micro",
        recipient_id: session,
        recipient_mark: Ontic.Fleet.Remote.mark_of(row["mark"]) || :unknown,
        recipient_instance: machine,
        recipient_state: state(row["state"]),
        recipient_path: session && sent_path(machine || instance, instance, session)
      }
      |> Map.merge(if row["tracked"] == true, do: %{read_at: time(row["read_at"])}, else: %{})
    end
  end

  defp sent_path(machine, thread_machine, session) do
    cond do
      machine == Ontic.Instances.name() ->
        "/sessions/" <> session

      machine == thread_machine or match?(%{enabled: true}, Ontic.Fleet.Store.get(machine)) ->
        Ontic.Fleet.Remote.thread_path(machine, session)

      # No page here reaches a machine that is not linked to this one.
      true ->
        nil
    end
  end

  # Of an agent that the link may not know, only the kind comes.
  @states %{queued: "Not sent yet", held: "On hold", denied: "Not allowed", failed: "Failed"}

  defp state(%{"kind" => kind} = json) do
    case Enum.find(@states, fn {known, _words} -> Atom.to_string(known) == kind end) do
      {kind, words} -> %{kind: kind, words: text(json["words"]) || words}
      nil -> nil
    end
  end

  defp state(_none), do: nil

  @doc "The step another machine finished last, for `Ontic.Activity.words/1`."
  @spec step(term()) :: map() | nil
  def step(%{} = json), do: call_words(json)
  def step(_none), do: nil

  @doc """
  The helpers another machine sent that still work, or nil from one on an older Ontic that names
  none. One before this list was the running ones alone sends those that answered too.
  """
  @spec asked(map()) :: [map()] | nil
  def asked(%{"helpers" => rows}) when is_list(rows) do
    for %{"id" => id, "label" => label, "state" => "running"} = row <- rows,
        {:ok, id} <- [Ecto.UUID.cast(id)],
        is_binary(label) do
      %{
        id: id,
        title: text(row["title"]),
        label: label,
        harness: Enum.find(@harnesses, &(Atom.to_string(&1) == row["harness"])),
        council: text(row["council"]),
        council_id: text(row["council_id"]),
        since: time(row["since"])
      }
    end
  end

  def asked(_older), do: nil

  @doc "What `waits/3` said on the machine `instance`, as the rows of the page."
  @spec waiting(term(), String.t()) :: [map()]
  def waiting(json, instance) do
    for %{"id" => id, "label" => label} = row <- list(json),
        {:ok, id} <- [Ecto.UUID.cast(id)],
        is_binary(label) do
      %{
        id: id,
        label: label,
        harness: Enum.find(@harnesses, &(Atom.to_string(&1) == row["harness"])),
        since: time(row["since"]),
        path: Ontic.Fleet.Remote.thread_path(instance, id)
      }
    end
  end

  @doc "What the other machine says goes on by itself, as the thread's strip draws it."
  @spec rows(term()) :: [map()]
  def rows(json),
    do: for(%{"work_id" => id} = item when is_binary(id) <- list(json), do: work(item))

  @doc "What `work/3` answered there, into the drawer that shows it."
  @spec opened(map(), term()) :: map()
  def opened(drawer, %{"state" => "ok", "output" => output} = json) when is_binary(output),
    do: %{drawer | state: :ok, output: output, truncated?: json["truncated"] == true}

  def opened(drawer, %{"state" => "ok", "workflow" => %{} = workflow}),
    do: %{drawer | state: :ok, workflow: workflow(workflow)}

  def opened(drawer, %{"state" => "ok"} = json) do
    messages = for %{} = message <- list(json["messages"]), do: message(message)
    state = if messages == [], do: :empty, else: :ok
    %{drawer | state: state, messages: messages, truncated?: json["truncated"] == true}
  end

  def opened(drawer, %{"state" => "gone"}), do: %{drawer | state: :unavailable, messages: []}

  def opened(drawer, failed),
    do: %{drawer | state: :error, error: could_not(failed)}

  defp could_not(%{"reason" => "stalled", "ms" => ms}) when is_integer(ms),
    do: "That machine could not read it: #{Disk.format_error({:stalled, ms})}."

  defp could_not(%{"reason" => "denied"}),
    do: "That machine could not read it: #{Disk.format_error(:eacces)}."

  defp could_not(_unsaid), do: "That machine could not read it. Try again."

  defp message(json) do
    tools =
      for %{"name" => name} = tool when is_binary(name) <- list(json["tools"]) do
        %{
          name: name,
          input: if(is_map(tool["input"]), do: tool["input"], else: %{}),
          output: text(tool["output"]),
          error: tool["error"] == true
        }
      end

    role = if json["role"] == "user", do: :user, else: :assistant
    %{role: role, text: text(json["text"]) || "", tools: tools}
  end

  defp workflow(%{} = json) do
    agents =
      for %{"index" => index} = agent when is_integer(index) <- list(json["agents"]) do
        agent
        |> fields(@agent_texts, &text/1)
        |> Map.merge(fields(agent, @agent_numbers, &number/1))
        |> Map.merge(%{status: status(agent["status"]), started_at: time(agent["started_at"])})
      end

    %{
      phases: for(phase <- list(json["phases"]), is_binary(phase), do: phase),
      agents: agents,
      untold?: json["untold"] == true
    }
  end

  defp workflow(_none), do: nil

  @doc "A call's record the other machine sent, as the call detail reads it."
  @spec raw(map()) :: map()
  def raw(json) do
    %{
      name: text(json["name"]) || "",
      input: if(is_map(json["input"]), do: json["input"]),
      output: text(json["output"]) || "",
      status: status(json["status"]),
      started_at: time(json["started_at"]),
      ended_at: time(json["ended_at"]),
      truncated?: json["truncated"] == true,
      size: number(json["size"]),
      next: number(json["next"])
    }
  end

  @doc """
  Reads on in the output of a call from where `raw` ends, 2 MB at most, with `read`, which
  answers the piece from a byte on. Answers `raw` with all that it read, or why it read nothing.
  """
  @spec read_on(map(), (non_neg_integer() -> {:ok, map()} | {:error, term()})) ::
          {:ok, map()} | {:error, term()}
  def read_on(%{next: from} = raw, read) when is_integer(from),
    do: read_on(raw, read, byte_size(raw.output) + @read_on_max)

  defp read_on(%{next: from} = raw, read, most)
       when is_integer(from) and byte_size(raw.output) < most do
    with {:ok, %{"output" => piece} = json} when is_binary(piece) and piece != "" <- read.(from) do
      more = raw(json)
      now = %{more | output: raw.output <> piece, input: raw.input}
      # What came stays when a later piece fails, and the page offers the rest again.
      with {:error, _why} <- read_on(now, read, most), do: {:ok, now}
    else
      {:error, why} -> {:error, why}
      _changed -> {:error, :gone}
    end
  end

  defp read_on(raw, _read, _most), do: {:ok, raw}

  defp call_words(json) do
    %{verb: "", running: "", clause: "", many: ""}
    |> Map.merge(fields(json, @texts, &text/1))
    |> Map.merge(fields(json, @numbers, &number/1))
    |> Map.merge(Map.new(@flags, &{&1, json[Atom.to_string(&1)] == true}))
    |> Map.merge(
      case texts(json["paths"]) do
        [] -> %{}
        paths -> %{paths: paths}
      end
    )
    |> Map.merge(%{
      key: json["key"],
      refs: texts(json["refs"]),
      family: family(json["family"]),
      icon: icon(json["icon"]),
      status: status(json["status"]),
      started_at: time(json["started_at"]),
      ended_at: time(json["ended_at"])
    })
  end

  defp work(json) do
    empty = Map.new(@work_texts ++ @work_numbers, &{&1, nil})

    empty
    |> Map.merge(fields(json, @work_texts, &text/1))
    |> Map.merge(fields(json, @work_numbers, &number/1))
    |> Map.merge(Map.new(@work_times, &{&1, time(json[Atom.to_string(&1)])}))
    |> Map.merge(%{
      kind: Enum.find(@kinds, :subagent, &(Atom.to_string(&1) == json["kind"])),
      status: status(json["status"]),
      workflow: workflow(json["workflow"])
    })
  end

  defp fields(json, keys, read) do
    for key <- keys,
        value = read.(json[Atom.to_string(key)]),
        value not in [nil, false],
        into: %{},
        do: {key, value}
  end

  defp status(value), do: Enum.find(@statuses, :completed, &(Atom.to_string(&1) == value))

  # Only an edit's clause counts in its own way.
  defp family("edit"), do: :edit
  defp family(_other), do: :other

  defp icon("hero-" <> _ = icon), do: icon
  defp icon(_none), do: "hero-wrench-micro"

  defp list(value), do: if(is_list(value), do: value, else: [])
  defp texts(value), do: for(text <- list(value), is_binary(text), do: text)
  defp text(value), do: if(is_binary(value), do: value)
  defp number(value), do: if(is_integer(value), do: value)

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp time(_none), do: nil
end
