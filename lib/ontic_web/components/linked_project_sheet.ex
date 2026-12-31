defmodule OnticWeb.Components.LinkedProjectSheet do
  @moduledoc """
  Edit project for a project on a linked machine (ontic.web.project.req.linked_edit): the fields
  of the form here (`OnticWeb.ProjectLive.Fields`), read from that machine as the sheet opens and
  saved there.

  It sends the page `{:linked_project_edit, :closed}`, `{:linked_project_edit, {:saved, slug}}`,
  and `{:linked_project_edit, :refused}` when that machine said no. What was typed stays then. A
  close with an edit that is not saved asks first.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.Marks, only: [instance_tag: 1]

  alias OnticWeb.LinkedProjectEdit
  alias OnticWeb.ProjectLive.{Fields, Form}

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok, assign(socket, found: nil, busy: nil, leaving?: false, stale: nil, error: nil)}
  end

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    opened? = socket.assigns[:slug] != nil
    socket = assign(socket, assigns)
    {:ok, if(opened?, do: socket, else: load(socket))}
  end

  defp load(%{assigns: %{instance: instance, slug: slug}} = socket) do
    socket
    |> assign(busy: :load, error: nil)
    |> start_async(:load, fn -> LinkedProjectEdit.read(instance, slug) end)
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", %{"project" => params}, socket),
    do: {:noreply, change(socket, params)}

  def handle_event("save", %{"project" => params}, %{assigns: %{busy: nil, stale: nil}} = socket) do
    socket = change(socket, params)
    {:noreply, if(socket.assigns.ready?, do: save(socket), else: socket)}
  end

  def handle_event("reload", _params, %{assigns: %{busy: nil, stale: nil}} = socket),
    do: {:noreply, load(socket)}

  def handle_event("reload", _params, %{assigns: %{busy: nil, stale: found}} = socket),
    do: {:noreply, show(socket, found)}

  def handle_event("stay", _params, socket), do: {:noreply, assign(socket, leaving?: false)}
  def handle_event("discard", _params, socket), do: {:noreply, tell(socket, :closed)}

  def handle_event("close", _params, %{assigns: %{found: %{}, leaving?: false}} = socket) do
    if socket.assigns.dirty?,
      do: {:noreply, assign(socket, leaving?: true)},
      else: {:noreply, tell(socket, :closed)}
  end

  def handle_event("close", _params, socket), do: {:noreply, tell(socket, :closed)}
  def handle_event(_busy, _params, socket), do: {:noreply, socket}

  defp tell(socket, what) do
    send(self(), {:linked_project_edit, what})
    socket
  end

  defp save(%{assigns: %{instance: instance, slug: slug, found: found} = assigns} = socket) do
    changeset = assigns.form.source

    socket
    |> assign(busy: :save, error: nil, leaving?: false)
    |> start_async(:save, fn ->
      LinkedProjectEdit.save(instance, slug, found.project, changeset)
    end)
  end

  defp change(%{assigns: %{found: nil}} = socket, _params), do: socket

  # A browser sends a field's line breaks as CRLF.
  defp change(%{assigns: %{found: %{project: project}}} = socket, params) do
    params =
      Map.new(params, fn
        {key, "" <> _ = text} -> {key, String.replace(text, "\r\n", "\n")}
        other -> other
      end)

    put(socket, Form.changeset(project, params))
  end

  defp show(socket, found) do
    socket
    |> assign(found: found, busy: nil, stale: nil, error: nil, leaving?: false)
    |> put(Form.changeset(found.project, %{}))
  end

  # Only that machine knows which repo stands in a folder there.
  defp put(%{assigns: %{found: %{project: project}}} = socket, changeset) do
    assign(socket,
      form: to_form(changeset, as: :project),
      dirty?: Form.changes(project, changeset) != %{},
      ready?: Form.ready?(project, changeset, nil),
      leaving?: false
    )
  end

  @impl Phoenix.LiveComponent
  def handle_async(:load, {:ok, {:ok, found}}, socket), do: {:noreply, show(socket, found)}

  def handle_async(:save, {:ok, {:ok, %{stale: []} = found}}, socket),
    do: {:noreply, tell(socket, {:saved, found.project.slug})}

  def handle_async(:save, {:ok, {:ok, found}}, socket),
    do: {:noreply, assign(socket, busy: nil, stale: found)}

  def handle_async(_name, {:ok, {:error, words}}, socket),
    do: {:noreply, socket |> assign(busy: nil, error: words) |> tell(:refused)}

  def handle_async(_name, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, busy: nil, error: "Ontic could not do that. Try again.")}

  defp names([one]), do: one
  defp names(many), do: Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)

  attr :id, :string, required: true
  attr :instance, :string, required: true
  attr :slug, :string, required: true
  attr :name, :string, required: true

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        id="edit-project-sheet"
        width={:panel}
        desk={:dialog}
        detents={[:large]}
        pad={false}
        role="dialog"
        aria-labelledby="edit-project-title"
        back={@found != nil and @dirty? and not @leaving?}
        close={JS.push("close", target: @myself)}
      >
        <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 py-3">
          <div class="min-w-0 flex-1">
            <h2
              id="edit-project-title"
              class="truncate text-body leading-body-sm font-semibold text-ink"
            >
              Edit {@name}
            </h2>
            <p class="flex min-w-0 items-center gap-1.5 text-meta text-graphite">
              <.instance_tag name={@instance} class="min-w-0" />
            </p>
          </div>
          <.icon_button
            id="edit-project-close"
            icon="hero-x-mark"
            label="Close"
            phx-click="close"
            phx-target={@myself}
            class="-mr-2"
          />
        </header>
        <.form
          :if={@found}
          for={@form}
          id="project-form"
          phx-change="change"
          phx-submit="save"
          phx-target={@myself}
          phx-hook="LeaveGuard"
          data-leave="Leave and lose your edit to the project?"
          class="flex min-h-0 flex-1 flex-col"
        >
          <div class="flex min-h-0 flex-1 flex-col gap-2 overflow-y-auto overscroll-contain px-4 py-3">
            <Fields.fields
              form={@form}
              leads={@found.leads}
              lead={@form[:lead_agent_id].value}
              no_lead="No PM"
              parents={@found.parents}
              domains={@found.domains}
              instance={@instance}
              saved={Form.values(@found.project)}
            />
          </div>
          <footer class="grid shrink-0 gap-3 border-t border-line px-4 pt-3 pb-safe-sheet desk:pb-3">
            <.refusal :if={@error} id="edit-project-error">{@error}</.refusal>
            <div :if={@stale} class="flex flex-wrap items-center gap-2">
              <.refusal id="edit-project-stale" class="min-w-0 flex-1">
                Nothing saved. Changed on {@instance} meanwhile: {names(@stale.stale)}. Loading that drops your edit.
              </.refusal>
              <.button
                id="edit-project-reload"
                type="button"
                intent={:secondary}
                phx-click="reload"
                phx-target={@myself}
              >
                Load
              </.button>
            </div>
            <div :if={@leaving? or !@stale} class="flex items-center justify-end gap-2">
              <%= if @leaving? do %>
                <p id="edit-project-leaving" role="alert" class="mr-auto text-meta text-ink">
                  Close and lose your edit?
                </p>
                <.button
                  id="edit-project-stay"
                  type="button"
                  intent={:tertiary}
                  phx-click="stay"
                  phx-target={@myself}
                >
                  Keep editing
                </.button>
                <.button
                  id="edit-project-discard"
                  type="button"
                  intent={:secondary}
                  phx-click="discard"
                  phx-target={@myself}
                >
                  Discard edit
                </.button>
              <% else %>
                <.button
                  id="project-submit"
                  type="submit"
                  intent={:primary}
                  disabled={!@ready? or @busy != nil}
                >
                  {if @busy == :save, do: "Saving", else: "Save changes"}
                </.button>
              <% end %>
            </div>
          </footer>
        </.form>
        <div :if={!@found} class="grid gap-3 px-4 py-4 pb-safe-sheet">
          <p :if={!@error} role="status" class="text-body-sm text-graphite">
            Reading the project on {@instance}.
          </p>
          <.refusal :if={@error} id="edit-project-error">{@error}</.refusal>
          <.button
            :if={@error}
            id="edit-project-again"
            type="button"
            intent={:secondary}
            class="justify-self-start"
            phx-click="reload"
            phx-target={@myself}
          >
            Retry
          </.button>
        </div>
      </.sheet>
    </div>
    """
  end
end
