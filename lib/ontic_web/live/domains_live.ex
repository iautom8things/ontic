defmodule OnticWeb.DomainsLive do
  @moduledoc """
  /domains, Settings → Domains (ontic.web.shell.req.domains_page): Work
  and Personal, each in a card with its rule, its spaces and its projects.

  A space row shows its tile, its name, how many projects it holds, a
  pencil to rename it and a menu with Delete. New space opens a sheet
  under the card's button (a bottom sheet on the phone) with the name, a
  mark made from it that they can change, the four tints with the ones in
  use disabled and saying which space has each, and a live preview of the
  tile. A space's domain is the card it was made in and never changes.

  Deleting a space that holds projects is refused inside its card, naming
  how many, with "Move them to <domain> and delete", which moves them and
  deletes the space in one change. Every delete puts up a toast with Undo.
  Each project row has a menu that moves it into one of its domain's
  spaces or out of any. Work and Personal themselves have no rename and no
  delete.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page_head: 1, settings_page: 1]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Projects.Project
  alias Ontic.Spaces
  alias Ontic.Spaces.Space
  alias OnticWeb.DomainFocus
  alias OnticWeb.Glyphs

  @walls [
    %{domain: :work, rule: "Runs on any profile."},
    %{domain: :personal, rule: "Runs on personal profiles only."}
  ]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    socket = assign(socket, sheet: nil, refused: nil)

    if connected?(socket) do
      {:ok, load(socket)}
    else
      {:ok, assign(socket, spaces: [], counts: %{}, projects: [])}
    end
  end

  @impl Phoenix.LiveView
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  defp load(socket) do
    read_projects = fn ->
      Ontic.Repo.all(
        from p in Project,
          order_by: [asc: p.name],
          select: %{id: p.id, slug: p.slug, name: p.name, domain: p.domain, space_id: p.space_id}
      )
    end

    {projects, spaces} =
      Ontic.Repo.read_many([read_projects, &Spaces.list/0])

    counts =
      for p <- projects, not is_nil(p.space_id), reduce: %{} do
        acc -> Map.update(acc, p.space_id, 1, &(&1 + 1))
      end

    assign(socket,
      spaces: spaces,
      counts: counts,
      projects: projects,
      sheet: live_sheet(socket.assigns.sheet, spaces)
    )
  end

  # A rename sheet closes once its space is gone, as after a delete in
  # another tab.
  defp live_sheet(%{mode: :rename, id: id} = sheet, spaces),
    do: if(Enum.any?(spaces, &(&1.id == id)), do: sheet, else: nil)

  defp live_sheet(sheet, _spaces), do: sheet

  # After a write here: this page reads again, and its rail and More sheet
  # draw the strip again at once, before the listener tells other pages.
  defp written(socket) do
    OnticWeb.Rail.respace()
    send_update(DomainFocus, id: "more-domain-focus", spaces: true)
    load(socket)
  end

  @impl Phoenix.LiveView
  def handle_info({:ledger_changed, %{tables: tables}}, socket) do
    if Enum.any?(tables, &(&1 in ["spaces", "projects"])),
      do: {:noreply, load(socket)},
      else: {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  ## The sheet

  @impl Phoenix.LiveView
  def handle_event("new_space", %{"domain" => domain}, socket) do
    domain = if domain == "work", do: :work, else: :personal

    sheet = %{
      mode: :new,
      id: nil,
      slug: nil,
      domain: domain,
      params: %{"label" => "", "mark" => "", "tint" => List.first(Spaces.free_tints())},
      mark_set?: false,
      error: nil
    }

    {:noreply, assign(socket, :sheet, sheet)}
  end

  def handle_event("rename_space", %{"id" => id}, socket) do
    case Spaces.get(id) do
      nil ->
        {:noreply, socket}

      space ->
        sheet = %{
          mode: :rename,
          id: space.id,
          slug: space.slug,
          domain: space.domain,
          params: %{"label" => space.label, "mark" => space.mark, "tint" => space.tint},
          mark_set?: true,
          error: nil
        }

        {:noreply, assign(socket, :sheet, sheet)}
    end
  end

  def handle_event("close_sheet", _params, socket), do: {:noreply, assign(socket, :sheet, nil)}

  def handle_event("validate", %{"space" => params} = all, socket) do
    sheet = socket.assigns.sheet
    mark_set? = sheet.mark_set? or all["_target"] == ["space", "mark"]
    label = params["label"] || ""
    mark = if mark_set?, do: params["mark"] || "", else: auto_mark(label)

    params = Map.merge(sheet.params, %{"label" => label, "mark" => mark})
    {:noreply, assign(socket, :sheet, %{sheet | params: params, mark_set?: mark_set?})}
  end

  def handle_event("pick_tint", %{"tint" => tint}, socket) do
    sheet = socket.assigns.sheet
    {:noreply, assign(socket, :sheet, %{sheet | params: Map.put(sheet.params, "tint", tint)})}
  end

  def handle_event("save", %{"space" => params}, socket) do
    sheet = socket.assigns.sheet
    label = params["label"] || ""
    mark = if sheet.mark_set?, do: params["mark"], else: auto_mark(label)

    result =
      case sheet.mode do
        :new -> Spaces.create(sheet.domain, label, mark: mark, tint: sheet.params["tint"])
        :rename -> Spaces.rename(sheet.id, label, mark)
      end

    case result do
      {:ok, space} ->
        verb = if sheet.mode == :new, do: "Made", else: "Renamed it"

        {:noreply,
         socket
         |> assign(:sheet, nil)
         |> put_flash(:info, "#{verb} #{space.label}.")
         |> written()}

      {:error, error} ->
        {:noreply, assign(socket, :sheet, %{sheet | error: refused(error)})}
    end
  end

  ## Deleting

  def handle_event("delete_space", %{"id" => id} = params, socket) do
    move? = params["move"] == "true"

    case Spaces.delete(id, move: move?) do
      {:ok, %{space: space, moved: moved}} ->
        toast = %{
          text: deleted_text(space, moved),
          undo: "restore_space",
          undo_value: %{id: space.id, projects: Enum.join(moved, ",")}
        }

        {:noreply, socket |> assign(:refused, nil) |> put_flash(:info, toast) |> written()}

      {:error, {:holds_projects, n}} ->
        {:noreply, assign(socket, :refused, %{id: id, count: n})}

      {:error, _error} ->
        {:noreply, socket |> put_flash(:error, "That space is already gone.") |> load()}
    end
  end

  def handle_event("keep_space", _params, socket), do: {:noreply, assign(socket, :refused, nil)}

  def handle_event("restore_space", %{"id" => id} = params, socket) do
    projects = String.split(params["projects"] || "", ",", trim: true)

    case Spaces.restore(id, projects) do
      {:ok, space} ->
        {:noreply,
         socket
         |> clear_flash(:info)
         |> put_flash(:info, "Brought back #{space.label}.")
         |> written()}

      {:error, _error} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Another space took its name or tint since, so it stays deleted. Make it again with another."
         )}
    end
  end

  ## Projects

  def handle_event("move_project", %{"project" => id, "space" => space_id}, socket) do
    space_id = if space_id == "", do: nil, else: space_id

    case Spaces.move_project(id, space_id) do
      {:ok, _project} ->
        {:noreply, written(socket)}

      {:error, _error} ->
        {:noreply,
         put_flash(socket, :error, "That project can't go in a space of the other domain.")}
    end
  end

  defp auto_mark(""), do: ""
  defp auto_mark(label), do: Spaces.monogram(label)

  defp deleted_text(space, []), do: "Deleted #{space.label}."

  defp deleted_text(space, moved),
    do:
      "Deleted #{space.label} and moved #{count(length(moved))} to #{domain_word(space.domain)}."

  defp refused(:full),
    do: "You have four spaces, the most the strip holds. Delete one to make room."

  defp refused(:not_found), do: "That space is gone. Close this and try again."

  defp refused(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Enum.map_join(" ", fn {field, [message | _]} -> "The #{field_word(field)} #{message}." end)
  end

  defp refused(_error), do: "That didn't save. Try again."

  defp field_word(:slug), do: "name"
  defp field_word(:label), do: "name"
  defp field_word(field), do: Atom.to_string(field)

  defp count(1), do: "1 project"
  defp count(n), do: "#{n} projects"

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = assign(assigns, :walls, @walls)

    ~H"""
    <Layouts.app
      chief_pick={@chief_pick}
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.settings_page id="domains-page" active={@nav_active} class="relative">
        <.page_head crumbs={@crumbs} show_current_crumb={false} />
        <div class="grid gap-5">
          <.wall
            :for={wall <- @walls}
            wall={wall}
            spaces={Enum.filter(@spaces, &(&1.domain == wall.domain))}
            full?={length(@spaces) >= Spaces.max()}
            counts={@counts}
            projects={Enum.filter(@projects, &(&1.domain == wall.domain))}
            refused={@refused}
          />
        </div>
        <.space_sheet :if={@sheet} sheet={@sheet} spaces={@spaces} />
      </.settings_page>
    </Layouts.app>
    """
  end

  attr :wall, :map, required: true
  attr :spaces, :list, required: true
  attr :full?, :boolean, required: true
  attr :counts, :map, required: true
  attr :projects, :list, required: true
  attr :refused, :map, default: nil

  defp wall(assigns) do
    assigns =
      assign(assigns,
        key: Atom.to_string(assigns.wall.domain),
        servers:
          Ontic.Mcp.Mounts.choices(assigns.wall.domain) |> Enum.map(& &1.server) |> Enum.uniq()
      )

    ~H"""
    <section
      id={"wall-" <> @key}
      aria-labelledby={"wall-" <> @key <> "-head"}
      class="rounded-xl border border-line bg-raised shadow-hairline"
    >
      <header class="flex flex-wrap items-center gap-x-3 gap-y-1 px-5 pt-4.5 pb-3">
        <h2 id={"wall-" <> @key <> "-head"} class="text-body font-semibold text-ink">
          <.domain_tag domain={@wall.domain} class="text-body-sm" />
        </h2>
        <p class="text-meta text-graphite">{@wall.rule}</p>
      </header>
      <p
        :if={@servers != []}
        id={"local-" <> @key}
        class="px-5 pb-3 text-meta text-graphite wrap-anywhere"
      >
        Local MCP servers for these profiles · {Enum.join(@servers, ", ")}
        <.link navigate={~p"/agents"} class="font-semibold text-ink underline">
          Choose reads by agent
        </.link>
      </p>

      <div class="grid gap-1 border-t border-line px-5 py-3">
        <p class="text-meta font-semibold text-graphite">Spaces</p>
        <p :if={@spaces == []} id={"wall-" <> @key <> "-empty"} class="text-body-sm text-graphite">
          No spaces yet. A space groups some of these projects so you can focus on just them.
        </p>
        <div :for={space <- @spaces} id={"space-" <> space.slug} class="grid gap-2 py-1">
          <div class="flex min-h-(--o-row) items-center gap-2.5">
            <span
              aria-hidden="true"
              class={[
                "grid size-8 shrink-0 place-items-center rounded-lg bg-canvas text-meta font-bold inset-ring inset-ring-line",
                OnticWeb.Components.Marks.space_text(space.tint)
              ]}
            >
              {space.mark}
            </span>
            <span class="min-w-0 truncate text-body-sm font-semibold text-ink">{space.label}</span>
            <.icon_button
              id={"space-" <> space.slug <> "-rename"}
              icon="hero-pencil-mini"
              label={"Rename " <> space.label}
              size="xs"
              phx-click="rename_space"
              phx-value-id={space.id}
            />
            <span class="ml-auto shrink-0 text-meta text-graphite">
              {project_count(Map.get(@counts, space.id, 0))}
            </span>
            <.menu id={"space-" <> space.slug <> "-menu"} label={space.label <> " actions"}>
              <:trigger label={"More for " <> space.label} icon="hero-ellipsis-horizontal-mini" />
              <:item
                id={"space-" <> space.slug <> "-delete"}
                icon="hero-trash-mini"
                on_pick={JS.push("delete_space", value: %{id: space.id})}
              >
                Delete space
              </:item>
            </.menu>
          </div>
          <div :if={@refused && @refused.id == space.id} class="grid gap-2">
            <.refusal id={"space-" <> space.slug <> "-refusal"}>
              {space.label} holds {project_count(@refused.count)}.
            </.refusal>
            <div class="flex flex-wrap justify-end gap-2">
              <.button
                id={"space-" <> space.slug <> "-keep"}
                intent={:tertiary}
                phx-click="keep_space"
              >
                Keep it
              </.button>
              <.button
                id={"space-" <> space.slug <> "-move-delete"}
                phx-click={JS.push("delete_space", value: %{id: space.id, move: "true"})}
              >
                Move them to {domain_word(space.domain)} and delete
              </.button>
            </div>
          </div>
        </div>
        <div class="pt-1">
          <.button
            id={"wall-" <> @key <> "-new-space"}
            size="sm"
            disabled={@full?}
            aria-describedby={@full? && "wall-" <> @key <> "-full"}
            phx-click="new_space"
            phx-value-domain={@key}
          >
            <.icon name="hero-plus-mini" class="size-4" /> New space
          </.button>
          <p :if={@full?} id={"wall-" <> @key <> "-full"} class="mt-1 text-meta text-graphite">
            Four spaces is the most the strip holds. Delete one to make another.
          </p>
        </div>
      </div>

      <div :if={@projects != [] and @spaces != []} class="grid gap-1 border-t border-line px-5 py-3">
        <p class="text-meta font-semibold text-graphite">Projects</p>
        <div
          :for={project <- @projects}
          id={"wall-project-" <> project.slug}
          class="flex min-h-(--o-row) items-center gap-2.5"
        >
          <Glyphs.kind_glyph kind={:project} class="size-3.5 shrink-0" />
          <span class="min-w-0 flex-1 truncate text-body-sm text-ink">{project.name}</span>
          <.menu id={"wall-project-" <> project.slug <> "-space"} label={"Space for " <> project.name}>
            <:trigger
              label={"Move " <> project.name <> " to a space"}
              class="inline-flex min-h-(--o-control) items-center gap-1.5 rounded-md px-2 text-meta hover:bg-hover max-desk:min-h-(--o-hit)"
            >
              <%= case Enum.find(@spaces, &(&1.id == project.space_id)) do %>
                <% nil -> %>
                  <span class="text-graphite">No space</span>
                <% space -> %>
                  <.space_tag space={space} />
              <% end %>
            </:trigger>
            <:item
              id={"wall-project-" <> project.slug <> "-none"}
              checked={is_nil(project.space_id)}
              on_pick={JS.push("move_project", value: %{project: project.id, space: ""})}
            >
              No space
            </:item>
            <:item
              :for={space <- @spaces}
              id={"wall-project-" <> project.slug <> "-" <> space.slug}
              checked={project.space_id == space.id}
              on_pick={JS.push("move_project", value: %{project: project.id, space: space.id})}
            >
              <.space_tag space={space} />
            </:item>
          </.menu>
        </div>
      </div>
    </section>
    """
  end

  attr :sheet, :map, required: true
  attr :spaces, :list, required: true

  defp space_sheet(assigns) do
    %{sheet: sheet, spaces: spaces} = assigns
    others = Enum.reject(spaces, &(&1.id == sheet.id))
    taken = Map.new(others, &{&1.tint, &1.label})

    tints =
      for tint <- Space.tints() do
        %{
          value: tint,
          label: tint_name(tint),
          swatch: OnticWeb.Components.Marks.space_fill(tint),
          group: :tints,
          disabled: sheet.mode == :rename or Map.has_key?(taken, tint),
          reason: taken[tint] && "#{tint_name(tint)} is #{taken[tint]}'s."
        }
      end

    assigns =
      assign(assigns,
        tints: tints,
        form: to_form(sheet.params, as: :space),
        anchor:
          if(sheet.mode == :new,
            do: "#wall-#{sheet.domain}-new-space",
            else: "#space-#{sheet.slug}-rename"
          ),
        preview: %{
          label: blank_label(sheet.params["label"]),
          mark: blank_mark(sheet.params["mark"]),
          tint: sheet.params["tint"] || "space-1"
        }
      )

    ~H"""
    <.sheet
      id="space-sheet"
      close="close_sheet"
      anchor={@anchor}
      follow
      align={:start}
      focus="#space-sheet-name"
      role="dialog"
      aria-labelledby="space-sheet-title"
    >
      <.form
        for={@form}
        id="space-form"
        phx-change="validate"
        phx-submit="save"
        class="grid gap-4"
      >
        <h2 id="space-sheet-title" class="text-body font-semibold text-ink">
          {if @sheet.mode == :new,
            do: "New space in #{domain_word(@sheet.domain)}",
            else: "Rename #{@preview.label}"}
        </h2>
        <div id="space-preview" class="flex items-center gap-2.5" aria-label="Preview">
          <span class={[
            "grid size-8 shrink-0 place-items-center rounded-lg bg-canvas text-meta font-bold inset-ring inset-ring-line",
            OnticWeb.Components.Marks.space_text(@preview.tint)
          ]}>
            {@preview.mark}
          </span>
          <span class="min-w-0 truncate text-body-sm font-semibold text-ink">{@preview.label}</span>
        </div>
        <.input
          field={@form[:label]}
          id="space-sheet-name"
          label="Name"
          maxlength="40"
          autocomplete="off"
        />
        <.input
          field={@form[:mark]}
          id="space-sheet-mark"
          label="Mark"
          maxlength="2"
          autocomplete="off"
        />
        <div :if={@sheet.mode == :new} class="grid gap-1.5">
          <p class="text-meta font-semibold text-ink-2">Tint</p>
          <.tile_switch
            id="space-sheet-tint"
            label="Tint"
            value={@sheet.params["tint"]}
            name="tint"
            on_pick="pick_tint"
            options={@tints}
          />
        </div>
        <.refusal :if={@sheet.error} id="space-sheet-refusal">{@sheet.error}</.refusal>
        <div class="flex justify-end gap-2">
          <.button id="space-sheet-cancel" type="button" intent={:tertiary} phx-click="close_sheet">
            Cancel
          </.button>
          <.button
            id="space-sheet-save"
            type="submit"
            intent={:primary}
            phx-disable-with={if(@sheet.mode == :new, do: "Creating", else: "Saving")}
          >
            {if @sheet.mode == :new, do: "Create space", else: "Save name"}
          </.button>
        </div>
      </.form>
    </.sheet>
    """
  end

  defp project_count(0), do: "No projects"
  defp project_count(n), do: count(n)

  defp blank_label(label) when label in [nil, ""], do: "New space"
  defp blank_label(label), do: label

  defp blank_mark(mark) when mark in [nil, ""], do: "S"
  defp blank_mark(mark), do: mark

  defp tint_name("space-1"), do: "Green"
  defp tint_name("space-2"), do: "Amber"
  defp tint_name("space-3"), do: "Rose"
  defp tint_name("space-4"), do: "Olive"
end
