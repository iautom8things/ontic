defmodule OnticWeb.NewProjectLive do
  @moduledoc """
  The wizard at /projects/new (ontic.web.project.req.new_project): where the project lives, what it is
  called, and who runs it on which machines. `Wizard` holds what the owner picked, `Folders` reads
  folders, `Places` asks the linked machines and `Launch` makes the project.

  /projects/:slug/edit keeps its one form on `OnticWeb.ProjectLive`.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page: 1, page_head: 1]

  alias Ontic.{Instances, Repos}
  alias OnticWeb.NewProjectLive.{FolderPicker, Folders, Launch, Places, Steps, Wizard}
  alias OnticWeb.ProjectLive.Form

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    socket =
      assign(socket,
        wizard: Wizard.new(Instances.name()),
        places: Places.new(),
        agents: Form.leads(nil),
        parents: for(p <- Form.parents(nil), do: {p.name, p.id}),
        picker: nil,
        run: nil,
        error: nil
      )

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, "repos:catalog")
      Repos.ensure_fresh(30_000)
      {:ok, read_repos(socket)}
    else
      {:ok, socket}
    end
  end

  defp read_repos(socket), do: start_async(socket, :repos, &Folders.detected/0)

  ## Events

  # Nothing changes once the project is being made.
  @impl Phoenix.LiveView
  def handle_event(_event, _params, %{assigns: %{run: %{}}} = socket), do: {:noreply, socket}

  def handle_event("change", params, socket), do: {:noreply, typed(socket, params)}

  def handle_event("next", params, socket) do
    socket = typed(socket, params)
    %{wizard: %{step: step} = wizard, places: places} = socket.assigns

    cond do
      Steps.blocked(wizard, places) -> {:noreply, socket}
      step < 3 -> {:noreply, update(socket, :wizard, &Wizard.go(&1, step + 1))}
      true -> {:noreply, Launch.start(socket)}
    end
  end

  # Enter in the filter.
  def handle_event("first-match", %{"q" => q}, socket) do
    socket = typed(socket, %{"q" => q})

    case Enum.find(Wizard.rows(socket.assigns.wizard), &(not &1.entry.already_in_ontic?)) do
      nil -> {:noreply, socket}
      first -> {:noreply, change(socket, &Wizard.put(&1, picked: first, q: ""))}
    end
  end

  def handle_event("step", %{"to" => to}, socket) do
    case Integer.parse(to) do
      {step, ""} -> {:noreply, update(socket, :wizard, &Wizard.go(&1, step))}
      _no_step -> {:noreply, socket}
    end
  end

  def handle_event("toggle", %{"what" => what}, socket) do
    case what do
      "git" -> {:noreply, change(socket, &Wizard.put(&1, git?: not &1.git?))}
      "bw" -> {:noreply, change(socket, &Wizard.put(&1, bw?: not &1.bw?))}
      "address" -> {:noreply, change(socket, &Wizard.put(&1, address?: not &1.address?))}
      "all" -> {:noreply, change(socket, &Wizard.put(&1, all?: true))}
      _unknown -> {:noreply, socket}
    end
  end

  def handle_event("kind", %{"kind" => kind}, socket),
    do: {:noreply, change(socket, &Wizard.kind(&1, kind))}

  def handle_event("tick", %{"machine" => machine}, socket) do
    %{wizard: wizard, places: places} = socket.assigns
    on? = Places.on?(wizard, places, machine)
    {:noreply, update(socket, :wizard, &%{&1 | ticks: Map.put(&1.ticks, machine, not on?)})}
  end

  def handle_event("browse", %{"for" => use}, socket) when use in ~w(source parent) do
    use = String.to_existing_atom(use)
    wizard = socket.assigns.wizard
    picker = %{use: use, at: if(use == :parent, do: wizard.parent, else: wizard.picked)}
    {:noreply, assign(socket, picker: picker)}
  end

  defp typed(socket, params) do
    before = socket.assigns.wizard.q
    socket = change(socket, &Wizard.typed(&1, params, List.wrap(params["_target"])))
    q = socket.assigns.wizard.q

    if q != before and Wizard.path?(q) do
      here = socket.assigns.wizard.here

      socket
      |> update(:wizard, &%{&1 | typed: :reading})
      |> start_async(:typed_path, fn -> {q, Folders.list(here, q)} end)
    else
      socket
    end
  end

  defp change(socket, fun), do: socket |> update(:wizard, fun) |> Places.draft()

  ## Answers

  @impl Phoenix.LiveView
  def handle_async(:repos, {:ok, %{repos: repos, parent: parent}}, socket) do
    {:noreply,
     change(socket, fn wizard ->
       Wizard.put(wizard, repos: repos, parent: wizard.parent || parent)
     end)}
  end

  def handle_async(:repos, {:exit, _reason}, socket),
    do: {:noreply, change(socket, &Wizard.put(&1, repos: &1.repos || []))}

  def handle_async(:typed_path, result, socket) do
    wizard = socket.assigns.wizard

    found =
      case result do
        {:ok, {q, {:ok, %{folder: folder, crumbs: crumbs}}}} when q == wizard.q ->
          case Folders.refusal(:source, wizard.here, folder, length(crumbs) == 1) do
            nil -> %{machine: wizard.here, entry: folder}
            why -> %{error: why}
          end

        {:ok, {q, {:error, why}}} when q == wizard.q ->
          %{error: why}

        _older_or_failed ->
          wizard.typed
      end

    {:noreply, update(socket, :wizard, &%{&1 | typed: found})}
  end

  def handle_async({:place, machine}, result, socket),
    do: {:noreply, Places.answered(socket, machine, result)}

  def handle_async(:make_folder, result, socket),
    do: {:noreply, socket |> Launch.folder_made(result)}

  def handle_async({:start_pm, host}, result, socket),
    do: {:noreply, Launch.pm_started(socket, host, result)}

  def handle_async({:set_up, machine}, result, socket),
    do: {:noreply, Launch.set_up_there(socket, machine, result)}

  @impl Phoenix.LiveView
  def handle_info({:ask_places, key}, socket), do: {:noreply, Places.ask(socket, key)}

  def handle_info({:folder_picked, use, pick, names}, socket) do
    {:noreply, socket |> assign(picker: nil) |> change(&Wizard.pick(&1, use, pick, names))}
  end

  def handle_info(:folder_picker_closed, socket), do: {:noreply, assign(socket, picker: nil)}

  def handle_info(:fleet_refreshed, %{assigns: %{run: nil}} = socket),
    do: {:noreply, Places.refresh(socket)}

  # The catalog read the folders again.
  def handle_info({:repos_catalog_updated, _count}, %{assigns: %{run: nil}} = socket),
    do: {:noreply, read_repos(socket)}

  def handle_info(_other, socket), do: {:noreply, socket}

  ## The page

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
      dock={:save_bar}
    >
      <.page
        id="new-project-page"
        width={:work}
        flush
        class="max-desk:pb-24 panel:flex panel:h-full panel:flex-col panel:pb-5"
      >
        <.page_head crumbs={@crumbs} title="New project" />
        <div
          id="wizard"
          phx-hook=".Wizard"
          data-step={@wizard.step}
          class="flex flex-col gap-5 panel:min-h-0 panel:flex-1 panel:flex-row panel:items-start"
        >
          <form
            id="wizard-form"
            phx-change="change"
            phx-submit="next"
            class="flex min-w-0 flex-col rounded-xl border border-line bg-raised shadow-hairline max-desk:-mx-4 max-desk:rounded-none max-desk:border-0 max-desk:bg-transparent max-desk:shadow-none panel:h-full panel:max-h-200 panel:flex-1"
          >
            <Steps.stepper wizard={@wizard} run={@run} />
            <div
              id={"wizard-body-#{if(@run, do: "run", else: @wizard.step)}"}
              class="flex min-w-0 flex-col gap-3.5 px-4 py-4.5 desk:px-5 panel:min-h-0 panel:flex-1 panel:overflow-y-auto panel:overscroll-contain"
            >
              <.refusal :if={@error} id="wizard-error">{@error}</.refusal>
              <%= cond do %>
                <% @run -> %>
                  <Steps.run run={@run} name={@wizard.fields["name"]} />
                <% @wizard.step == 1 -> %>
                  <Steps.source wizard={@wizard} places={@places} />
                <% @wizard.step == 2 -> %>
                  <Steps.identity wizard={@wizard} parents={@parents} />
                <% true -> %>
                  <Steps.team wizard={@wizard} places={@places} agents={@agents} />
              <% end %>
            </div>
            <Steps.footer wizard={@wizard} places={@places} run={@run} />
          </form>
          <Steps.summary wizard={@wizard} places={@places} agents={@agents} />
        </div>
      </.page>
      <:overlays>
        <.live_component
          :if={@picker}
          module={FolderPicker}
          id="folder-picker"
          use={@picker.use}
          at={@picker.at}
        />
      </:overlays>
    </Layouts.app>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Wizard">
      // Cmd or Ctrl and Enter go on from any field, and choose the folder while the picker is open.
      // Enter in the filter picks its first match.
      export default {
        mounted() {
          this.step = this.el.dataset.step
          this.keys = e => {
            if (e.key !== "Enter" || e.isComposing || e.repeat) return
            const filter = e.target.id === "wizard-filter" && e.target.value.trim()
            if (e.metaKey || e.ctrlKey) {
              const picker = document.getElementById("folder-sheet")
              document.getElementById(picker ? "folder-choose" : "wizard-next")?.click()
            } else if (filter) this.pushEvent("first-match", {q: filter})
            else return
            e.preventDefault()
          }
          window.addEventListener("keydown", this.keys)
        },
        // A new step starts at its top, and on a desk in its first field.
        updated() {
          if (this.step === this.el.dataset.step) return
          this.step = this.el.dataset.step
          document.getElementById("main")?.scrollTo(0, 0)
          if (window.matchMedia("(pointer: fine)").matches)
            this.el.querySelector("[data-first]")?.focus({preventScroll: true})
        },
        destroyed() { window.removeEventListener("keydown", this.keys) },
      }
    </script>
    """
  end
end
