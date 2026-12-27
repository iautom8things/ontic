defmodule OnticWeb.OwnWorkComponents do
  @moduledoc """
  What a program runs by itself, in a turn's Activity
  (ontic.web.threads.req.own_work): its background commands, monitors,
  timers and loops as rows, and what a tap on one of them or on a workflow
  shows. The rows read like the subagents' beside them.
  """
  use OnticWeb, :html

  alias Ontic.{Activity, Stamp}
  alias OnticWeb.{ShellComponents, ThreadComponents}

  @doc "The words for an item's state and the lamp that carries them."
  @spec state(map()) :: {String.t(), String.t()}
  def state(%{status: :running, kind: :timer}), do: {"quiet", "Set"}
  def state(%{status: :running, kind: :loop}), do: {"live", "On"}
  def state(%{status: :running}), do: {"live", "Running"}
  def state(%{status: :queued}), do: {"quiet", "Queued"}
  def state(%{status: :completed}), do: {"done", "Done"}
  def state(%{status: :failed}), do: {"stuck", "Failed"}
  def state(_stopped), do: {"quiet", "Stopped"}

  @doc "An item's name: its own words, else what it is."
  @spec title(map()) :: String.t()
  def title(%{name: name}) when is_binary(name) and name != "", do: name
  def title(%{command: command}) when is_binary(command), do: command
  def title(item), do: kind(item)

  @doc "What an item is, in words."
  @spec kind(map()) :: String.t()
  def kind(%{kind: :workflow}), do: "Workflow"
  def kind(%{kind: :command}), do: "Background command"
  def kind(%{kind: :monitor}), do: "Monitor"
  def kind(%{kind: :timer}), do: "Timer"
  def kind(%{kind: :loop}), do: "Loop"
  def kind(_subagent), do: "Subagent"

  @doc "Whether the page reads an item's output from the program's own file."
  @spec output?(map()) :: boolean()
  def output?(item), do: Map.get(item, :kind) in [:command, :monitor]

  @doc "The small facts of an item: what it is, its rule, its next time and its rounds."
  @spec facts(map()) :: [String.t()]
  def facts(item) do
    waits? = item.kind in [:timer, :loop]

    Enum.reject(
      [
        kind(item),
        item[:every],
        next(item) && "Next " <> Stamp.at(item.next_at),
        rounds(item[:rounds]),
        (not waits? and item.status != :running) && Activity.duration(item.duration_ms)
      ],
      &(&1 in [nil, false])
    )
  end

  # A time that has passed is no next one.
  defp next(%{status: :running, next_at: %DateTime{} = at}),
    do: if(DateTime.after?(at, DateTime.utc_now()), do: at)

  defp next(_item), do: nil

  defp rounds(n) when is_integer(n) and n > 0,
    do: "#{n} #{if n == 1, do: "round", else: "rounds"}"

  defp rounds(_none), do: nil

  attr :items, :list, required: true
  attr :href, :any, default: nil
  attr :id, :string, default: "evidence-job"

  @doc "The program's own background work, one row each."
  def section(assigns) do
    ~H"""
    <section :if={@items != []} id={@id <> "s"} class="grid min-w-0 gap-1">
      <h3 class="text-caption font-semibold text-graphite">
        In the background · {length(@items)}
      </h3>
      <ol class="grid min-w-0 border-t border-line">
        <li
          :for={item <- @items}
          id={@id <> "-" <> item.work_id}
          data-status={item.status}
          class="min-w-0 border-b border-line"
        >
          <.link
            :if={@href}
            id={@id <> "-" <> item.work_id <> "-open"}
            patch={@href.(item.work_id)}
            class="o-row-link -mx-2 flex min-w-0 items-center gap-2 rounded-md px-2 py-2 transition-colors duration-(--o-dur-fast) hover:bg-hover"
          >
            <.row item={item} id={@id} />
            <.icon name="hero-chevron-right-micro" class="size-3.5 shrink-0 text-icon" />
          </.link>
          <div :if={!@href} class="flex min-w-0 py-2"><.row item={item} id={@id} /></div>
        </li>
      </ol>
    </section>
    """
  end

  attr :item, :map, required: true
  attr :id, :string, required: true

  defp row(assigns) do
    {lamp, word} = state(assigns.item)
    assigns = assign(assigns, lamp: lamp, word: word)

    ~H"""
    <span class="grid min-w-0 flex-1 gap-0.5">
      <span class="flex min-w-0 items-center gap-2">
        <span class="min-w-0 flex-1 truncate text-body-sm font-semibold text-ink">
          {title(@item)}
        </span>
        <span class="flex shrink-0 items-center gap-2">
          <ShellComponents.lamp kind={@lamp} variant={:text}>{@word}</ShellComponents.lamp>
          <ThreadComponents.clock
            :if={@item.status == :running and @item.kind not in [:timer, :loop]}
            id={@id <> "-" <> @item.work_id <> "-clock"}
            since={@item.started_at}
            class="text-caption font-semibold text-live-ink"
          />
        </span>
      </span>
      <span class="text-caption text-graphite tabular-nums">{Enum.join(facts(@item), " · ")}</span>
    </span>
    """
  end

  attr :item, :map, required: true
  attr :drawer, :map, required: true
  attr :href, :any, default: nil, doc: "turns an agent's id into the link to its transcript"

  @doc "What a tap on the item shows."
  def body(%{item: %{kind: :workflow}} = assigns) do
    workflow = assigns.drawer[:workflow] || assigns.item.workflow
    assigns = assign(assigns, phases: phases(workflow), untold?: workflow[:untold?] == true)

    ~H"""
    <p :if={@item.summary} id="workflow-summary" class="text-body-sm text-ink wrap-anywhere">
      {@item.summary}
    </p>
    <p :if={@phases == [] and not @untold?} id="workflow-empty" class="text-graphite">
      {if @item.status == :running,
        do: "No agent has started yet.",
        else: "The program kept nothing of this workflow's agents."}
    </p>
    <p :if={@untold?} id="workflow-untold" class="text-graphite">
      The program does not tell Ontic this workflow's phases or its agents' answers.
    </p>
    <section
      :for={{phase, agents, i} <- @phases}
      id={"workflow-phase-#{i}"}
      class="grid min-w-0 gap-1"
    >
      <h3 class="text-caption font-semibold text-graphite">
        {phase || "Agents"}<span :if={agents != []}> · {length(agents)}</span>
      </h3>
      <p :if={agents == []} class="border-t border-line py-2 text-graphite">
        {if @item.status == :running, do: "Not started", else: "No agent ran"}
      </p>
      <ol :if={agents != []} class="grid min-w-0 border-t border-line">
        <li :for={agent <- agents} class="min-w-0 border-b border-line">
          <.agent agent={agent} href={@href && agent[:id] && @href.(agent.id)} />
        </li>
      </ol>
    </section>
    """
  end

  def body(assigns) do
    waits? = assigns.item.kind in [:timer, :loop]
    assigns = assign(assigns, waits?: waits?, output: assigns.drawer[:output])

    ~H"""
    <section :if={@item.command} id="job-command" class="grid min-w-0 gap-1.5">
      <h3 class="text-caption font-semibold text-graphite">Command</h3>
      <.text_block text={@item.command} />
    </section>
    <section :if={@waits? and @item.name} id="job-prompt" class="grid min-w-0 gap-1.5">
      <h3 class="text-caption font-semibold text-graphite">What it asks the agent</h3>
      <p class="text-body-sm whitespace-pre-wrap text-ink wrap-anywhere">{@item.name}</p>
    </section>
    <dl :if={@waits?} id="job-times" class="grid min-w-0 gap-1 tabular-nums">
      <.fact :if={@item.every} label="Runs">{@item.every}</.fact>
      <.fact :if={next(@item)} label="Next">
        {Stamp.stamp(@item.next_at)}
      </.fact>
      <.fact :if={@item.last_at} label="Last ran">{Stamp.stamp(@item.last_at)}</.fact>
      <.fact label="Set">{Stamp.stamp(@item.started_at)}</.fact>
    </dl>
    <p :if={@waits? and @item.status == :running} class="text-graphite">
      It belongs to the program, so it ends when this session ends.
    </p>
    <section :if={!@waits?} id="job-output" class="grid min-w-0 gap-1.5">
      <h3 class="text-caption font-semibold text-graphite">Output</h3>
      <p :if={@drawer.truncated?} class="text-caption text-graphite">Showing the end of it.</p>
      <.text_block :if={@output not in [nil, ""]} text={@output} />
      <p :if={@output in [nil, ""]} id="job-no-output" class="text-graphite">
        {if @output == "",
          do: "Nothing printed yet.",
          else: "The program does not show its output to Ontic."}
      </p>
    </section>
    <p :if={@item.summary} id="job-summary" class="text-ink wrap-anywhere">{@item.summary}</p>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <div class="flex min-w-0 gap-3">
      <dt class="w-20 shrink-0 text-graphite">{@label}</dt>
      <dd class="min-w-0 text-ink">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  attr :text, :string, required: true

  defp text_block(assigns) do
    ~H"""
    <pre class="max-h-64 overflow-y-auto rounded-md bg-well px-3 py-2 font-mono text-caption whitespace-pre-wrap text-ink wrap-anywhere">{@text}</pre>
    """
  end

  attr :agent, :map, required: true
  attr :href, :string, default: nil

  defp agent(assigns) do
    agent = assigns.agent
    {lamp, word} = state(agent)
    uses = agent[:tool_uses] || 0

    facts =
      Enum.reject(
        [
          agent[:model] && OnticWeb.Components.Marks.model_words(:claude, agent.model, nil),
          agent[:status] != :running && Activity.duration(agent[:duration_ms]),
          uses > 0 && "#{uses} #{if uses == 1, do: "tool", else: "tools"}"
        ],
        &(&1 in [nil, false, ""])
      )

    assigns = assign(assigns, lamp: lamp, word: word, facts: Enum.join(facts, " · "))

    ~H"""
    <details
      id={"workflow-agent-#{@agent.index}"}
      data-status={@agent[:status]}
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group/agent min-w-0"
    >
      <summary class="o-ghost -mx-2 flex min-h-(--o-hit) cursor-pointer list-none items-center gap-2 rounded-md px-2 py-2 hover:bg-hover [&::-webkit-details-marker]:hidden">
        <span class="grid min-w-0 flex-1 gap-0.5">
          <span class="flex min-w-0 items-center gap-2">
            <span class="min-w-0 flex-1 truncate text-body-sm font-semibold text-ink">
              {@agent[:name] || "Agent #{@agent.index}"}
            </span>
            <ShellComponents.lamp kind={@lamp} variant={:text}>{@word}</ShellComponents.lamp>
            <ThreadComponents.clock
              :if={@agent[:status] == :running and @agent[:started_at] != nil}
              id={"workflow-agent-#{@agent.index}-clock"}
              since={@agent.started_at}
              class="text-caption font-semibold text-live-ink"
            />
          </span>
          <span :if={@facts != ""} class="text-caption text-graphite tabular-nums">{@facts}</span>
        </span>
        <.icon
          name="hero-chevron-down-micro"
          class="size-3.5 shrink-0 text-icon group-open/agent:rotate-180"
        />
      </summary>
      <div class="grid min-w-0 gap-3 pt-1 pb-3">
        <section :if={@agent[:prompt]} class="grid min-w-0 gap-1">
          <h4 class="text-caption font-semibold text-graphite">Brief</h4>
          <p class="text-ink-2 wrap-anywhere">{@agent.prompt}</p>
        </section>
        <section
          :if={@agent[:status] == :running and @agent[:last_action] != nil}
          class="grid min-w-0 gap-1"
        >
          <h4 class="text-caption font-semibold text-graphite">Last step</h4>
          <p class="text-ink-2 wrap-anywhere">{@agent.last_action}</p>
        </section>
        <section :if={@agent[:answer]} class="grid min-w-0 gap-1">
          <h4 class="text-caption font-semibold text-graphite">Answer</h4>
          <p class="whitespace-pre-wrap text-ink wrap-anywhere">{@agent.answer}</p>
        </section>
        <div :if={@href}>
          <.button
            id={"workflow-agent-#{@agent.index}-transcript"}
            patch={@href}
            size="xs"
            intent={:secondary}
          >
            Open transcript
          </.button>
        </div>
      </div>
    </details>
    """
  end

  # Each phase with its agents, then the agents that belong to none.
  defp phases(nil), do: []

  defp phases(%{phases: phases, agents: agents}) do
    named = for phase <- phases, do: {phase, Enum.filter(agents, &(&1[:phase] == phase))}

    rest =
      agents
      |> Enum.reject(&(&1[:phase] in phases))
      |> Enum.chunk_by(& &1[:phase])
      |> Enum.map(&{hd(&1)[:phase], &1})

    for {{phase, agents}, i} <- Enum.with_index(named ++ rest), do: {phase, agents, i}
  end
end
