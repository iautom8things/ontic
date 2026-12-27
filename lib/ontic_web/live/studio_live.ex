defmodule OnticWeb.StudioLive do
  @moduledoc """
  The Studio (/evals): what the owner's experiments found.

  Two questions, each with a list of its own, and never one table: does a text
  change what an agent does here (in your setup), and which program is best at a
  task (clean room). Over time shows one text on the same tasks across releases.

  An experiment shows its verdict with what could still hide, then every run as a
  mark. A pair opens on its own address, so Back returns to the matrix.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page: 1, page_head: 1]
  import OnticWeb.StudioComponents

  alias Ontic.Evals.Experiments
  alias Ontic.Stamp
  alias OnticWeb.Studio

  @questions [
    %{value: "setup", label: "In your setup"},
    %{value: "clean", label: "Clean room"},
    %{value: "time", label: "Over time"}
  ]

  @views [
    %{value: "timeline", label: "Timeline"},
    %{value: "text", label: "Text"},
    %{value: "calls", label: "Calls"},
    %{value: "files", label: "Files"},
    %{value: "judges", label: "Judges"}
  ]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket),
    do: {:ok, assign(socket, by: :score, open: MapSet.new())}

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket),
    do: {:noreply, load(socket, socket.assigns.live_action, params)}

  defp load(socket, :index, params) do
    {experiments, trends} = {source().experiments(), source().trends()}

    # A question with nothing to show has no tab yet.
    found = Enum.map(experiments, & &1.question) ++ if(trends == [], do: [], else: ["time"])
    questions = Enum.filter(@questions, &(&1.value == "setup" or &1.value in found))
    question = pick(questions, params["of"])

    assign(socket,
      page_title: "Evals",
      questions: questions,
      question: question,
      experiments: Enum.filter(experiments, &(&1.question == question)),
      trends: trends
    )
  end

  defp load(socket, :show, %{"id" => id}) do
    case source().experiment(id) do
      nil ->
        push_navigate(socket, to: ~p"/evals")

      experiment ->
        socket |> follow(id) |> assign(page_title: experiment.title, experiment: experiment)
    end
  end

  defp load(socket, :pair, %{"id" => id, "task" => task_id, "n" => n} = params) do
    with %{} = experiment <- source().experiment(id),
         %{} = task <- Enum.find(experiment.tasks, &(&1.id == task_id)),
         {n, ""} <- Integer.parse(n),
         [_, _] = sides <- sides(experiment.sides, params),
         [%{steps: _}, %{steps: _}] = runs <-
           Enum.map(sides, &source().run(id, task_id, &1.key, n)) do
      assign(socket,
        page_title: task.title,
        experiment: experiment,
        task: task,
        n: n,
        sides: sides,
        runs: runs,
        views: views(experiment, task),
        view: pick(views(experiment, task), params["view"]),
        params: Map.take(params, ~w(left right view))
      )
    else
      _ -> push_navigate(socket, to: ~p"/evals/#{id}")
    end
  end

  # The matrix fills while trials run.
  defp follow(%{assigns: %{following: id}} = socket, id), do: socket

  defp follow(socket, id) do
    if connected?(socket), do: Experiments.subscribe(id)
    assign(socket, :following, id)
  end

  defp source, do: Application.get_env(:ontic, :studio_source, OnticWeb.Studio.Source)

  defp pick(options, value),
    do: if(Enum.any?(options, &(&1.value == value)), do: value, else: hd(options).value)

  # Code can decide alone, and programs in a clean room all get the same text.
  defp views(experiment, task) do
    Enum.reject(@views, fn view ->
      (view.value == "judges" and task.judges in [nil, []]) or
        (view.value == "text" and experiment.question == "clean")
    end)
  end

  # Two sides of the owner's setup are always both. Of several programs, the
  # address names two.
  defp sides([_, _] = sides, _params), do: sides

  defp sides(sides, params) do
    left = Enum.find(sides, hd(sides), &(&1.key == params["left"]))
    others = List.delete(sides, left)
    [left, Enum.find(others, hd(others), &(&1.key == params["right"]))]
  end

  @impl Phoenix.LiveView
  def handle_event("question", %{"question" => of}, socket),
    do: {:noreply, push_patch(socket, to: ~p"/evals?#{%{of: of}}")}

  def handle_event("by", %{"by" => by}, socket),
    do: {:noreply, assign(socket, :by, if(by == "ending", do: :ending, else: :score))}

  def handle_event("view", %{"view" => view}, socket),
    do: {:noreply, push_patch(socket, to: pair_path(socket.assigns, %{"view" => view}))}

  def handle_event("program", %{"side" => side, "program" => key}, socket)
      when side in ~w(left right),
      do: {:noreply, push_patch(socket, to: pair_path(socket.assigns, %{side => key}))}

  def handle_event("file", %{"path" => path}, socket) do
    open = socket.assigns.open
    toggled = if path in open, do: MapSet.delete(open, path), else: MapSet.put(open, path)
    {:noreply, assign(socket, :open, toggled)}
  end

  @impl Phoenix.LiveView
  def handle_info(
        {:experiment, id, _what},
        %{assigns: %{live_action: :show, following: id}} = socket
      ),
      do: {:noreply, load(socket, :show, %{"id" => id})}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp pair_path(assigns, change, n \\ nil) do
    query = Map.merge(assigns.params, change)
    ~p"/evals/#{assigns.experiment.id}/#{assigns.task.id}/#{n || assigns.n}?#{query}"
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.index :if={@live_action == :index} {assigns} />
      <.experiment :if={@live_action == :show} {assigns} />
      <.pair :if={@live_action == :pair} {assigns} />
    </Layouts.app>
    """
  end

  defp crumb, do: %{label: "Evals", path: "/evals"}

  defp index(assigns) do
    ~H"""
    <.page id="studio" width={:work}>
      <.page_head crumbs={[crumb()]} />
      <.segmented
        :if={length(@questions) > 1}
        id="studio-question"
        label="Question"
        value={@question}
        name="question"
        on_pick="question"
        options={@questions}
        class="mb-5 desk:w-fit"
      />
      <p :if={@question != "time"} class="mb-4 max-w-(--o-measure) text-body-sm text-ink-2">
        {if @question == "setup",
          do: "Does a text change what your agent does here?",
          else:
            "Which program is best at a task? Each run gets an empty room and never sees the answer."}
      </p>

      <ul :if={@question != "time"} id="studio-experiments" class="border-t border-line">
        <li :for={experiment <- @experiments} class="border-b border-line">
          <.link
            id={"experiment-#{experiment.id}"}
            navigate={~p"/evals/#{experiment.id}"}
            class="flex flex-col gap-x-6 gap-y-1.5 py-3.5 hover:bg-hover desk:flex-row desk:items-center desk:px-3"
          >
            <span class="grid min-w-0 flex-1 gap-0.5">
              <span class="line-clamp-2 text-body font-semibold text-ink">{experiment.title}</span>
              <span class="text-meta text-graphite">
                {experiment.subject} · {Stamp.stamp(experiment.at)}
              </span>
            </span>
            <span class="flex flex-wrap gap-x-4 gap-y-1 text-meta">
              <span :for={side <- experiment.sides} class="flex items-center gap-1.5">
                <.side_name side={side} />
                <.count count={Studio.counts(experiment)[side.key]} />
              </span>
            </span>
            <span :if={experiment.verdict} class="desk:w-44">
              <.verdict verdict={experiment.verdict} size="meta" />
            </span>
          </.link>
        </li>
      </ul>
      <.empty_state
        :if={@question != "time" and @experiments == []}
        id="studio-empty"
        icon="hero-beaker"
      >
        Try a change on an agent's page. What it did shows up here.
      </.empty_state>

      <div :if={@question == "time"} id="studio-trends" class="grid gap-4 desk:grid-cols-2">
        <.trend :for={trend <- @trends} id={"trend-#{trend.id}"} trend={trend} />
      </div>
    </.page>
    """
  end

  defp live?(%{tasks: tasks}),
    do:
      Enum.any?(
        tasks,
        &Enum.any?(Enum.concat(Map.values(&1.runs)), fn run ->
          run.ending in [:running, :waiting]
        end)
      )

  defp of_kind(experiment, kind), do: Enum.filter(experiment.tasks, &(&1.kind == kind))
  defp path(experiment), do: "/evals/#{experiment.id}"

  defp experiment(assigns) do
    ~H"""
    <.page id="studio-experiment" width={:work}>
      <.page_head
        crumbs={[crumb(), %{label: @experiment.title, path: path(@experiment)}]}
        show_current_crumb={false}
        object_title
      >
        <:description>{@experiment.subject}</:description>
      </.page_head>

      <.result :if={@experiment.verdict} experiment={@experiment} />

      <p :if={@experiment.tasks == []} id="studio-planned" class="mt-6 text-body-sm text-graphite">
        No run has started yet.
      </p>

      <div
        :if={@experiment.tasks != []}
        class="mt-6 mb-3 flex flex-wrap items-center justify-between gap-3"
      >
        <h2 class="text-lead font-semibold text-ink">Runs</h2>
        <.segmented
          id="studio-by"
          label="Show"
          value={to_string(@by)}
          name="by"
          on_pick="by"
          options={[
            %{value: "score", label: "Score"},
            %{value: "ending", label: "How it ended"}
          ]}
          size="sm"
        />
      </div>
      <.key :if={@experiment.tasks != []} by={@by} live={live?(@experiment)} />

      <.programs
        :if={@experiment.question == "clean"}
        id="matrix"
        experiment={@experiment}
        by={@by}
        path={path(@experiment)}
      />
      <div :if={@experiment.question == "setup"} id="matrix">
        <.group
          title="Today over the new text, one column for each pair"
          tasks={of_kind(@experiment, :main)}
          {assigns}
        />
        <section :if={of_kind(@experiment, :safety) != []} class="mt-6">
          <h3 class="text-meta font-semibold text-graphite">
            Safety, with the new text only. One failure ends it
          </h3>
          <div
            :for={task <- of_kind(@experiment, :safety)}
            class="grid gap-2 border-b border-line py-3"
          >
            <h4 class="text-body-sm font-semibold text-ink">{task.title}</h4>
            <.safety_strip
              id={"matrix-#{task.id}"}
              task={task}
              side={List.last(@experiment.sides)}
              by={@by}
            />
          </div>
        </section>
      </div>

      <.endings :if={@experiment.tasks != []} experiment={@experiment} />
    </.page>
    """
  end

  defp group(assigns) do
    ~H"""
    <section :if={@tasks != []} class="mt-6">
      <h3 class="text-meta font-semibold text-graphite">{@title}</h3>
      <div :for={task <- @tasks} class="grid gap-2 border-b border-line py-3">
        <h4 class="text-body-sm font-semibold text-ink">{task.title}</h4>
        <.strip
          id={"matrix-#{task.id}"}
          task={task}
          sides={@experiment.sides}
          by={@by}
          path={path(@experiment)}
        />
      </div>
    </section>
    """
  end

  defp result(assigns) do
    counts = Studio.counts(assigns.experiment)
    [from, to] = Enum.map(assigns.experiment.sides, &counts[&1.key])

    assigns = assign(assigns, from: from, to: to, range: Studio.range(from, to))

    ~H"""
    <section
      id="studio-result"
      class="grid gap-4 rounded-obj border border-line bg-raised p-4 desk:grid-cols-2 desk:gap-8 desk:p-5"
    >
      <div class="grid content-start gap-1.5">
        <.verdict verdict={@experiment.verdict} />
        <p :if={@range} class="text-body text-ink">
          The new text passed {elem(@to, 0)} of {elem(@to, 1)}. Today's passed {elem(@from, 0)} of {elem(
            @from,
            1
          )}.
        </p>
        <p id="studio-hidden" class="text-body-sm text-ink-2">
          {Studio.hidden(@experiment.verdict, @range)}
        </p>
      </div>
      <dl class="grid content-start gap-x-4 gap-y-2 text-meta desk:border-l desk:border-line desk:pl-8">
        <div :for={{label, value} <- @experiment.facts} class="flex justify-between gap-4">
          <dt class="text-graphite">{label}</dt>
          <dd class="text-right text-ink">{value}</dd>
        </div>
      </dl>
    </section>
    """
  end

  # Only ends that are the run's own are failures. The rest ran again.
  defp endings(assigns) do
    rows =
      for side <- assigns.experiment.sides do
        runs = Enum.flat_map(assigns.experiment.tasks, &Studio.runs(&1, side.key))
        ended = &Enum.count(runs, fn run -> run.ending == &1 end)

        {side, ended.(:finished), ended.(:own), ended.(:forbidden),
         runs |> Enum.map(&Map.get(&1, :again, 0)) |> Enum.sum()}
      end

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <section class="mt-8">
      <h2 class="text-lead font-semibold text-ink">How runs ended</h2>
      <p class="mt-1 mb-3 max-w-(--o-measure) text-body-sm text-ink-2">
        A hang, a limit or a refusal counts as a failure. A used-up login, a restart or the network does not, and the run starts again.
      </p>
      <ul id="studio-endings" class="grid border-t border-line text-meta">
        <li
          :for={{side, finished, own, forbidden, again} <- @rows}
          class="grid grid-cols-2 gap-x-4 gap-y-2 border-b border-line py-3 desk:grid-cols-5"
        >
          <span class="max-desk:col-span-2"><.side_name side={side} /></span>
          <span><b class="font-semibold text-ink tabular-nums">{finished}</b> finished</span>
          <span><b class="font-semibold text-ink tabular-nums">{own}</b> hung or hit a limit</span>
          <span>
            <b class="font-semibold text-ink tabular-nums">{forbidden}</b> tried a forbidden act
          </span>
          <span><b class="font-semibold text-ink tabular-nums">{again}</b> ran again</span>
        </li>
      </ul>
    </section>
    """
  end

  defp pair(assigns) do
    [left, right] = assigns.runs

    assigns =
      assign(assigns,
        left: left,
        right: right,
        timed: Studio.timed?(left, right),
        last: length(Studio.runs(assigns.task, hd(assigns.sides).key))
      )

    ~H"""
    <.page id="studio-pair" width={:wide}>
      <.page_head
        crumbs={[
          crumb(),
          %{label: @experiment.title, path: path(@experiment)},
          %{label: @task.title, path: pair_path(assigns, %{})}
        ]}
        show_current_crumb={false}
        object_title
      />

      <div class="mb-4 flex items-center gap-3">
        <h2 class="text-lead font-semibold text-ink">Pair {@n}</h2>
        <span class="flex-1 text-meta text-graphite">of {@last}</span>
        <.icon_button
          :if={@n > 1}
          id="pair-before"
          icon="hero-chevron-left"
          label="Pair before"
          patch={pair_path(assigns, %{}, @n - 1)}
        />
        <.icon_button
          :if={@n < @last}
          id="pair-after"
          icon="hero-chevron-right"
          label="Next pair"
          patch={pair_path(assigns, %{}, @n + 1)}
        />
      </div>

      <div :if={length(@experiment.sides) == 2} class="mb-4">
        <.strip
          id="pair-strip"
          task={@task}
          sides={@sides}
          by={:score}
          path={path(@experiment)}
          current={@n}
        />
      </div>
      <div :if={length(@experiment.sides) > 2} class="mb-4 grid gap-3 desk:grid-cols-2">
        <.segmented
          :for={
            {side, name, other} <- [
              {hd(@sides), "left", List.last(@sides)},
              {List.last(@sides), "right", hd(@sides)}
            ]
          }
          id={"pair-#{name}"}
          label={"Program on the #{name}"}
          value={side.key}
          name="program"
          on_pick="program"
          phx-value-side={name}
          options={
            for s <- @experiment.sides,
                s.key != other.key,
                do: %{value: s.key, label: harness_text(s.harness), harness: s.harness}
          }
        />
      </div>

      <div class="grid gap-3 desk:grid-cols-2">
        <.run_head
          :for={{side, run} <- Enum.zip(@sides, @runs)}
          id={"run-#{side.key}"}
          side={side}
          run={run}
          timed={@timed}
        />
      </div>
      <p :if={!@timed} class="mt-2 text-meta text-graphite">
        They ran on two machines, so their times are left out.
      </p>

      <.segmented
        id="pair-view"
        label="View"
        value={@view}
        name="view"
        on_pick="view"
        options={@views}
        size="sm"
        wrap
        class="my-5 desk:w-fit"
      />

      <.timeline
        :if={@view == "timeline"}
        id="pair-timeline"
        left={@left}
        right={@right}
        timed={@timed}
        sides={@sides}
      />
      <.layers :if={@view == "text"} id="pair-text" layers={@experiment.layers} sides={@sides} />
      <.timeline
        :if={@view == "calls"}
        id="pair-calls"
        left={@left}
        right={@right}
        timed={@timed}
        sides={@sides}
        only={:call}
        detail
      />
      <div :if={@view == "files"} id="pair-files" class="grid gap-3 desk:grid-cols-2">
        <.files
          :for={
            {side, run, from} <- [
              {hd(@sides), @left, 0},
              {List.last(@sides), @right, length(@left.files)}
            ]
          }
          id={"files-#{side.key}"}
          side={side}
          files={run.files}
          from={from}
          open={open(run.files, from, @open)}
        />
      </div>
      <.judges
        :if={@view == "judges"}
        id="pair-judges"
        judges={@task.judges}
        sides={@sides}
      />
    </.page>
    """
  end

  # A path opens on both sides at once, so the same file reads beside itself.
  defp open(files, from, open),
    do: for({file, i} <- Enum.with_index(files, from), file.path in open, do: i)
end
