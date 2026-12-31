defmodule OnticWeb.ChiefRest do
  @moduledoc """
  One chief of staff for all machines, on the pages (ontic.agents.chief_rest): the sheet that
  asks before the one here rests, the card on its page that lists what paused with it, and the
  line in its chat. The rules are in `Ontic.Agents.Rest`.
  """
  use OnticWeb, :html

  import OnticWeb.AgentComponents, only: [card: 1]

  alias Ontic.Agents.Rest
  alias Ontic.CommandRoutines.Routine
  alias Ontic.Instances
  alias Ontic.Schedules.{Cadence, Schedule}

  @doc "What the sheet shows for `machine` of `Rest.machines/0`: what the chief here holds now."
  @spec ask(Ontic.Agents.Agent.t(), map()) :: map()
  def ask(agent, machine) do
    held = Rest.holds(agent)

    %{
      machine: machine.name,
      online?: machine.online?,
      work_only?:
        Ontic.Fleet.Served.only_domain(machine.name) == :work and
          :personal in Instances.local_domains(),
      here: Instances.name(),
      routines: held.schedules ++ held.commands,
      watches: held.watches,
      events: held.events,
      promises: held.promises,
      questions: held.questions,
      error: nil
    }
  end

  attr :agent, :map, required: true
  attr :ask, :map, required: true, doc: "`ask/2`"

  def rest_sheet(assigns) do
    ~H"""
    <.sheet
      id="chief-rest-sheet"
      width={:panel}
      desk={:drawer}
      close="close_chief_rest"
      detents={[:large]}
      pad={false}
      role="dialog"
      aria-labelledby="chief-rest-title"
    >
      <header class="flex shrink-0 items-center justify-between gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-3">
        <h2 id="chief-rest-title" class="text-lead font-semibold text-ink">
          Use the one on {@ask.machine}?
        </h2>
        <.icon_button
          id="chief-rest-close"
          icon="hero-x-mark-mini"
          label="Close"
          size="sm"
          phx-click="close_chief_rest"
        />
      </header>

      <div class="grid min-h-0 flex-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 pt-4 pb-6 text-body-sm text-ink-2">
        <.refusal :if={@ask.error} id="chief-rest-error">{@ask.error}</.refusal>
        <p id="chief-rest-what">
          Then the {@agent.name} on {@ask.here} rests. Its chat stays here to read, nothing is deleted, and one tap brings it back.
        </p>
        <p :if={not @ask.online?} id="chief-rest-offline">
          {@ask.machine} is out of reach now. Until it is back, you have no Chief of staff.
        </p>
        <p :if={@ask.work_only?} id="chief-rest-work-only">
          The link to {@ask.machine} carries work only. The Chief of staff there does not see personal projects on {@ask.here}.
        </p>

        <.part
          :if={@ask.routines != []}
          id="chief-rest-routines"
          title={counted(@ask.routines, "routine", "routines")}
          fate="Paused here, not moved. The text stays on this page, so you can set it up with the other one."
        >
          <li :for={routine <- @ask.routines} class="py-1.5">
            <span class="text-ink">{routine.name}</span>
            <span class="text-meta text-graphite">{cadence(routine)}</span>
          </li>
        </.part>
        <.part
          :if={@ask.watches != []}
          id="chief-rest-watches"
          title={counted(@ask.watches, "watch", "watches")}
          fate="Paused. A timer that falls due meanwhile runs when you bring this one back."
        >
          <li :for={watch <- @ask.watches} class="py-1.5 text-ink">{watch.label}</li>
        </.part>
        <.part
          :if={@ask.events != []}
          id="chief-rest-events"
          title={counted(@ask.events, "subscription", "subscriptions")}
          fate="Paused. What happens there meanwhile is not told later."
        >
          <li :for={event <- @ask.events} class="py-1.5 text-ink">{provider(event)}</li>
        </.part>
        <.part
          :if={@ask.promises != []}
          id="chief-rest-promises"
          title={counted(@ask.promises, "open promise", "open promises")}
          fate="Still open, but nobody works on it until you bring this one back."
        >
          <li :for={promise <- @ask.promises} class="py-1.5 text-ink">{promise.summary}</li>
        </.part>
        <section :if={@ask.questions > 0} id="chief-rest-questions">
          <h3 class="font-semibold text-ink">
            {if @ask.questions == 1,
              do: "1 question waits for you",
              else: "#{@ask.questions} questions wait for you"}
          </h3>
          <p>
            The cards stay on Home. Your answer is saved, and this Chief of staff reads it when you bring it back.
          </p>
        </section>
        <p :if={empty?(@ask)} id="chief-rest-nothing">
          It has no active routines or watches, no open promises and no questions for you.
        </p>
      </div>

      <footer class="flex shrink-0 items-center justify-end gap-2 border-t border-line bg-raised px-4 pt-3 pb-safe-sheet desk:rounded-b-xl desk:pb-3">
        <.button id="chief-rest-cancel" type="button" intent={:tertiary} phx-click="close_chief_rest">
          Cancel
        </.button>
        <.button
          id="chief-rest-confirm"
          type="button"
          intent={:primary}
          phx-click="rest_chief"
          phx-disable-with="Switching"
        >
          Use that one
        </.button>
      </footer>
    </.sheet>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :fate, :string, required: true
  slot :inner_block, required: true

  defp part(assigns) do
    ~H"""
    <section id={@id}>
      <h3 class="font-semibold text-ink">{@title}</h3>
      <p>{@fate}</p>
      <ul class="mt-1 divide-y divide-line">{render_slot(@inner_block)}</ul>
    </section>
    """
  end

  attr :agent, :map, required: true
  attr :paused, :map, required: true, doc: "`Rest.paused/1`"
  attr :gone?, :boolean, default: false, doc: "the other machine says it has no chief now"

  @doc "On the page of a chief that rests: which one is used, what paused, and the way back."
  def resting_card(assigns) do
    assigns =
      assign(assigns,
        machine: Rest.machine(assigns.agent),
        routines: assigns.paused.schedules ++ assigns.paused.commands,
        others: length(assigns.paused.watches) + length(assigns.paused.events)
      )

    ~H"""
    <.card id="chief-rests" title={"You use the one on #{@machine}"} class="mb-4">
      <:aside>
        <.button
          id="bring-back"
          type="button"
          intent={:recovery}
          size="sm"
          phx-click="unarchive_agent"
        >
          Bring this one back
        </.button>
      </:aside>
      <p class="text-body-sm text-ink-2">
        This one rests. Bring it back, and what paused with it goes on.
      </p>
      <p :if={@gone?} id="chief-rests-alone" class="mt-2 text-body-sm text-ink">
        {@machine} has no Chief of staff at work now, so you have none.
      </p>
      <ul :if={@routines != []} id="chief-paused-routines" class="mt-3 divide-y divide-line">
        <li
          :for={routine <- @routines}
          id={"chief-paused-" <> routine.id}
          class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 py-2.5"
        >
          <span class="min-w-0 flex-1 basis-48">
            <span class="block text-body-sm font-semibold text-ink">{routine.name}</span>
            <span class="block text-meta text-graphite">{cadence(routine)}</span>
          </span>
          <span class="flex items-center gap-1">
            <.button intent={:tertiary} size="sm" navigate={path(routine)}>Open</.button>
            <.button type="button" intent={:tertiary} size="sm" data-copy={text(routine)}>
              <span data-copy-label>Copy text</span>
            </.button>
          </span>
        </li>
      </ul>
      <p :if={@others > 0} id="chief-paused-others" class="mt-2 text-meta text-graphite">
        {if @others == 1, do: "1 watch is paused too.", else: "#{@others} watches are paused too."}
      </p>
    </.card>
    """
  end

  attr :name, :string, required: true
  attr :machine, :string, required: true, doc: "the one whose chief is used in its place"
  attr :href, :string, default: nil, doc: "its page, where it can be brought back"

  @doc "What stands in place of the message field in a chat of a chief that rests."
  def resting_line(assigns) do
    ~H"""
    <div
      id="chief-resting-line"
      data-band="bottom"
      class="sticky bottom-0 layer-sticky bg-canvas px-3 pt-2 pb-safe desk:px-6 desk:pb-4"
    >
      <p class="mx-auto mb-2 flex max-w-(--o-layout-column) flex-wrap items-center gap-x-3 gap-y-2 rounded-obj border border-line bg-tray px-4 py-2.5 text-body-sm text-ink-2">
        <span class="min-w-0 flex-1 basis-56">
          This one rests. You use the {@name} on {@machine}. An answer you give here is read when you bring this one back.
        </span>
        <.button :if={@href} intent={:secondary} size="sm" navigate={@href}>
          Open its page
        </.button>
      </p>
    </div>
    """
  end

  defp counted([_one], one, _many), do: "1 #{one}"
  defp counted(list, _one, many), do: "#{length(list)} #{many}"

  defp empty?(ask),
    do: ask.routines ++ ask.watches ++ ask.events ++ ask.promises == [] and ask.questions == 0

  defp cadence(%Schedule{cron: cron}), do: Cadence.phrase(cron)
  defp cadence(%Routine{} = routine), do: Routine.cadence(routine)

  defp path(%Schedule{}), do: "/schedules"
  defp path(%Routine{} = routine), do: Routine.path(routine)

  defp text(%Schedule{prompt: prompt}), do: prompt
  defp text(%Routine{script: script}), do: script

  defp provider(%{source: %{provider: provider}}), do: String.capitalize(provider)
end
