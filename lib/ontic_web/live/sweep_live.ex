defmodule OnticWeb.SweepLive do
  @moduledoc """
  Sets up the timed sweep of an agent (ontic.evals_sweeps.page): which parts of
  its text may be tried without, on which tasks and when, with what one change
  takes. Nothing runs before the first time the owner picked.
  """
  use OnticWeb, :live_view

  import OnticWeb.AgentComponents, only: [card: 1]
  import OnticWeb.ShellComponents, only: [page: 1, page_head: 1]

  alias Ontic.{Agents, Repo, Schedules}
  alias Ontic.Evals.{Experiments, Suite, Sweeps}
  alias OnticWeb.SessionComponents

  @times [{"0 3 * * 1", "Every Monday at "}, {"0 3 * * *", "Every day at "}]

  @impl Phoenix.LiveView
  def mount(%{"agent" => slug}, _session, socket) do
    case Agents.get(slug) do
      %{kind: :chat} = agent ->
        {:ok, load(socket, agent)}

      _none ->
        {:ok,
         socket
         |> put_flash(:error, "No agent matches that link.")
         |> push_navigate(to: ~p"/agents")}
    end
  end

  defp load(socket, agent) do
    version = Agents.current_version(agent)
    sweep = Sweeps.of_agent(agent.id)
    parts = Sweeps.parts(version.instructions)
    there = MapSet.new(parts, & &1.digest)
    folder = if sweep, do: sweep.suite.folder, else: last_folder()

    socket
    |> assign(
      page_title: "Set up a sweep",
      agent: agent,
      parts: Enum.uniq_by(parts, & &1.digest),
      sweep: sweep,
      routine: sweep && Schedules.get(sweep.schedule_id),
      marked: MapSet.intersection(MapSet.new((sweep && sweep.parts) || []), there),
      sure?: false,
      cron: "0 3 * * 1",
      times:
        for(
          {value, label} <- @times,
          do: %{value: value, label: label <> Ontic.Stamp.wall("03:00")}
        ),
      refusal: nil
    )
    |> read(folder)
  end

  defp last_folder do
    import Ecto.Query, only: [from: 2]
    Repo.one(from s in Suite, order_by: [desc: s.inserted_at], limit: 1, select: s.folder) || ""
  end

  # What the folder holds and what one change takes there.
  defp read(socket, folder) do
    result =
      with true <- folder != "" || :empty,
           {:ok, suite} <- Experiments.suite(folder),
           :ok <- Sweeps.complete(suite) do
        {:ok, Sweeps.estimate(socket.assigns.agent, suite)}
      end

    {estimate, problem} =
      case result do
        {:ok, estimate} -> {estimate, nil}
        {:error, reason} -> {nil, Sweeps.why(reason)}
        :empty -> {nil, nil}
      end

    assign(socket, folder: folder, estimate: estimate, problem: problem)
  end

  @impl Phoenix.LiveView
  def handle_event("mark", %{"part" => digest}, socket) do
    marked = socket.assigns.marked

    marked =
      cond do
        digest in marked -> MapSet.delete(marked, digest)
        Enum.any?(socket.assigns.parts, &(&1.digest == digest)) -> MapSet.put(marked, digest)
        true -> marked
      end

    # The answer was for the parts marked before.
    {:noreply, assign(socket, marked: marked, sure?: false, refusal: nil)}
  end

  def handle_event("sure", _params, socket),
    do: {:noreply, assign(socket, :sure?, not socket.assigns.sure?)}

  def handle_event("change", params, socket) do
    socket = assign(socket, cron: params["cron"] || socket.assigns.cron, refusal: nil)
    folder = String.trim(params["folder"] || socket.assigns.folder)
    {:noreply, if(folder == socket.assigns.folder, do: socket, else: read(socket, folder))}
  end

  def handle_event("save", _params, %{assigns: a} = socket) do
    if a.sure? and ready?(a), do: save(socket), else: {:noreply, socket}
  end

  defp save(%{assigns: %{sweep: %{} = sweep} = a} = socket) do
    {:ok, _} = Sweeps.mark(sweep, MapSet.to_list(a.marked))

    {:noreply,
     socket
     |> put_flash(:info, "Saved the parts it may try without.")
     |> push_navigate(to: ~p"/schedules")}
  end

  defp save(%{assigns: a} = socket) do
    setup = %{
      name: "Sweep of #{a.agent.name}",
      agent_id: a.agent.id,
      folder: a.folder,
      parts: MapSet.to_list(a.marked),
      cron: a.cron
    }

    case Sweeps.create(setup) do
      {:ok, _sweep} ->
        {:noreply,
         socket
         |> put_flash(:info, "Set up. Nothing has run yet.")
         |> push_navigate(to: ~p"/schedules")}

      {:error, reason} ->
        {:noreply, assign(socket, :refusal, refused(reason))}
    end
  end

  defp refused({:refused, words}), do: words
  defp refused(reason), do: Sweeps.why(reason)

  defp ready?(a), do: MapSet.size(a.marked) > 0 and (a.sweep != nil or a.estimate != nil)

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = assign(assigns, ready?: ready?(assigns))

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
          %{label: @agent.name, path: ~p"/agents/#{@agent.slug}"},
          %{label: "Sweep"}
        ]} />
        <div class="grid gap-4">
          <.card id="sweep-parts" title="Parts that may go">
            <p class="mb-3 text-body-sm text-ink-2">
              A sweep tries the instructions without one marked part at a time. When two rounds of runs agree, it asks you on Home. Until then nothing changes.
            </p>
            <ul>
              <li
                :for={{part, n} <- Enum.with_index(@parts)}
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
            <p :if={@parts == []} class="text-body-sm text-graphite">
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
              :if={!@sweep}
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
              <.picker id="sweep-cron" name="cron" label="When" value={@cron} options={@times} />
            </form>
            <p :if={@sweep} id="sweep-now" class="text-body-sm">
              Tasks from {@folder}. {Schedules.Cadence.phrase(@routine.cron)}. Change the time or delete it under <.link
                navigate={~p"/schedules"}
                class="font-semibold underline"
              >Schedules</.link>.
            </p>
            <p :if={@problem} id="sweep-problem" class="mt-3 text-body-sm text-stuck-ink">
              {@problem}
            </p>
            <dl
              :if={@estimate}
              id="sweep-takes"
              class="mt-4 grid grid-cols-3 gap-3 border-t border-line pt-3 text-body-sm"
            >
              <div>
                <dt class="text-meta text-graphite">Runs for one change</dt>
                <dd class="font-semibold tabular-nums">
                  Up to {@estimate.runs + @estimate.known_cases}
                </dd>
              </div>
              <div>
                <dt class="text-meta text-graphite">Time</dt>
                <dd class="font-semibold tabular-nums">{minutes(@estimate.minutes)}</dd>
              </div>
              <div>
                <dt class="text-meta text-graphite">Tokens</dt>
                <dd class="font-semibold tabular-nums">{tokens(@estimate.tokens)}</dd>
              </div>
            </dl>
            <p :if={@estimate} class="mt-2 text-meta text-graphite">
              Each time it tries at most one part, and it stops early when a round goes wrong.{known(
                @estimate
              )}{rough(@estimate)}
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
            >
              {if @sweep, do: "Save the parts", else: "Set up the sweep"}
            </.button>
          </div>
        </div>
      </.page>
    </Layouts.app>
    """
  end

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
