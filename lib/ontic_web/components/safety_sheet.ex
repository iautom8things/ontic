defmodule OnticWeb.SafetySheet do
  @moduledoc """
  The sheet that says what a preset changes before the owner sets it, and what did not take after
  (ontic.web.shell.req.safety_presets). `Ontic.Safety.Presets` makes the plan that it shows.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [names: 1]

  alias Ontic.Instances
  alias Ontic.Safety.Presets
  alias OnticWeb.SafetyWords

  @grants [:post, :routines, :domains, :programs]
  @numbers ~w(One Two Three Four Five Six Seven Eight Nine)

  attr :plan, :map, required: true, doc: "`Ontic.Safety.Presets.plan/1`"

  attr :step, :atom,
    required: true,
    values: [:ask, :changed, :left],
    doc: "to confirm, to confirm again since the list changed, and what did not take"

  def preset_sheet(assigns) do
    plan = assigns.plan

    assigns =
      assign(assigns,
        preset: SafetyWords.preset(plan.preset),
        machine: Instances.name(),
        changes: changes(plan),
        taken: taken(plan),
        left: if(assigns.step == :left, do: left(plan), else: [])
      )

    ~H"""
    <.sheet
      id="preset-sheet"
      desk={:dialog}
      close="close-preset"
      pad={false}
      role="dialog"
      aria-modal="true"
      aria-labelledby="preset-title"
      class="max-desk:max-h-11/12 desk:w-140!"
    >
      <div class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 pb-5 desk:px-5 desk:pt-5">
        <div class="grid min-w-0 grid-cols-1 gap-1.5">
          <h2 id="preset-title" class="min-w-0 text-lead font-semibold text-ink wrap-anywhere">
            {if @step == :left,
              do: "#{@machine} is not #{@preset} yet",
              else: "Set #{@machine} to #{@preset}?"}
          </h2>
          <p :if={@step == :changed} id="preset-changed" role="status" class="text-body-sm text-ink">
            Something changed while this was open. This is the list now.
          </p>
          <p id="preset-says" class="min-w-0 text-body-sm text-ink-2 wrap-anywhere">
            {if @step == :left, do: did_not(@left), else: says(@plan)}
          </p>
        </div>
        <%= if @step == :left do %>
          <.lines id="preset-left" title="Did not take" lines={@left} />
        <% else %>
          <.lines :if={@changes != []} id="preset-changes" title="This changes" lines={@changes} />
          <div :if={@taken != []} class="grid min-w-0 grid-cols-1 gap-2">
            <.lines id="preset-taken" title="Taken back" lines={@taken} />
            <p class="text-meta text-graphite">No preset gives these back. You do, one by one.</p>
          </div>
        <% end %>
      </div>

      <footer class="flex shrink-0 items-center justify-end gap-2 border-t border-line bg-raised px-4 pt-3 pb-safe-sheet max-desk:*:flex-1 desk:rounded-b-xl desk:px-5 desk:pb-3">
        <.button id="preset-close" type="button" intent={:tertiary} phx-click="close-preset">
          {if @step == :left, do: "Close", else: "Cancel"}
        </.button>
        <.button
          id="preset-set"
          type="button"
          intent={:primary}
          phx-click="set-preset"
          phx-disable-with="Setting"
        >
          {if @step == :left, do: "Try again", else: "Set to #{@preset}"}
        </.button>
      </footer>
    </.sheet>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :lines, :list, required: true, doc: "{what, how it ends}"

  defp lines(assigns) do
    ~H"""
    <section id={@id} aria-labelledby={@id <> "-title"} class="min-w-0">
      <h3 id={@id <> "-title"} class="text-meta font-semibold text-graphite">{@title}</h3>
      <ul class="min-w-0 divide-y divide-line">
        <li :for={{what, ends} <- @lines} class="flex min-w-0 justify-between gap-4 py-1.5 text-meta">
          <span class="min-w-0 text-ink wrap-anywhere">{what}</span>
          <span class="max-w-3/5 min-w-0 shrink-0 text-right text-graphite wrap-anywhere">
            {ends}
          </span>
        </li>
      </ul>
    </section>
    """
  end

  ## Before it is set

  defp says(plan) do
    runs? = plan.agents != [] or plan.work != []

    cond do
      Presets.nothing?(plan) ->
        "Every switch is as #{SafetyWords.preset(plan.preset)} has it. New agents follow it from now on."

      plan.preset == :open and runs? ->
        "Agents at work stop asking for most tools. Commands that wait for your yes may run."

      true ->
        [
          "This counts at once, unless a line says when.",
          runs? && "Agents at work ask from their next tool call on.",
          plan.manage != [] &&
            "You can no longer manage #{Instances.name()} from #{names(plan.manage)}."
        ]
        |> Enum.filter(& &1)
        |> Enum.join(" ")
    end
  end

  @doc "What becomes of each switch of the machine that changes."
  @spec changes(Presets.plan()) :: [{String.t(), String.t()}]
  def changes(%{agents: agents, work: work} = plan) do
    free? = plan.preset == :open
    will = if free?, do: "will run free", else: "will ask"
    codex? = plan.codex? and (agents != [] or work != [])

    Enum.concat([
      if(agents != [],
        do: [{SafetyWords.title(:free), "#{SafetyWords.many(length(agents), "agent")} #{will}"}],
        else: []
      ),
      if(work != [], do: [{works(free?), "#{length(work)} #{will}"}], else: []),
      if(codex?, do: [{"Codex", "from its next turn"}], else: []),
      for({switch, on?} <- plan.switches, do: {SafetyWords.title(switch), becomes(switch, on?)})
    ])
  end

  defp works(true), do: "Threads, workers and helpers that ask"
  defp works(false), do: "Threads, workers and helpers that run free"

  defp becomes(:setup_pages, false), do: "off, open ones close"
  defp becomes(:linked_facts, true), do: "on, also for those that wait"
  defp becomes(_switch, true), do: "on"
  defp becomes(_switch, false), do: "off"

  @doc "What the owner allowed and a preset takes back, with the names."
  @spec taken(Presets.plan()) :: [{String.t(), String.t()}]
  def taken(plan) do
    Enum.concat([
      list("Every right of a link", links(plan)),
      list("Keys of machines with no link", plan.strays),
      for(
        row <- [:shared | @grants],
        line <- list(SafetyWords.title(row), allowed(plan, row)),
        do: line
      ),
      if(plan.servers != [],
        do: [{SafetyWords.title(:servers), "#{users(plan)}, when a turn ends"}],
        else: []
      ),
      if(plan.yes?, do: [{"What you allowed for a session or thread", "all of it"}], else: [])
    ])
  end

  defp list(_what, []), do: []
  defp list(what, names), do: [{what, Enum.join(names, ", ")}]

  defp links(plan), do: plan.links |> Map.keys() |> Enum.sort()
  defp allowed(plan, row), do: for(one <- plan.allowed, row in one.rows, do: one.name)

  # Agents by name, and the rest by their number.
  defp users(%{servers: servers}) do
    all = for {:all, _name} <- servers, do: "the default for all"
    agents = for {{:agent, _id}, name} <- servers, do: name || "an agent"

    counts =
      for kind <- [:thread, :worker, :helper],
          n = Enum.count(servers, &match?({{^kind, _id}, _name}, &1)),
          n > 0,
          do: SafetyWords.many(n, kind)

    names(all ++ agents ++ counts)
  end

  ## After it

  defp did_not(left) do
    n = length(left)

    "Ontic set the switches and read them back. #{Enum.at(@numbers, n - 1, to_string(n))} did not take. " <>
      "The rest is set."
  end

  @doc "What did not take, one line each."
  @spec left(Presets.plan()) :: [{String.t(), String.t()}]
  def left(%{agents: agents, work: work} = plan) do
    free? = plan.preset == :open

    still = fn n ->
      if free?,
        do: "still #{if n == 1, do: "asks", else: "ask"}",
        else: "still #{if n == 1, do: "runs", else: "run"} free"
    end

    Enum.concat([
      if(plan.unread, do: [{"The list of linked machines", plan.unread}], else: []),
      for(name <- links(plan), do: {"Every right of #{name}", "still on"}),
      for(name <- plan.strays, do: {"The key of #{name}", "still here"}),
      if(agents != [],
        do: [
          {SafetyWords.title(:free),
           "#{SafetyWords.many(length(agents), "agent")} #{still.(length(agents))}"}
        ],
        else: []
      ),
      if(work != [],
        do: [{works(free?), "#{works_by_kind(work)} #{still.(length(work))}"}],
        else: []
      ),
      for(
        {switch, on?} <- plan.switches,
        do: {SafetyWords.title(switch), if(on?, do: "still off", else: "still on")}
      ),
      for(
        row <- [:shared | @grants],
        names = allowed(plan, row),
        names != [],
        do: {SafetyWords.title(row), "still on for #{Enum.join(names, ", ")}"}
      ),
      if(plan.servers != [],
        do: [{SafetyWords.title(:servers), "still on for #{users(plan)}"}],
        else: []
      ),
      if(plan.yes?, do: [{"What you allowed for a session or thread", "still counts"}], else: []),
      if(plan.unsaved?,
        do: [{"#{SafetyWords.preset(plan.preset)} as the preset", "not saved"}],
        else: []
      )
    ])
  end

  # An agent's own chat reads as a thread.
  defp works_by_kind(work) do
    counts =
      Enum.frequencies_by(work, fn {kind, _id} -> if kind == :chat, do: :thread, else: kind end)

    names(
      for kind <- [:thread, :worker, :helper], n = counts[kind], do: SafetyWords.many(n, kind)
    )
  end
end
