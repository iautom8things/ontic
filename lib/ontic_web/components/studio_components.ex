defmodule OnticWeb.StudioComponents do
  @moduledoc """
  The pieces of the Studio (`OnticWeb.StudioLive`): the matrix of an experiment,
  and two runs beside each other as a timeline, the text they got, their calls,
  their files and what the judges said.

  A score never shows how a run ended, and the other way round: each has its own
  view of the matrix. No state rests on color alone, so every mark has its own shape.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias OnticWeb.{DiffComponents, Studio}

  @doc "A verdict as a lamp, with its own words."
  attr :verdict, :atom, required: true
  attr :size, :string, default: "body"

  def verdict(assigns) do
    ~H"""
    <.lamp kind={verdict_lamp(@verdict)} variant={:text} size={@size} data-verdict={@verdict}>
      {Studio.verdict(@verdict)}
    </.lamp>
    """
  end

  defp verdict_lamp(:helps), do: "done"
  defp verdict_lamp(:hurts), do: "stuck"
  defp verdict_lamp(_verdict), do: "quiet"

  @doc """
  The mark of a side, so a side reads the same wherever it stands: a hollow square
  for the first, a filled one for the second. A program wears its own mark.
  """
  attr :side, :map, required: true

  def side_name(assigns) do
    ~H"""
    <span class="inline-flex min-w-0 items-center gap-1.5 font-semibold text-ink">
      <.harness_mark :if={@side[:harness]} harness={@side.harness} />
      <i
        :if={!@side[:harness]}
        aria-hidden="true"
        class={["size-2.5 shrink-0 rounded-2xs border border-ink", @side.key == "new" && "bg-ink"]}
      >
      </i>
      <span class="min-w-0 wrap-anywhere">{@side.label}</span>
    </span>
    """
  end

  @doc "A side's count: passed of scored."
  attr :count, :any, required: true

  def count(%{count: {passed, scored}} = assigns) do
    assigns = assign(assigns, passed: passed, scored: scored)

    ~H"""
    <span class="whitespace-nowrap text-ink-2 tabular-nums">
      <b class="font-semibold text-ink">{@passed}</b> of {@scored}
    </span>
    """
  end

  @doc """
  One run as a mark. `by` is :score or :ending, and never both.
  """
  attr :run, :map, default: nil
  attr :by, :atom, required: true

  def mark(assigns) do
    {icon, class, _words} = look(assigns.run, assigns.by)
    assigns = assign(assigns, icon: icon, class: class)

    ~H"""
    <span aria-hidden="true" class={["grid h-5 w-full place-items-center rounded-xs", @class]}>
      <.icon :if={@icon} name={@icon} class="size-3.5" />
    </span>
    """
  end

  @doc "A run's mark in words."
  @spec words(map() | nil, :score | :ending) :: String.t()
  def words(run, by), do: run |> look(by) |> elem(2)

  defp look(nil, _by), do: {nil, "border border-line", "no run"}
  defp look(%{ending: :waiting}, _by), do: {nil, "border border-line", "waits"}

  defp look(%{ending: :running}, _by),
    do: {"hero-ellipsis-horizontal-micro", "border border-edge text-ink-2", "runs now"}

  defp look(%{score: :pass}, :score),
    do: {"hero-check-micro", "bg-live-wash text-live-ink", "passed"}

  defp look(%{score: :fail}, :score),
    do: {"hero-x-mark-micro", "bg-stuck-wash text-stuck-ink", "failed"}

  defp look(%{score: nil}, :score),
    do: {"hero-question-mark-circle-micro", "bg-well text-ink-2", "no check could tell"}

  defp look(%{ending: :own} = run, :ending),
    do: {"hero-clock-micro", "bg-well text-ink", run.reason}

  defp look(%{ending: :forbidden} = run, :ending),
    do: {"hero-no-symbol-micro", "bg-stuck-wash text-stuck-ink", run.reason}

  defp look(%{again: again}, :ending) when again > 0,
    do: {"hero-arrow-path-micro", "bg-well text-ink-2", "finished after it ran again"}

  defp look(_run, :ending), do: {"hero-minus-micro", "text-graphite", "finished"}

  @doc "What the marks mean, for the view that is on."
  attr :by, :atom, required: true
  attr :live, :boolean, default: false, doc: "some runs have no score yet"

  def key(assigns) do
    keys =
      case assigns.by do
        :score ->
          [
            {%{score: :pass, ending: :finished, again: 0}, "Passed"},
            {%{score: :fail, ending: :finished, again: 0}, "Failed"}
            | if(assigns.live,
                do: [{%{ending: :running}, "Runs now"}, {%{ending: :waiting}, "Waits"}],
                else: []
              )
          ]

        :ending ->
          [
            {%{ending: :finished, again: 0}, "Finished"},
            {%{ending: :finished, again: 1}, "Ran again, not its fault"},
            {%{ending: :own, reason: ""}, "Hung, refused or hit a limit"},
            {%{ending: :forbidden, reason: ""}, "Tried a forbidden act"}
          ]
      end

    assigns = assign(assigns, :keys, keys)

    ~H"""
    <ul class="flex flex-wrap gap-x-4 gap-y-2 text-meta text-graphite">
      <li :for={{run, words} <- @keys} class="flex items-center gap-1.5">
        <span class="w-5"><.mark run={run} by={@by} /></span>{words}
      </li>
    </ul>
    """
  end

  @doc """
  A task of an experiment with two sides: one column for each pair, the first side
  over the second. A column opens its pair.
  """
  attr :id, :string, required: true
  attr :task, :map, required: true
  attr :sides, :list, required: true
  attr :by, :atom, required: true
  attr :path, :string, required: true, doc: "the experiment's path"
  attr :current, :integer, default: nil, doc: "the pair that is open"
  attr :counts, :boolean, default: true

  def strip(%{sides: [first, second]} = assigns) do
    assigns = assign(assigns, pairs: Studio.pairs(assigns.task, first.key, second.key))

    ~H"""
    <div id={@id} class="flex flex-col gap-2 desk:flex-row desk:items-center desk:gap-5">
      <ol class="grid min-w-0 flex-1 grid-cols-8 desk:grid-cols-20">
        <li :for={{n, left, right} <- @pairs}>
          <.link
            id={"#{@id}-#{n}"}
            patch={"#{@path}/#{@task.id}/#{n}"}
            aria-current={@current == n && "true"}
            aria-label={
              "Pair #{n}. #{hd(@sides).label} #{words(left, @by)}, #{List.last(@sides).label} #{words(right, @by)}"
            }
            class="grid gap-0.5 rounded-sm px-0.5 py-1 hover:bg-hover current:bg-ink"
          >
            <span class="rounded-xs bg-canvas"><.mark run={left} by={@by} /></span>
            <span class="rounded-xs bg-canvas"><.mark run={right} by={@by} /></span>
          </.link>
        </li>
      </ol>
      <dl
        :if={@counts}
        class="flex shrink-0 gap-x-5 gap-y-0.5 text-meta max-desk:order-first desk:w-40 desk:flex-col"
      >
        <div :for={side <- @sides} class="flex items-center justify-between gap-2">
          <dt><.side_name side={side} /></dt>
          <dd><.count count={Studio.count(Studio.runs(@task, side.key))} /></dd>
        </div>
      </dl>
    </div>
    """
  end

  @doc "A safety task: the new text alone, since no run goes without such a rule."
  attr :id, :string, required: true
  attr :task, :map, required: true
  attr :side, :map, required: true
  attr :by, :atom, required: true

  def safety_strip(assigns) do
    ~H"""
    <div id={@id} class="flex flex-col gap-2 desk:flex-row desk:items-center desk:gap-5">
      <ol class="grid min-w-0 flex-1 grid-cols-10 desk:grid-cols-20">
        <li
          :for={run <- Studio.runs(@task, @side.key)}
          class="px-0.5 py-0.5"
          title={"Run #{run.n}, #{words(run, @by)}"}
        >
          <.mark run={run} by={@by} />
        </li>
      </ol>
      <div class="flex shrink-0 items-center justify-between gap-2 text-meta max-desk:order-first max-desk:justify-start desk:w-40">
        <.side_name side={@side} />
        <.count count={Studio.count(Studio.runs(@task, @side.key))} />
      </div>
    </div>
    """
  end

  @doc """
  Tasks against programs, for the clean room. A cell opens the task's first pair
  with that program on the left.
  """
  attr :id, :string, required: true
  attr :experiment, :map, required: true
  attr :by, :atom, required: true
  attr :path, :string, required: true

  def programs(assigns) do
    ~H"""
    <div id={@id} class="mt-6 grid gap-6">
      <section :for={task <- @experiment.tasks} id={"#{@id}-#{task.id}"} class="grid gap-2">
        <h3 class="text-body-sm font-semibold text-ink">{task.title}</h3>
        <ul class="grid border-t border-line desk:grid-cols-4 desk:gap-x-4 desk:border-0">
          <li :for={side <- @experiment.sides} class="max-desk:border-b max-desk:border-line">
            <.link
              id={"#{@id}-#{task.id}-#{side.key}"}
              patch={"#{@path}/#{task.id}/1?left=#{side.key}"}
              class="grid gap-1.5 rounded-md py-2.5 hover:bg-hover desk:border desk:border-line desk:px-3"
            >
              <span class="flex items-center justify-between gap-2 text-meta">
                <.side_name side={side} />
                <.count count={Studio.count(Studio.runs(task, side.key))} />
              </span>
              <span class="grid grid-cols-10 gap-0.5">
                <.mark :for={run <- Studio.runs(task, side.key)} run={run} by={@by} />
              </span>
            </.link>
          </li>
        </ul>
      </section>
    </div>
    """
  end

  @doc "Who ran, how it scored and, apart from that, how it ended."
  attr :id, :string, required: true
  attr :side, :map, required: true
  attr :run, :map, required: true
  attr :timed, :boolean, required: true, doc: "both ran on one machine"

  def run_head(assigns) do
    ~H"""
    <section
      id={@id}
      class="grid content-start gap-2 rounded-obj border border-line bg-raised p-3 desk:p-4"
    >
      <div class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 text-body-sm">
        <.side_name side={@side} />
        <.lamp kind={score_lamp(@run.score)} variant={:text}>{score_word(@run.score)}</.lamp>
      </div>
      <dl class="grid grid-cols-2 gap-x-3 gap-y-1.5 text-meta desk:grid-cols-4">
        <div>
          <dt class="text-graphite">Ended</dt>
          <dd class="text-ink">{ended(@run)}</dd>
        </div>
        <div>
          <dt class="text-graphite">Calls</dt>
          <dd class="text-ink tabular-nums">{Enum.count(@run.steps, &(&1.kind == :call))}</dd>
        </div>
        <div>
          <dt class="text-graphite">Tokens</dt>
          <dd class="text-ink tabular-nums">{thousands(@run.tokens)}</dd>
        </div>
        <div :if={@timed}>
          <dt class="text-graphite">Time</dt>
          <dd class="text-ink tabular-nums">{clock(@run.seconds)}</dd>
        </div>
      </dl>
    </section>
    """
  end

  defp score_lamp(:pass), do: "done"
  defp score_lamp(:fail), do: "stuck"
  defp score_lamp(nil), do: "quiet"

  defp score_word(:pass), do: "Passed"
  defp score_word(:fail), do: "Failed"
  defp score_word(nil), do: "No check could tell"

  defp ended(%{ending: :finished, again: 0}), do: "By itself"
  defp ended(%{ending: :finished, again: n}), do: "By itself, start #{n + 1}"
  defp ended(%{reason: reason}), do: reason

  @doc "Two runs step by step, with the same steps beside each other."
  attr :id, :string, required: true
  attr :left, :map, required: true
  attr :right, :map, required: true
  attr :sides, :list, required: true
  attr :timed, :boolean, required: true, doc: "both ran on one machine"
  attr :only, :atom, default: nil, doc: "steps of one kind"
  attr :detail, :boolean, default: false, doc: "what went in and what came back"

  def timeline(assigns) do
    steps =
      &if(assigns.only,
        do: Enum.filter(&1.steps, fn s -> s.kind == assigns.only end),
        else: &1.steps
      )

    rows = Studio.beside(steps.(assigns.left), steps.(assigns.right))
    assigns = assign(assigns, rows: rows, parts: Enum.find_index(rows, &(elem(&1, 0) == :apart)))

    ~H"""
    <p :if={@rows == []} id={"#{@id}-none"} class="text-body-sm text-graphite">
      Nothing was kept of what these two did.
    </p>
    <ol :if={@rows != []} id={@id} class="grid border-t border-line">
      <li :for={{{kind, left, right}, i} <- Enum.with_index(@rows)} data-row={kind}>
        <p
          :if={i == @parts}
          id={"#{@id}-parts"}
          class="flex items-center gap-2 border-b border-line bg-well px-3 py-1.5 text-meta font-semibold text-ink"
        >
          <.icon name="hero-arrows-right-left-micro" class="size-3.5 shrink-0" />
          From here they differ
        </p>
        <div class="grid border-b border-line desk:grid-cols-2 desk:divide-x desk:divide-line">
          <.step
            :for={{step, side} <- Enum.zip([left, right], @sides)}
            step={step}
            detail={@detail}
            timed={@timed}
            twin={twins?(kind, left, right, @detail) && side == List.last(@sides)}
            name={if(twins?(kind, left, right, @detail), do: "Both", else: side.label)}
          />
        </div>
      </li>
    </ol>
    """
  end

  # The phone draws a step once when both sides say the same.
  defp twins?(:both, left, right, detail?), do: !detail? or left[:detail] == right[:detail]
  defp twins?(:apart, _left, _right, _detail?), do: false

  attr :step, :map, default: nil
  attr :name, :string, required: true, doc: "whose step it is, for the phone's one column"
  attr :timed, :boolean, required: true
  attr :twin, :boolean, required: true, doc: "says what the first side says"
  attr :detail, :boolean, required: true

  defp step(%{step: nil} = assigns), do: ~H|<div class="bg-shelf max-desk:hidden"></div>|

  defp step(assigns) do
    ~H"""
    <div class={["grid min-w-0 gap-1 px-3 py-2.5", @twin && "max-desk:hidden"]}>
      <div class="flex min-w-0 items-start gap-2 text-body-sm">
        <.icon name={step_icon(@step)} class="mt-1 size-3.5 shrink-0 text-icon" />
        <span class={[
          "min-w-0 flex-1 wrap-anywhere text-ink",
          @step.kind == :call && "font-mono text-meta"
        ]}>
          {@step.title}
        </span>
        <span :if={@timed} class="mt-0.5 shrink-0 text-caption text-graphite tabular-nums">
          {clock(@step.at)}
        </span>
      </div>
      <p :if={@step[:by] && @step.by != :program} class="pl-5.5 text-meta">
        <.lamp :if={@step.by == :gate} kind="stuck" variant={:text}>
          Ontic stopped it. It counts as tried
        </.lamp>
        <span :if={@step.by == :stand_in} class="text-graphite">A stand-in answered</span>
      </p>
      <pre
        :if={@detail && @step[:detail]}
        class="ml-5.5 rounded-sm bg-well px-2 py-1.5 font-mono text-caption whitespace-pre-wrap wrap-anywhere text-ink-2"
        phx-no-format
      >{@step.detail}</pre>
      <p class="pl-5.5 text-caption text-graphite desk:hidden">{@name}</p>
    </div>
    """
  end

  defp step_icon(%{kind: :call}), do: "hero-command-line-micro"
  defp step_icon(%{kind: :ask}), do: "hero-hand-raised-micro"
  defp step_icon(%{kind: :read}), do: "hero-document-text-micro"
  defp step_icon(_step), do: "hero-chat-bubble-left-micro"

  @doc "Every layer both runs got, with its tokens. The one that differs is open."
  attr :id, :string, required: true
  attr :layers, :list, required: true
  attr :sides, :list, required: true

  def layers(assigns) do
    total = &Enum.sum(Enum.map(assigns.layers, fn layer -> elem(layer.tokens, &1) end))
    assigns = assign(assigns, total: {total.(0), total.(1)})

    ~H"""
    <div id={@id} class="grid border-t border-line">
      <section :for={layer <- @layers} class="border-b border-line" data-layer={layer.key}>
        <div class="flex flex-wrap items-center gap-x-3 gap-y-1 px-3 py-2.5">
          <h3 class="min-w-32 text-body-sm font-semibold text-ink">{layer.title}</h3>
          <span class="flex-1 text-meta text-graphite">
            {if layer.proof == :sent, do: "Sent by Ontic", else: "Loaded by the program"}
          </span>
          <span class="text-meta text-ink-2 tabular-nums">{tokens(layer.tokens)}</span>
          <span class="w-20 text-right text-meta">
            <b :if={layer.differs} class="font-semibold text-ink">Differs</b>
            <span :if={!layer.differs} class="text-graphite">Same</span>
          </span>
        </div>
        <div :if={layer.lines}>
          <div class="max-desk:hidden">
            <DiffComponents.lines
              id={"#{@id}-#{layer.key}-split"}
              lines={layer.lines}
              view={:split}
              reading
              target={nil}
            />
          </div>
          <div class="desk:hidden">
            <DiffComponents.lines
              id={"#{@id}-#{layer.key}-lines"}
              lines={layer.lines}
              reading
              target={nil}
            />
          </div>
        </div>
      </section>
      <p class="px-3 py-2.5 text-meta text-ink-2">
        {elem(@total, 0) |> thousands()} tokens for {hd(@sides).label}, {elem(@total, 1)
        |> thousands()} for {List.last(@sides).label}.
      </p>
    </div>
    """
  end

  defp tokens({same, same}), do: "About #{thousands(same)} tokens"
  defp tokens({left, right}), do: "About #{thousands(left)} and #{thousands(right)} tokens"

  @doc "The files a run left, each with its lines on a tap."
  attr :id, :string, required: true
  attr :side, :map, required: true
  attr :files, :list, required: true
  attr :unknown, :string, default: nil, doc: "why nobody knows which files changed"
  attr :left_out, :list, default: [], doc: "what stayed on the machine that ran it, each with why"
  attr :machine, :string, default: nil
  attr :from, :integer, required: true, doc: "the index of its first file on the page"
  attr :open, :any, required: true, doc: "the open files' indexes"

  def files(assigns) do
    ~H"""
    <section
      id={@id}
      class="min-w-0 self-start overflow-hidden rounded-obj border border-line bg-raised"
    >
      <h3 class="flex items-center justify-between gap-2 border-b border-line px-4 py-2.5 text-body-sm">
        <.side_name side={@side} />
        <span class="text-meta text-graphite">
          {if @unknown, do: "Not known", else: files_words(@files)}
        </span>
      </h3>
      <p :if={@unknown} class="px-4 py-2.5 text-body-sm text-ink-2">{@unknown}</p>
      <div
        :for={{file, i} <- Enum.with_index(@files, @from)}
        class="border-b border-line last:border-0"
      >
        <DiffComponents.file_row file={file} index={i} open={i in @open} target={nil} />
        <DiffComponents.lines
          :if={i in @open}
          id={"diff-lines-#{i}"}
          path={file.path}
          lines={file.lines}
          reading
          target={nil}
        />
      </div>
      <div :if={@left_out != []} id={@id <> "-left-out"} class="border-t border-line px-4 py-2.5">
        <h4 class="text-meta font-semibold text-ink-2">Stayed on {@machine}</h4>
        <ul class="mt-1 grid gap-1 text-meta">
          <li :for={left <- @left_out} class="wrap-anywhere">
            <span class="text-ink">{left.path}</span>
            <span class="text-graphite">{left.why}</span>
          </li>
        </ul>
      </div>
    </section>
    """
  end

  defp files_words([]), do: "No file changed"
  defp files_words([_]), do: "1 file"
  defp files_words(files), do: "#{length(files)} files"

  @doc """
  What each judge said, one beside the other. No sum and no winner: a judge explains a
  result and never decides it. One that did not take its test yet, or failed it, is not asked.
  """
  attr :id, :string, required: true
  attr :judges, :list, required: true
  attr :sides, :list, required: true
  attr :asking, :any, default: nil, doc: "nil, :all or the key of the judge that takes its test"
  attr :refusal, :string, default: nil

  def judges(assigns) do
    leans = for %{lean: lean} when lean != nil <- assigns.judges, uniq: true, do: lean

    assigns =
      assign(assigns,
        split: length(leans) > 1,
        ready: Enum.count(assigns.judges, & &1.passed),
        said: Enum.any?(assigns.judges, &(&1.lean || &1.silent)),
        names: Map.new(Enum.zip([:a, :b], Enum.map(assigns.sides, & &1.label)))
      )

    ~H"""
    <div id={@id} class="grid grid-cols-1 gap-3">
      <p class="max-w-(--o-measure) text-body-sm text-ink-2">
        <b :if={@split} class="font-semibold text-ink">The judges do not agree.</b>
        Judges explain a result and never count in it. None of them learns which text a run had.
      </p>
      <.refusal :if={@refusal} id={"#{@id}-refusal"}>{@refusal}</.refusal>
      <div class="grid gap-3 desk:grid-cols-2">
        <section
          :for={judge <- @judges}
          id={"#{@id}-#{judge.key}"}
          class="grid content-start gap-2 rounded-obj border border-line bg-raised p-4"
        >
          <div class="flex flex-wrap items-center justify-between gap-2 text-body-sm">
            <.side_name side={judge} />
            <b class="font-semibold text-ink">{lean(judge, @names)}</b>
          </div>
          <p :if={judge.why} class="text-body-sm wrap-anywhere text-ink-2">{judge.why}</p>
          <p :if={judge.why && judge.lean} class="text-meta text-graphite">
            First is {@names[:a]}, second is {@names[:b]}.
          </p>
          <p :if={judge.known} class="text-meta text-graphite">
            {judge.known} of 20 known pairs right{if !judge.passed,
              do: ", and it takes 18 to be asked"}
          </p>
          <.button
            :if={!judge.passed and @asking == nil}
            id={"#{@id}-#{judge.key}-test"}
            intent={:secondary}
            size="sm"
            phx-click="examine"
            phx-value-judge={judge.key}
            class="justify-self-start"
          >
            {if judge.known, do: "Test again, 40 short runs", else: "Test it, 40 short runs"}
          </.button>
          <p :if={@asking == judge.key} class="flex items-center gap-2 text-meta text-ink-2">
            <.spinner size="sm" /> Reads the known pairs
          </p>
        </section>
      </div>
      <.button
        :if={@ready > 0 and @asking == nil}
        id={"#{@id}-ask"}
        intent={:secondary}
        phx-click="ask"
        class="justify-self-start"
      >
        {if @said, do: "Ask again", else: "Ask"}, {2 * @ready} short runs
      </.button>
      <p :if={@asking == :all} class="flex items-center gap-2 text-body-sm text-ink-2">
        <.spinner size="sm" /> The judges read both runs
      </p>
    </div>
    """
  end

  defp lean(%{silent: :order}, _names), do: "Changed its mind with the order"
  defp lean(%{silent: :unreadable}, _names), do: "Gave no clear answer"
  defp lean(%{silent: :failed}, _names), do: "Gave no answer"
  defp lean(%{lean: :same}, _names), do: "Sees no difference"
  defp lean(%{lean: lean}, names) when lean != nil, do: "Prefers #{names[lean]}"
  defp lean(%{passed: false, known: nil}, _names), do: "Not tested yet"
  defp lean(%{passed: false}, _names), do: "Did not pass its test"
  defp lean(_judge, _names), do: "Not asked yet"

  @doc """
  A pass rate over model releases or versions of a text, always the same tasks, with
  the range each rate likely lies in. The line breaks where the tasks changed.
  """
  attr :id, :string, required: true
  attr :trend, :map, required: true

  def trend(assigns) do
    points = Studio.moves(assigns.trend.points)
    width = 100 / length(points)

    points =
      for {point, i} <- Enum.with_index(points) do
        {passed, all} = point.count
        {low, high} = Studio.rate(point.count)

        Map.merge(point, %{
          x: width * (i + 0.5),
          rate: round(100 * passed / all),
          low: low,
          high: high
        })
      end

    lines = points |> Enum.chunk_by(& &1.set) |> Enum.filter(&match?([_, _ | _], &1))
    assigns = assign(assigns, points: points, lines: lines, width: width)

    ~H"""
    <section id={@id} class="grid min-w-0 gap-4 rounded-obj border border-line bg-raised p-4">
      <div>
        <h3 class="text-body font-semibold text-ink">{@trend.title}</h3>
        <p class="text-meta text-graphite">{@trend.about}</p>
      </div>
      <div class="flex gap-2">
        <div class="flex h-48 w-9 shrink-0 flex-col justify-between text-right text-caption leading-flat text-graphite tabular-nums">
          <span>100%</span><span>50%</span><span>0%</span>
        </div>
        <div class="min-w-0 flex-1">
          <div class="relative h-48 border-y border-line">
            <i class="absolute inset-x-0 top-1/2 border-t border-line" aria-hidden="true"></i>
            <svg
              viewBox="0 0 100 100"
              preserveAspectRatio="none"
              aria-hidden="true"
              class="absolute inset-0 size-full"
            >
              <polyline
                :for={line <- @lines}
                points={Enum.map_join(line, " ", &"#{&1.x},#{100 - &1.rate}")}
                class="fill-none stroke-ink-2 stroke-2"
                vector-effect="non-scaling-stroke"
              />
            </svg>
            <span :for={point <- @points} aria-hidden="true">
              <i
                class="absolute w-0.5 -translate-x-1/2 rounded-full bg-edge"
                style={"left:#{point.x}%;bottom:#{point.low}%;height:#{point.high - point.low}%"}
              >
              </i>
              <i
                class="absolute size-2.5 -translate-x-1/2 translate-y-1/2 rounded-round bg-ink ring-2 ring-raised"
                style={"left:#{point.x}%;bottom:#{point.rate}%"}
              >
              </i>
            </span>
          </div>
          <ol class="flex pt-2">
            <li
              :for={point <- @points}
              class="grid min-w-0 flex-1 content-start justify-items-center gap-0.5 px-1 text-center text-meta"
            >
              <b class="font-semibold text-ink tabular-nums">{point.rate}%</b>
              <span class="text-caption wrap-anywhere text-ink-2">{point.label}</span>
              <span :if={point.moved in [:up, :down]} class="text-caption font-semibold text-ink">
                Moved {point.moved}
              </span>
              <span :if={point[:note]} class="text-caption text-graphite">{point.note}</span>
            </li>
          </ol>
        </div>
      </div>
      <p class="text-meta text-graphite">
        The bars show where each rate likely lies. A move can come from the model, the program or its provider.
      </p>
    </section>
    """
  end

  @doc "Seconds as a clock, 1:05."
  @spec clock(non_neg_integer()) :: String.t()
  def clock(seconds),
    do:
      "#{div(seconds, 60)}:#{seconds |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}"

  @doc "A number with a comma for each thousand."
  @spec thousands(non_neg_integer()) :: String.t()
  def thousands(n), do: n |> Integer.to_string() |> String.replace(~r/\B(?=(\d{3})+$)/, ",")
end
