defmodule OnticWeb.Components.FactAuthorSheet do
  @moduledoc """
  Shared `<.sheet width={:panel}>` LiveComponent for authoring a confirmed
  standing fact or decision directly as the owner (`:owner`).

  Used by both `/memory` (`OnticWeb.MemoryLive`) and `/projects/:slug`
  (`OnticWeb.ProjectLive`). Sends `{:fact_author, :close}` on close and
  `{:fact_author, {:saved, payload}}` on save so the parent view refreshes and
  shows an Undo toast.
  """
  use OnticWeb, :live_component

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ontology, Repo}
  alias Ontic.Ontology.{Kind, LinkKind, Node}
  alias Ontic.Projects.Project

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    initial_load? = not Map.has_key?(socket.assigns, :initialized?)
    mode = normalize_mode(assigns[:mode])
    projects = assigns[:projects] || []
    default_project_id = assigns[:project_id] || ""
    default_domain = normalize_domain(assigns[:default_domain])

    kinds =
      assigns[:kinds] ||
        Ontology.kinds()
        |> Enum.filter(&(&1.status == :approved))

    link_kinds =
      assigns[:link_kinds] ||
        Ontology.link_kinds()
        |> Enum.filter(&(&1.status == :approved))

    socket =
      socket
      |> assign(
        id: assigns.id,
        projects: projects,
        kinds: kinds,
        link_kinds: link_kinds,
        error: if(initial_load?, do: nil, else: socket.assigns[:error])
      )

    socket =
      if initial_load? or assigns[:reset_token] != socket.assigns[:reset_token] do
        default_kind = default_subject_kind(kinds, default_project_id != "")

        params = %{
          "project_id" => default_project_id,
          "domain" => default_domain,
          "subject_kind" => default_kind,
          "subject_id" => "",
          "subject_name" => "",
          "predicate" => default_predicate(link_kinds, default_kind),
          "value" => ""
        }

        socket
        |> assign(
          initialized?: true,
          reset_token: assigns[:reset_token],
          mode: mode,
          params: params,
          error: nil
        )
        |> assign_form_state()
      else
        socket
      end

    {:ok, socket}
  end

  @impl Phoenix.LiveComponent
  def handle_event("close", _params, socket) do
    send(self(), {:fact_author, :close})
    {:noreply, socket}
  end

  def handle_event("switch_mode", %{"mode" => raw_mode}, socket) do
    mode = normalize_mode(raw_mode)

    {:noreply,
     socket
     |> assign(mode: mode, error: nil)
     |> assign_form_state()}
  end

  def handle_event("validate", %{"author" => incoming}, socket) do
    merged = Map.merge(socket.assigns.params, incoming)
    kind_changed? = merged["subject_kind"] != socket.assigns.params["subject_kind"]
    project_changed? = merged["project_id"] != socket.assigns.params["project_id"]

    merged =
      if kind_changed? or project_changed? do
        Map.put(merged, "subject_id", "")
      else
        keep_subject(merged, socket.assigns)
      end

    merged =
      if kind_changed? do
        predicates = compatible_predicates(socket.assigns.link_kinds, merged["subject_kind"])

        if Enum.any?(predicates, &(&1.key == merged["predicate"])) do
          merged
        else
          Map.put(
            merged,
            "predicate",
            default_predicate(socket.assigns.link_kinds, merged["subject_kind"])
          )
        end
      else
        merged
      end

    {:noreply,
     socket
     |> assign(params: merged, error: nil)
     |> assign_form_state()}
  end

  def handle_event("save", %{"author" => incoming}, socket) do
    params = Map.merge(socket.assigns.params, incoming)
    socket = socket |> assign(params: params, error: nil) |> assign_form_state()

    case persist(socket.assigns.mode, params, socket.assigns) do
      {:ok, payload} ->
        send(self(), {:fact_author, {:saved, payload}})
        {:noreply, socket}

      {:error, message} ->
        {:noreply, assign(socket, error: message)}
    end
  end

  # The other domain does not list the subject they picked. Its name stays, so the fact
  # keeps who it is about.
  defp keep_subject(%{"domain" => domain} = merged, %{params: %{"domain" => was}} = assigns)
       when domain != was do
    case Enum.find(assigns.nodes, &(&1.id == merged["subject_id"])) do
      nil -> merged
      node -> Map.merge(merged, %{"subject_id" => "", "subject_name" => node.name})
    end
  end

  defp keep_subject(merged, _assigns), do: merged

  defp assign_form_state(socket) do
    %{params: params, projects: projects, kinds: kinds, link_kinds: link_kinds} = socket.assigns
    subject_kind = params["subject_kind"]
    predicates = compatible_predicates(link_kinds, subject_kind)

    selected_link =
      Enum.find(predicates, &(&1.key == params["predicate"])) || List.first(predicates)

    nodes = existing_nodes(subject_kind, params["project_id"], params["domain"], projects)

    assign(socket,
      form: to_form(params, as: :author),
      predicates: predicates,
      selected_link: selected_link,
      nodes: nodes,
      kind_options: Enum.map(kinds, &{&1.label, &1.key}),
      predicate_options: Enum.map(predicates, &{predicate_label(&1), &1.key}),
      scope_options: [{"Global", ""} | Enum.map(projects, &{&1.name, &1.id})],
      node_options: [{"New subject", ""} | Enum.map(nodes, &{&1.name, &1.id})]
    )
  end

  @doc "Adds a decision of the owner to `project` as the sheet does. An empty `title` is none."
  @spec decide(Project.t(), String.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def decide(%Project{} = project, title, text) do
    params = %{"subject_name" => title, "value" => text, "project_id" => project.id}
    persist(:decision, params, %{projects: [project]})
  end

  defp persist(:decision, params, assigns) do
    title = String.trim(params["subject_name"] || "")
    text = String.trim(params["value"] || "")
    project = find_project(assigns.projects, params["project_id"])
    domain = resolve_domain(project, params["domain"])

    cond do
      text == "" ->
        {:error, "Write what was decided."}

      title == "" ->
        sentence("decision", text, project, domain)

      project != nil ->
        case Ontology.capture_agreement(:owner, project, title, text, %{
               "source" => "owner_ui",
               "id" => Ecto.UUID.generate()
             }) do
          {:ok, %{fact: fact, change_id: change_id}} ->
            {:ok,
             %{
               fact: fact,
               change_id: change_id,
               undo_mode: :change,
               mode: :decision,
               outcome: :created
             }}

          {:error, reason} ->
            {:error, error_message(reason)}
        end

      true ->
        with {:ok, node} <-
               Ontology.create_node(:owner, %{
                 kind: "decision",
                 name: title,
                 domain: domain,
                 project_id: nil
               }),
             {:ok, %{fact: fact, outcome: outcome}} <-
               Ontology.assert(:owner, %{
                 subject_id: node.id,
                 predicate: "note",
                 value: text,
                 project_id: nil,
                 sources: [manual_source()]
               }),
             {:ok, confirmed} <- maybe_confirm(fact, outcome) do
          {:ok,
           %{
             fact: confirmed,
             change_id: nil,
             undo_mode: :retract,
             mode: :decision,
             outcome: outcome
           }}
        else
          {:error, reason} -> {:error, error_message(reason)}
        end
    end
  end

  defp persist(:fact, params, assigns) do
    subject_kind = params["subject_kind"] || "note"
    subject_id = String.trim(params["subject_id"] || "")
    subject_name = String.trim(params["subject_name"] || "")
    predicate = params["predicate"] || "note"
    raw_value = String.trim(params["value"] || "")
    project = find_project(assigns.projects, params["project_id"])
    project_id = project && project.id
    domain = resolve_domain(project, params["domain"])
    link_kind = Enum.find(assigns.link_kinds, &(&1.key == predicate))

    cond do
      subject_id == "" and subject_name == "" and predicate == "note" and raw_value != "" ->
        sentence("note", raw_value, project, domain)

      subject_id == "" and subject_name == "" ->
        {:error, "Choose a subject or enter a subject name."}

      is_nil(link_kind) ->
        {:error, "Choose a valid relation."}

      raw_value == "" ->
        {:error, "Write the fact value before saving."}

      true ->
        with {:ok, subject} <-
               resolve_subject(subject_id, subject_kind, subject_name, project_id, domain),
             {:ok, obj_attrs} <- resolve_object(link_kind, raw_value, project_id, domain),
             {:ok, %{fact: fact, outcome: outcome}} <-
               Ontology.assert(
                 :owner,
                 Map.merge(
                   %{
                     subject_id: subject.id,
                     predicate: link_kind.key,
                     project_id: project_id,
                     sources: [manual_source()]
                   },
                   obj_attrs
                 )
               ),
             {:ok, confirmed} <- maybe_confirm(fact, outcome) do
          {:ok,
           %{
             fact: confirmed,
             change_id: nil,
             undo_mode: :retract,
             mode: :fact,
             outcome: outcome
           }}
        else
          {:error, reason} -> {:error, error_message(reason)}
        end
    end
  end

  # One plain sentence, with nothing else to fill in.
  defp sentence(type, text, project, domain) do
    case Ontic.Memory.remember(:owner, %{
           text: text,
           type: type,
           project: project,
           domain: domain,
           sources: [manual_source()]
         }) do
      {:ok, kept} ->
        {:ok,
         %{
           fact: kept.fact,
           change_id: kept.change_id,
           undo_mode: :change,
           mode: if(type == "decision", do: :decision, else: :fact),
           outcome: kept.outcome
         }}

      {:error, text} when is_binary(text) ->
        {:error, text}

      {:error, reason} ->
        {:error, error_message(reason)}
    end
  end

  defp maybe_confirm(fact, :conflict), do: {:ok, fact}

  defp maybe_confirm(fact, _outcome) do
    case Ontology.confirm(:owner, fact.id) do
      {:ok, confirmed} -> {:ok, confirmed}
      error -> error
    end
  end

  defp resolve_subject("", kind, name, project_id, domain) do
    Ontology.create_node(:owner, %{
      kind: kind,
      name: name,
      project_id: project_id,
      domain: domain
    })
  end

  defp resolve_subject(id, _kind, _name, project_id, domain) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case Repo.get(Node, uuid) do
          # The domain can change after the subject was picked.
          %Node{retired_at: nil, domain: other} = node
          when is_nil(project_id) and other != domain ->
            resolve_subject("", node.kind_key, node.name, nil, domain)

          %Node{retired_at: nil} = node ->
            {:ok, node}

          _ ->
            {:error, :unknown_subject}
        end

      :error ->
        {:error, :unknown_subject}
    end
  end

  defp resolve_object(%LinkKind{object: :value}, value, _project_id, _domain),
    do: {:ok, %{value: value}}

  defp resolve_object(%LinkKind{object: :node, to_kinds: to_kinds}, name, project_id, domain) do
    target_kind = List.first(to_kinds) || "note"

    with {:ok, node} <-
           Ontology.create_node(:owner, %{
             kind: target_kind,
             name: name,
             project_id: project_id,
             domain: domain
           }) do
      {:ok, %{object_id: node.id}}
    end
  end

  defp manual_source do
    %{
      kind: :manual,
      locator: %{"source" => "owner_ui", "id" => Ecto.UUID.generate()},
      title: "Added by hand"
    }
  end

  defp existing_nodes(kind, project_id, domain, projects) do
    project = find_project(projects, project_id)

    base =
      from n in Node,
        where: n.kind_key == ^kind and is_nil(n.retired_at),
        order_by: [asc: n.name],
        limit: 60

    query =
      cond do
        project != nil ->
          from n in base, where: n.project_id == ^project.id or n.id == ^project.node_id

        domain in ["work", "personal"] ->
          domain_atom = String.to_existing_atom(domain)
          from n in base, where: n.domain == ^domain_atom and is_nil(n.project_id)

        true ->
          base
      end

    Repo.all(query)
  end

  defp compatible_predicates(link_kinds, subject_kind) do
    link_kinds
    |> Enum.reject(&(&1.key == "agreement"))
    |> Enum.filter(fn lk -> lk.from_kinds == [] or subject_kind in lk.from_kinds end)
    |> Enum.sort_by(fn lk ->
      {if(lk.key == "note", do: 0, else: 1), lk.object != :value, lk.label}
    end)
  end

  defp default_subject_kind(kinds, has_project?) do
    preferred = if has_project?, do: "project", else: "note"

    cond do
      Enum.any?(kinds, &(&1.key == preferred)) -> preferred
      match?([%Kind{} | _], kinds) -> hd(kinds).key
      true -> "note"
    end
  end

  defp default_predicate(link_kinds, subject_kind) do
    case compatible_predicates(link_kinds, subject_kind) do
      [first | _] -> first.key
      [] -> "note"
    end
  end

  defp predicate_label(%LinkKind{label: label}), do: String.capitalize(label)

  defp find_project(_projects, id) when id in [nil, ""], do: nil
  defp find_project(projects, id), do: Enum.find(projects, &(&1.id == id))

  defp resolve_domain(%Project{domain: domain}, _raw), do: domain
  defp resolve_domain(nil, "personal"), do: :personal
  defp resolve_domain(nil, _other), do: :work

  defp normalize_mode(mode) when mode in [:decision, "decision"], do: :decision
  defp normalize_mode(_other), do: :fact

  defp normalize_domain(:personal), do: "personal"
  defp normalize_domain("personal"), do: "personal"
  defp normalize_domain(_other), do: "work"

  defp error_message(:invalid_agreement),
    do: "Check the decision for secrets and shorten it before saving."

  defp error_message(:decision_changed),
    do: "A decision with that topic already exists. Update it from the list instead."

  defp error_message(:unknown_subject),
    do: "That subject is no longer available. Pick another or enter a new name."

  defp error_message({:kinds_outside_link, _key, _side, _kind, _allowed}),
    do: "That relation does not fit the selected subject kind."

  defp error_message(:retracted),
    do: "That exact statement was retracted earlier. Enter a revised wording."

  defp error_message(_reason),
    do: "Could not save right now. Check the fields and try again."

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div>
      <.sheet
        id="fact-author-sheet"
        width={:panel}
        desk={:drawer}
        close={JS.push("close", target: @myself)}
        detents={[:large]}
        pad={false}
        role="dialog"
        aria-labelledby="fact-author-title"
      >
        <header class="flex shrink-0 items-center justify-between gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5">
          <h2 id="fact-author-title" class="text-lead font-semibold text-ink">
            {if @mode == :decision, do: "Add decision", else: "Add fact"}
          </h2>
          <.icon_button
            id="fact-author-close"
            icon="hero-x-mark-mini"
            label="Close"
            size="sm"
            phx-click="close"
            phx-target={@myself}
          />
        </header>

        <div class="min-h-0 flex-1 overflow-y-auto overscroll-contain px-4 pt-4 pb-6">
          <div class="mb-4">
            <.segmented
              id="fact-author-mode"
              label="Entry type"
              value={Atom.to_string(@mode)}
              name="mode"
              on_pick="switch_mode"
              phx-target={@myself}
              options={[
                %{value: "fact", label: "Fact"},
                %{value: "decision", label: "Decision"}
              ]}
            />
          </div>

          <.refusal :if={@error} id="fact-author-error" class="mb-3">{@error}</.refusal>

          <.form
            for={@form}
            id="fact-author-form"
            phx-change="validate"
            phx-submit="save"
            phx-target={@myself}
            class="grid gap-3"
          >
            <.picker
              id="fact-author-project"
              field={@form[:project_id]}
              label="Scope"
              options={@scope_options}
              class={nil}
            />

            <.picker
              :if={@params["project_id"] in [nil, ""]}
              id="fact-author-domain"
              field={@form[:domain]}
              label="Domain"
              options={[{"Work", "work"}, {"Personal", "personal"}]}
              class={nil}
            />

            <%= if @mode == :decision do %>
              <.input
                id="fact-author-subject-name"
                field={@form[:subject_name]}
                label="Topic (optional)"
                placeholder="Release freeze policy"
                autocomplete="off"
              />
              <.input
                id="fact-author-value"
                field={@form[:value]}
                type="textarea"
                rows="4"
                label="Decision"
                placeholder="Write the decision in plain language"
                required
              />
            <% else %>
              <.picker
                id="fact-author-kind"
                field={@form[:subject_kind]}
                label="Subject kind"
                options={@kind_options}
                class={nil}
              />

              <.picker
                :if={@nodes != []}
                id="fact-author-subject-id"
                field={@form[:subject_id]}
                label="Subject"
                options={@node_options}
                class={nil}
              />

              <.input
                :if={@params["subject_id"] in [nil, ""]}
                id="fact-author-subject-name"
                field={@form[:subject_name]}
                label="Subject name (optional for a note)"
                placeholder="Name of the person, repo, or topic"
                autocomplete="off"
              />

              <.picker
                id="fact-author-predicate"
                field={@form[:predicate]}
                label="Relation"
                options={@predicate_options}
                class={nil}
              />

              <%= if @selected_link && @selected_link.object == :node do %>
                <.input
                  id="fact-author-value"
                  field={@form[:value]}
                  label="Linked item"
                  placeholder="Name of the linked item"
                  autocomplete="off"
                  required
                />
              <% else %>
                <.input
                  id="fact-author-value"
                  field={@form[:value]}
                  type="textarea"
                  rows="3"
                  label="Value"
                  placeholder="Write what is true in plain text"
                  required
                />
              <% end %>
            <% end %>
          </.form>
        </div>

        <footer class="flex shrink-0 items-center justify-end gap-2 border-t border-line bg-raised px-4 pt-3 pb-safe-sheet desk:rounded-b-xl desk:pb-3">
          <.button
            id="fact-author-cancel"
            type="button"
            intent={:tertiary}
            phx-click="close"
            phx-target={@myself}
          >
            Cancel
          </.button>
          <.button
            id="fact-author-submit"
            type="submit"
            form="fact-author-form"
            intent={:primary}
            phx-disable-with="Saving"
          >
            {if @mode == :decision, do: "Add decision", else: "Add fact"}
          </.button>
        </footer>
      </.sheet>
    </div>
    """
  end
end
