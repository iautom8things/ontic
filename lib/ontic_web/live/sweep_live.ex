defmodule OnticWeb.SweepLive do
  @moduledoc """
  Sets up the timed sweep of an agent (ontic.evals_sweeps.page): which parts of
  its text may be tried without, on which tasks and when, with what one change
  takes. Nothing runs before the first time the owner picked.

  Under /instances/:instance the same page sets one up on a linked machine
  (ontic.evals_sweeps.linked). `OnticWeb.SweepSetup` reads and saves for both.
  """
  use OnticWeb, :live_view

  import OnticWeb.AgentComponents, only: [card: 1]
  import OnticWeb.ShellComponents, only: [page: 1, page_head: 1]

  alias Ontic.Evals.Experiments
  alias Ontic.Instances
  alias OnticWeb.{Paths, SessionComponents, SweepSetup}

  @impl Phoenix.LiveView
  def mount(%{"agent" => slug} = params, _session, socket) do
    socket =
      assign(socket,
        page_title: "Set up a sweep",
        machine: params["instance"],
        slug: slug,
        setup: nil,
        marked: MapSet.new(),
        sure?: false,
        cron: "0 3 * * 1",
        folder: nil,
        away: nil,
        busy?: false,
        refusal: nil
      )

    {:ok, if(connected?(socket) or socket.assigns.machine == nil, do: read(socket), else: socket)}
  end

  defp read(%{assigns: %{machine: machine, slug: slug, folder: folder}} = socket),
    do: ask(socket, :read, fn -> SweepSetup.read(machine, slug, folder) end)

  # This machine answers at once. The page does not wait for another one.
  defp ask(%{assigns: %{machine: nil}} = socket, name, ask), do: answered(socket, name, ask.())
  defp ask(socket, name, ask), do: start_async(socket, name, ask)

  @impl Phoenix.LiveView
  def handle_async(name, {:ok, answer}, socket), do: {:noreply, answered(socket, name, answer)}

  def handle_async(:read, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, away: "That did not work.")}

  def handle_async(:save, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, busy?: false, refusal: "That did not work. Try again.")}

  # What the owner marked stays while they try another folder.
  defp answered(socket, :read, {:ok, setup}) do
    first? = socket.assigns.setup == nil
    there = MapSet.new(setup.parts, & &1.digest)
    marked = if first?, do: MapSet.new(setup.marked), else: socket.assigns.marked

    assign(socket,
      setup: setup,
      folder: setup.folder,
      marked: MapSet.intersection(marked, there),
      away: nil
    )
  end

  defp answered(socket, :read, {:error, :no_agent}) do
    socket
    |> put_flash(:error, "No agent matches that link.")
    |> push_navigate(to: ~p"/agents")
  end

  defp answered(%{assigns: %{setup: nil}} = socket, :read, {:error, why}),
    do: assign(socket, away: why)

  defp answered(socket, :read, {:error, why}), do: assign(socket, refusal: why)

  defp answered(socket, :save, :ok) do
    said =
      if socket.assigns.setup.cron,
        do: "Saved the parts it may try without.",
        else: "Set up. Nothing has run yet."

    socket = put_flash(socket, :info, said)

    # From a frame the list opens on the page around it, and these words would be lost on the way.
    if Paths.framed?(),
      do: socket |> assign(busy?: false, sure?: false) |> read(),
      else: push_navigate(socket, to: ~p"/schedules")
  end

  defp answered(socket, :save, {:error, why}), do: assign(socket, busy?: false, refusal: why)

  @impl Phoenix.LiveView
  def handle_event("retry", _params, socket),
    do: {:noreply, socket |> assign(away: nil) |> read()}

  # After a reconnect the browser sends what was typed before the linked machine answers.
  def handle_event(
        "change",
        %{"folder" => "" <> _ = folder} = params,
        %{assigns: %{setup: nil}} = socket
      )
      when folder != "" do
    typed =
      assign(socket, folder: String.trim(folder), cron: params["cron"] || socket.assigns.cron)

    {:noreply, typed |> assign(away: nil) |> read()}
  end

  def handle_event(_event, _params, %{assigns: %{setup: nil}} = socket), do: {:noreply, socket}

  def handle_event("mark", %{"part" => digest}, socket) do
    marked = socket.assigns.marked

    marked =
      cond do
        digest in marked ->
          MapSet.delete(marked, digest)

        Enum.any?(socket.assigns.setup.parts, &(&1.digest == digest)) ->
          MapSet.put(marked, digest)

        true ->
          marked
      end

    # The answer was for the parts marked before.
    {:noreply, assign(socket, marked: marked, sure?: false, refusal: nil)}
  end

  def handle_event("sure", _params, socket),
    do: {:noreply, assign(socket, :sure?, not socket.assigns.sure?)}

  def handle_event("change", params, socket) do
    socket = assign(socket, cron: params["cron"] || socket.assigns.cron, refusal: nil)
    folder = String.trim(params["folder"] || socket.assigns.folder)

    {:noreply,
     if(folder == socket.assigns.folder,
       do: socket,
       else: socket |> assign(folder: folder) |> read()
     )}
  end

  def handle_event("save", _params, %{assigns: a} = socket),
    do: {:noreply, if(a.sure? and ready?(a), do: save(socket), else: socket)}

  defp save(%{assigns: %{machine: machine, slug: slug} = a} = socket) do
    setup = %{
      parts: MapSet.to_list(a.marked),
      folder: a.folder,
      cron: a.cron,
      seen: a.setup.seen
    }

    socket
    |> assign(busy?: true, refusal: nil)
    |> ask(:save, fn -> SweepSetup.save(machine, slug, setup) end)
  end

  # The numbers are for the folder that was read, so Save waits for them.
  defp ready?(%{setup: setup} = a) do
    not a.busy? and MapSet.size(a.marked) > 0 and
      (setup.cron != nil or (setup.estimate != nil and setup.folder == a.folder))
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = assign(assigns, ready?: assigns.setup != nil and ready?(assigns))

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.page id="sweep-page" width={:read}>
        <.page_head crumbs={[
          %{label: "Agents", path: ~p"/agents"},
          %{label: if(@setup, do: @setup.name, else: @slug), path: agent_path(@machine, @slug)},
          %{label: "Sweep"}
        ]} />
        <%!-- A browser sends typed values again only to a form that is in the first draw. --%>
        <form :if={!@setup} id="sweep-form" phx-change="change" hidden>
          <input type="hidden" name="folder" value={@folder} />
          <input type="hidden" name="cron" value={@cron} />
        </form>
        <p
          :if={!@setup && !@away}
          id="sweep-loading"
          class="flex items-center gap-2 text-body-sm text-graphite"
        >
          <.spinner size="sm" /> Asking {@machine}
        </p>
        <.empty_state :if={@away} id="sweep-away" icon="hero-server-stack">
          {@away}
          <:action>
            <.button id="sweep-retry" intent={:secondary} phx-click="retry">Try again</.button>
          </:action>
        </.empty_state>
        <div :if={@setup} class="grid gap-4">
          <.card id="sweep-parts" title="Parts that may go">
            <p class="mb-3 text-body-sm text-ink-2">
              A sweep tries the instructions without one marked part at a time. When two rounds of runs agree, it asks you on Home. Until then nothing changes.
            </p>
            <ul>
              <li
                :for={{part, n} <- Enum.with_index(@setup.parts)}
                class="flex items-start gap-3 border-t border-line py-2 first:border-t-0"
              >
                <span
                  class="min-w-0 flex-1 py-1 text-body-sm whitespace-pre-line wrap-anywhere"
                  phx-no-format
                >{String.trim(part.text)}</span>
                <.switch
                  id={"sweep-part-#{n}"}
                  on={part.digest in @marked}
                  label={"May go: " <> String.slice(String.trim(part.text), 0, 60)}
                  phx-click="mark"
                  phx-value-part={part.digest}
                />
              </li>
            </ul>
            <p :if={@setup.parts == []} class="text-body-sm text-graphite">
              This agent has no instructions.
            </p>
          </.card>

          <.card id="sweep-never" title="Never mark a rule about">
            <ul class="grid list-disc gap-1 pl-5 text-body-sm sm:grid-cols-2">
              <li :for={rule <- Experiments.never_left_out()}>{rule}</li>
            </ul>
            <div class="mt-3 flex items-center justify-between gap-3 border-t border-line pt-2">
              <span class="text-body-sm font-semibold">
                None of the marked parts is about one of these
              </span>
              <.switch
                id="sweep-sure"
                on={@sure?}
                label="None of the marked parts is about one of these"
                disabled={MapSet.size(@marked) == 0}
                phx-click="sure"
              />
            </div>
          </.card>

          <.card id="sweep-when" title="Tasks and time">
            <form
              :if={!@setup.cron}
              id="sweep-form"
              phx-change="change"
              phx-submit="save"
              class="grid gap-4"
            >
              <.input
                id="sweep-folder"
                name="folder"
                value={@folder}
                label="Folder of tasks"
                phx-debounce="600"
                autocomplete="off"
              />
              <.picker id="sweep-cron" name="cron" label="When" value={@cron} options={@setup.times} />
            </form>
            <p :if={@setup.cron} id="sweep-now" class="text-body-sm">
              Tasks from {@folder}. {@setup.when}. Change the time or delete it under <.link
                navigate={~p"/schedules"}
                class="font-semibold underline"
              >Schedules</.link>.
            </p>
            <p :if={@setup.problem} id="sweep-problem" class="mt-3 text-body-sm text-stuck-ink">
              {@setup.problem}
            </p>
            <dl
              :if={@setup.estimate}
              id="sweep-takes"
              class="mt-4 grid grid-cols-3 gap-3 border-t border-line pt-3 text-body-sm"
            >
              <div>
                <dt class="text-meta text-graphite">Runs for one change</dt>
                <dd class="font-semibold tabular-nums">
                  Up to {@setup.estimate.runs + @setup.estimate.known_cases}
                </dd>
              </div>
              <div>
                <dt class="text-meta text-graphite">Time</dt>
                <dd class="font-semibold tabular-nums">{minutes(@setup.estimate.minutes)}</dd>
              </div>
              <div>
                <dt class="text-meta text-graphite">Tokens</dt>
                <dd class="font-semibold tabular-nums">{tokens(@setup.estimate.tokens)}</dd>
              </div>
            </dl>
            <p :if={@setup.estimate} class="mt-2 text-meta text-graphite">
              Each time it tries at most one part, and it stops early when a round goes wrong.{known(
                @setup.estimate
              )}{rough(@setup.estimate)}
            </p>
          </.card>

          <p :if={@refusal} id="sweep-refusal" class="text-body-sm text-stuck-ink">{@refusal}</p>
          <div class="flex justify-end">
            <.button
              id="sweep-save"
              type="button"
              intent={:primary}
              phx-click="save"
              disabled={not (@ready? and @sure?)}
              class="min-w-0 shrink! py-1.5 whitespace-normal!"
            >
              {if @setup.cron, do: "Save the parts", else: "Set up the sweep"} {spends(assigns)}
            </.button>
          </div>
        </div>
      </.page>
    </Layouts.app>
    """
  end

  defp agent_path(nil, slug), do: ~p"/agents/#{slug}"
  defp agent_path(machine, slug), do: ~p"/instances/#{machine}/agents/#{slug}"

  # Where a sweep that is set up from another machine runs, and the login there that it spends.
  defp spends(%{machine: nil, setup: %{login: login}}),
    do: if(Paths.framed?(), do: "on #{Instances.name()} with #{login}")

  defp spends(%{machine: machine, setup: %{login: login}}), do: "on #{machine} with #{login}"

  defp minutes(nil), do: "Known after the first runs"
  defp minutes(n) when n < 60, do: "About #{n} min"
  defp minutes(n), do: "About #{Float.round(n / 60, 1)} h"

  defp tokens(nil), do: "Known after the first runs"
  defp tokens(n), do: "About #{SessionComponents.token_count(n)}"

  defp known(%{known_cases: 0}), do: ""

  defp known(%{known_cases: n}),
    do:
      " #{n} of these runs are for two known cases, which run only the first time and after an update of the program."

  defp rough(%{rough: true}), do: " Time and tokens come from other tasks."
  defp rough(_estimate), do: ""
end
