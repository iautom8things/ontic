defmodule OnticWeb.ExternalSessionSheet do
  @moduledoc """
  First-class `<.sheet width={:panel}>` for discovering and opening external
  CLI sessions (Claude, Codex, Antigravity, Grok) directly as native resumable
  Ontic threads, plus a Manual tab accepting any transcript path or session ID.

  Powered by `Ontic.ExternalSessions.discover/1`, `inspect_source/2`, and
  `Ontic.ExternalSessions.Attach.attach_detailed/2`. Renders nothing at rest
  until opened.
  """
  use OnticWeb, :live_component

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.{ExternalSessions, Paths, Projects, Stamp}
  alias Ontic.ExternalSessions.Attach
  alias OnticWeb.DomainFocus
  alias Phoenix.LiveView.AsyncResult

  @harnesses [:claude, :codex, :antigravity, :grok]

  @doc "Opens the external CLI session sheet on the current LiveView."
  @spec open(String.t(), keyword()) :: :ok
  def open(id \\ "external-session-sheet", opts \\ []) do
    send_update(__MODULE__, Keyword.merge([id: id, open: true], opts))
  end

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       open: false,
       tab: "discover",
       harness: :all,
       query: "",
       entries: AsyncResult.loading(),
       projects: [],
       project_id: nil,
       mode: "native",
       manual_input: "",
       manual_result: nil,
       manual_error: nil,
       attaching: nil,
       error: nil
     )}
  end

  @impl Phoenix.LiveComponent
  def update(%{open: true} = assigns, socket) do
    tab = assigns[:tab] || "discover"
    projects = Projects.list(as: :owner)

    socket =
      socket
      |> assign(
        id: assigns[:id] || socket.assigns[:id] || "external-session-sheet",
        open: true,
        tab: tab,
        harness: :all,
        query: "",
        projects: projects,
        project_id: assigns[:project_id],
        mode: "native",
        manual_input: "",
        manual_result: nil,
        manual_error: nil,
        attaching: nil,
        error: nil
      )
      |> load_sessions()

    {:ok, socket}
  end

  def update(%{open: false} = assigns, socket) do
    {:ok,
     assign(socket,
       id: assigns[:id] || socket.assigns[:id] || "external-session-sheet",
       open: false,
       attaching: nil,
       error: nil
     )}
  end

  def update(assigns, socket) do
    {:ok, assign(socket, id: assigns[:id] || socket.assigns[:id] || "external-session-sheet")}
  end

  @impl Phoenix.LiveComponent
  def handle_event("close", _params, socket) do
    {:noreply, assign(socket, open: false, attaching: nil, error: nil)}
  end

  def handle_event("tab", %{"tab" => tab}, socket) when tab in ~w(discover manual) do
    {:noreply, assign(socket, tab: tab, error: nil)}
  end

  def handle_event("filter_harness", %{"harness" => "all"}, socket) do
    {:noreply, socket |> assign(harness: :all, error: nil) |> load_sessions()}
  end

  def handle_event("filter_harness", %{"harness" => name}, socket)
      when name in ~w(claude codex antigravity grok) do
    harness = String.to_existing_atom(name)
    {:noreply, socket |> assign(harness: harness, error: nil) |> load_sessions()}
  end

  def handle_event("filter_query", %{"query" => query}, socket) when is_binary(query) do
    {:noreply, socket |> assign(query: query, error: nil) |> load_sessions()}
  end

  def handle_event("refresh", _params, socket) do
    {:noreply, socket |> assign(error: nil) |> load_sessions()}
  end

  def handle_event("attach", %{"index" => raw}, socket) do
    with {idx, ""} when idx >= 0 <- Integer.parse(to_string(raw)),
         %{ok?: true, result: entries} <- socket.assigns.entries,
         %{} = entry <- Enum.at(entries, idx) do
      attach_entry(socket, entry,
        project_id: socket.assigns.project_id || (entry.project_guess && entry.project_guess.id),
        mode: :native
      )
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("manual_change", params, socket) do
    input = Map.get(params, "source", socket.assigns.manual_input)
    {:noreply, assign(socket, manual_input: input, manual_error: nil, error: nil)}
  end

  def handle_event("manual_inspect", %{"source" => source}, socket) when is_binary(source) do
    trimmed = String.trim(source)

    if trimmed == "" do
      {:noreply,
       assign(socket,
         manual_input: source,
         manual_result: nil,
         manual_error: "Enter a transcript file path or session ID first."
       )}
    else
      domain = current_domain_filter()

      {:noreply,
       socket
       |> assign(
         manual_input: source,
         manual_result: AsyncResult.loading(),
         manual_error: nil,
         error: nil
       )
       |> start_async(:inspect, fn ->
         extra = Keyword.get(Ontic.Env.get(__MODULE__, []), :inspect_opts, [])
         ExternalSessions.inspect_source(trimmed, Keyword.merge([domain: domain], extra))
       end)}
    end
  end

  def handle_event("manual_project", %{"project_id" => pid}, socket) do
    project_id = if pid in [nil, ""], do: nil, else: pid
    {:noreply, assign(socket, project_id: project_id, error: nil)}
  end

  def handle_event("manual_mode", %{"mode" => mode}, socket) when mode in ~w(native handoff) do
    {:noreply, assign(socket, mode: mode, error: nil)}
  end

  def handle_event("attach_manual", _params, socket) do
    case socket.assigns.manual_result do
      %{ok?: true, result: %{} = entry} ->
        mode = if socket.assigns.mode == "handoff", do: :handoff, else: :native
        attach_entry(socket, entry, project_id: socket.assigns.project_id, mode: mode)

      _ ->
        {:noreply,
         assign(socket, manual_error: "Inspect a transcript file or session ID before opening.")}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(_task, _result, %{assigns: %{open: false}} = socket), do: {:noreply, socket}

  def handle_async(:discover, {:ok, {:ok, entries}}, socket) do
    {:noreply, assign(socket, entries: AsyncResult.ok(entries))}
  end

  def handle_async(:discover, {:ok, {:error, reason}}, socket) do
    {:noreply,
     assign(socket, entries: AsyncResult.failed(AsyncResult.loading(), error_words(reason)))}
  end

  def handle_async(:discover, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket,
       entries: AsyncResult.failed(AsyncResult.loading(), "Could not read CLI sessions in time.")
     )}
  end

  def handle_async(:inspect, {:ok, {:ok, entry}}, socket) do
    project_id =
      socket.assigns.project_id || (entry.project_guess && entry.project_guess.id)

    mode = if entry.resumable?, do: socket.assigns.mode, else: "handoff"

    {:noreply,
     assign(socket,
       manual_result: AsyncResult.ok(entry),
       manual_error: nil,
       project_id: project_id,
       mode: mode
     )}
  end

  def handle_async(:inspect, {:ok, {:error, reason}}, socket) do
    {:noreply, assign(socket, manual_result: nil, manual_error: error_words(reason))}
  end

  def handle_async(:inspect, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket,
       manual_result: nil,
       manual_error: "Ontic could not inspect that transcript. Try again."
     )}
  end

  def handle_async(:attach, {:ok, {:ok, %{thread: thread}}}, socket) do
    {:noreply,
     socket
     |> assign(open: false, attaching: nil, error: nil)
     |> push_navigate(to: "/chat/" <> thread.id)}
  end

  def handle_async(:attach, {:ok, {:error, {:refused, text}}}, socket) do
    {:noreply, assign(socket, attaching: nil, error: {:refused, text})}
  end

  def handle_async(:attach, {:ok, {:error, reason}}, socket) do
    {:noreply, assign(socket, attaching: nil, error: {:failed, error_words(reason)})}
  end

  def handle_async(:attach, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket,
       attaching: nil,
       error: {:failed, "Could not open that session as a thread. Try again."}
     )}
  end

  defp current_domain_filter do
    case DomainFocus.wall(DomainFocus.get()) do
      d when d in [:work, :personal] -> d
      _ -> nil
    end
  end

  defp load_sessions(socket) do
    domain = current_domain_filter()
    harnesses = if socket.assigns.harness == :all, do: @harnesses, else: [socket.assigns.harness]
    query = String.trim(socket.assigns.query)

    extra = Keyword.get(Ontic.Env.get(__MODULE__, []), :discover_opts, [])

    opts =
      [harnesses: harnesses, domain: domain, limit: 40]
      |> then(&if(query != "", do: Keyword.put(&1, :query, query), else: &1))
      |> Keyword.merge(extra)

    socket
    |> assign(entries: AsyncResult.loading())
    |> start_async(:discover, fn -> ExternalSessions.discover(opts) end)
  end

  defp attach_entry(socket, entry, opts) do
    socket = assign(socket, attaching: entry.session_id, error: nil)

    {:noreply,
     start_async(socket, :attach, fn ->
       Attach.attach_detailed(entry, opts)
     end)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        :if={@open}
        id={@id <> "-sheet"}
        width={:panel}
        desk={:dialog}
        detents={[:large]}
        pad={false}
        role="dialog"
        aria-labelledby={@id <> "-title"}
        close={JS.push("close", target: @myself)}
      >
        <header class="grid shrink-0 grid-cols-1 gap-3 border-b border-line px-4 pt-3 pb-3 text-left desk:pt-4">
          <div class="flex min-w-0 items-center gap-2">
            <h2
              id={@id <> "-title"}
              class="min-w-0 flex-1 text-body leading-body-sm font-semibold text-ink"
            >
              Import CLI session
            </h2>
            <.icon_button
              :if={@tab == "discover"}
              id={@id <> "-refresh"}
              icon="hero-arrow-path"
              label="Refresh sessions"
              phx-click="refresh"
              phx-target={@myself}
            />
            <.icon_button
              id={@id <> "-close"}
              icon="hero-x-mark"
              label="Close"
              phx-click="close"
              phx-target={@myself}
              class="-mr-2"
            />
          </div>
          <.segmented
            id={@id <> "-tabs"}
            label="Import method"
            value={@tab}
            name="tab"
            on_pick="tab"
            phx-target={@myself}
            size="sm"
            options={[
              %{value: "discover", label: "Recent CLI sessions"},
              %{value: "manual", label: "Path or ID"}
            ]}
          />
        </header>

        <div class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-3 overflow-y-auto overscroll-contain px-4 py-3 pb-safe-sheet text-left">
          <%= case @error do %>
            <% {:refused, text} -> %>
              <.refusal id={@id <> "-refused"}>{text}</.refusal>
            <% {:failed, text} -> %>
              <.failure
                id={@id <> "-failed"}
                failure={
                  %{
                    what: "Opening an external CLI session",
                    error: text,
                    at: DateTime.utc_now(),
                    modules: ["Ontic.ExternalSessions", "Ontic.ExternalSessions.Attach"]
                  }
                }
              >
                {text}
              </.failure>
            <% nil -> %>
          <% end %>

          <%= if @tab == "discover" do %>
            <.discover_tab
              id={@id}
              harness={@harness}
              query={@query}
              entries={@entries}
              attaching={@attaching}
              myself={@myself}
            />
          <% else %>
            <.manual_tab
              id={@id}
              manual_input={@manual_input}
              manual_result={@manual_result}
              manual_error={@manual_error}
              projects={@projects}
              project_id={@project_id}
              mode={@mode}
              attaching={@attaching}
              myself={@myself}
            />
          <% end %>
        </div>
      </.sheet>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :harness, :atom, required: true
  attr :query, :string, required: true
  attr :entries, :any, required: true
  attr :attaching, :string, default: nil
  attr :myself, :any, required: true

  defp discover_tab(assigns) do
    ~H"""
    <div class="grid min-w-0 grid-cols-1 gap-2.5">
      <form phx-change="filter_query" phx-submit="filter_query" phx-target={@myself}>
        <.input
          id={@id <> "-search"}
          name="query"
          type="search"
          value={@query}
          label="Filter sessions"
          placeholder="Search prompt, folder, or session ID"
          phx-debounce="180"
          autocomplete="off"
        />
      </form>
      <div
        role="group"
        aria-label="Filter by harness"
        class="flex min-w-0 flex-wrap items-center gap-1.5"
      >
        <.button
          id={@id <> "-harness-all"}
          type="button"
          size="xs"
          intent={:secondary}
          pressed={@harness == :all}
          phx-click="filter_harness"
          phx-value-harness="all"
          phx-target={@myself}
        >
          All
        </.button>
        <.button
          :for={h <- [:claude, :codex, :antigravity, :grok]}
          id={@id <> "-harness-#{h}"}
          type="button"
          size="xs"
          intent={:secondary}
          pressed={@harness == h}
          phx-click="filter_harness"
          phx-value-harness={h}
          phx-target={@myself}
        >
          <.harness_mark harness={h} class="size-3.5" />
          {harness_text(h)}
        </.button>
      </div>
    </div>

    <.async_result :let={entries} assign={@entries}>
      <:loading>
        <p id={@id <> "-loading"} class="flex items-center gap-2 py-4 text-meta text-graphite">
          <.spinner size="sm" /> Looking for CLI sessions
        </p>
      </:loading>
      <:failed :let={reason}>
        <.failure
          id={@id <> "-discover-failed"}
          failure={
            %{
              what: "Scanning local CLI sessions",
              error: reason,
              at: DateTime.utc_now(),
              modules: ["Ontic.ExternalSessions"]
            }
          }
        >
          {reason}
          <:retry>
            <.button size="sm" phx-click="refresh" phx-target={@myself}>Try again</.button>
          </:retry>
        </.failure>
      </:failed>

      <.empty_state
        :if={entries == []}
        id={@id <> "-empty"}
        icon="hero-command-line"
      >
        No CLI sessions match. Try Path or ID to open a transcript directly.
      </.empty_state>

      <ul
        :if={entries != []}
        id={@id <> "-list"}
        class="grid min-w-0 grid-cols-1 divide-y divide-line border-t border-line"
      >
        <li
          :for={{entry, i} <- Enum.with_index(entries)}
          id={@id <> "-row-#{i}"}
          class="grid min-w-0 grid-cols-1 gap-2 py-3"
        >
          <div class="flex min-w-0 items-start gap-2.5">
            <span class="mt-0.5 shrink-0">
              <.harness_mark harness={entry.harness} class="size-4" />
            </span>
            <div class="grid min-w-0 flex-1 grid-cols-1 gap-1">
              <p class="line-clamp-2 min-w-0 text-body-sm font-medium text-ink wrap-anywhere">
                {session_title(entry)}
              </p>
              <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5 text-caption text-graphite tabular-nums">
                <.lamp :if={entry.live?} kind="live" variant={:text}>Live</.lamp>
                <span :if={is_integer(entry.turn_count) && entry.turn_count > 0}>
                  {turn_words(entry.turn_count)}
                </span>
                <span :if={entry.project_guess} class="font-medium text-ink-2">
                  {entry.project_guess.name}
                </span>
                <span
                  :if={is_binary(entry.cwd) && entry.cwd != ""}
                  title={entry.cwd}
                  class="min-w-0 truncate font-mono"
                >
                  {Paths.condense(entry.cwd)}
                </span>
                <span :if={entry.modified_at}>{Stamp.stamp(entry.modified_at)}</span>
              </div>
            </div>
          </div>
          <div class="flex min-w-0 items-center justify-between gap-2 pl-6.5">
            <span class="min-w-0 truncate font-mono text-caption text-graphite">
              {short_id(entry.session_id)}
            </span>
            <%= if entry.already_imported_path do %>
              <.button
                id={@id <> "-open-existing-#{i}"}
                size="sm"
                intent={:secondary}
                navigate={entry.already_imported_path}
              >
                Open thread
              </.button>
            <% else %>
              <.button
                id={@id <> "-attach-#{i}"}
                type="button"
                size="sm"
                intent={:secondary}
                disabled={@attaching != nil}
                phx-click="attach"
                phx-value-index={i}
                phx-target={@myself}
                phx-disable-with="Opening"
              >
                Open in Ontic
              </.button>
            <% end %>
          </div>
        </li>
      </ul>
    </.async_result>
    """
  end

  attr :id, :string, required: true
  attr :manual_input, :string, required: true
  attr :manual_result, :any, default: nil
  attr :manual_error, :string, default: nil
  attr :projects, :list, required: true
  attr :project_id, :string, default: nil
  attr :mode, :string, required: true
  attr :attaching, :string, default: nil
  attr :myself, :any, required: true

  defp manual_tab(assigns) do
    selected_project =
      Enum.find(assigns.projects, &(&1.id == assigns.project_id))

    assigns = assign(assigns, selected_project: selected_project)

    ~H"""
    <div class="grid min-w-0 grid-cols-1 gap-3">
      <form
        id={@id <> "-manual-form"}
        phx-change="manual_change"
        phx-submit="manual_inspect"
        phx-target={@myself}
        class="grid min-w-0 grid-cols-1 gap-2.5"
      >
        <.input
          id={@id <> "-manual-source"}
          name="source"
          type="text"
          value={@manual_input}
          label="Transcript path or session ID"
          placeholder="/path/to/transcript.jsonl, .db file, or session ID"
          autocomplete="off"
        />
        <p :if={@manual_error} id={@id <> "-manual-error"} class="text-caption text-stuck-ink">
          {@manual_error}
        </p>
        <div class="flex justify-end">
          <.button
            id={@id <> "-manual-inspect"}
            type="submit"
            size="sm"
            intent={:secondary}
            phx-disable-with="Checking"
          >
            Inspect transcript
          </.button>
        </div>
      </form>

      <div :if={@manual_result} class="grid min-w-0 grid-cols-1 gap-3 border-t border-line pt-3">
        <.async_result :let={entry} assign={@manual_result}>
          <:loading>
            <p class="flex items-center gap-2 text-meta text-graphite">
              <.spinner size="sm" /> Checking transcript
            </p>
          </:loading>
          <div
            id={@id <> "-manual-preview"}
            class="grid min-w-0 grid-cols-1 gap-2 rounded-lg border border-line bg-shelf p-3"
          >
            <div class="flex min-w-0 items-center gap-2">
              <.harness_name harness={entry.harness} />
              <.lamp :if={entry.live?} kind="live" variant={:text}>Live</.lamp>
              <span
                :if={is_integer(entry.turn_count) && entry.turn_count > 0}
                class="text-caption text-graphite tabular-nums"
              >
                {turn_words(entry.turn_count)}
              </span>
            </div>
            <p class="line-clamp-2 min-w-0 text-body-sm font-medium text-ink wrap-anywhere">
              {session_title(entry)}
            </p>
            <p
              :if={is_binary(entry.cwd) && entry.cwd != ""}
              title={entry.cwd}
              class="min-w-0 truncate font-mono text-caption text-graphite"
            >
              {Paths.condense(entry.cwd)}
            </p>
            <p :if={!entry.resumable?} class="text-caption text-graphite">
              This file sits outside a harness home, so Ontic continues it with a handoff.
            </p>
          </div>

          <div class="grid min-w-0 grid-cols-1 gap-3">
            <div class="grid min-w-0 grid-cols-1 gap-1.5">
              <p class="text-meta font-semibold text-graphite">Project</p>
              <.menu id={@id <> "-project-menu"} label="Project">
                <:trigger
                  label="Project"
                  chevron="hero-chevron-down-micro"
                  class="flex min-h-(--o-control-sm) w-full items-center justify-between gap-2 rounded-md border border-edge bg-canvas px-3 text-meta text-ink hover:bg-hover max-desk:min-h-(--o-hit)"
                >
                  <span class="min-w-0 truncate">
                    {if @selected_project, do: @selected_project.name, else: "No project (standalone)"}
                  </span>
                </:trigger>
                <:item
                  id={@id <> "-project-none"}
                  checked={is_nil(@project_id)}
                  on_pick={JS.push("manual_project", value: %{project_id: ""}, target: @myself)}
                >
                  No project (standalone)
                </:item>
                <:item
                  :for={project <- @projects}
                  id={@id <> "-project-" <> project.slug}
                  checked={@project_id == project.id}
                  on_pick={
                    JS.push("manual_project", value: %{project_id: project.id}, target: @myself)
                  }
                >
                  <span class="min-w-0 truncate">{project.name}</span>
                  <.domain_tag :if={project.domain} domain={project.domain} class="ml-auto shrink-0" />
                </:item>
              </.menu>
            </div>

            <div class="grid min-w-0 grid-cols-1 gap-1.5">
              <p class="text-meta font-semibold text-graphite">Continuation mode</p>
              <.segmented
                id={@id <> "-mode-segment"}
                label="Continuation mode"
                value={@mode}
                name="mode"
                on_pick="manual_mode"
                phx-target={@myself}
                size="sm"
                options={[
                  %{value: "native", label: "Native resume", disabled: !entry.resumable?},
                  %{value: "handoff", label: "Handoff"}
                ]}
              />
              <p class="text-caption text-graphite">
                <%= if @mode == "native" do %>
                  Resumes this CLI session directly in its original harness.
                <% else %>
                  Starts a fresh session carrying a handoff from this transcript.
                <% end %>
              </p>
            </div>

            <div class="flex justify-end gap-2">
              <%= if entry.already_imported_path do %>
                <.button
                  id={@id <> "-manual-existing"}
                  size="sm"
                  intent={:primary}
                  navigate={entry.already_imported_path}
                >
                  Open existing thread
                </.button>
              <% else %>
                <.button
                  id={@id <> "-manual-attach"}
                  type="button"
                  size="sm"
                  intent={:primary}
                  disabled={@attaching != nil}
                  phx-click="attach_manual"
                  phx-target={@myself}
                  phx-disable-with="Opening"
                >
                  Open in Ontic
                </.button>
              <% end %>
            </div>
          </div>
        </.async_result>
      </div>
    </div>
    """
  end

  defp session_title(%{first_prompt: text}) when is_binary(text) and text != "", do: text

  defp session_title(%{cwd: cwd, harness: harness}) when is_binary(cwd) and cwd != "" do
    "#{harness_text(harness)} in #{Path.basename(cwd)}"
  end

  defp session_title(%{harness: harness, session_id: id}) do
    "#{harness_text(harness)} #{short_id(id)}"
  end

  defp short_id(id) when is_binary(id) do
    if String.length(id) > 14 do
      String.slice(id, 0, 6) <> "…" <> String.slice(id, -4, 4)
    else
      id
    end
  end

  defp short_id(_), do: ""

  defp turn_words(1), do: "1 turn"
  defp turn_words(n), do: "#{n} turns"

  defp error_words(:empty_input), do: "Enter a transcript path or session ID."
  defp error_words(:invalid_input), do: "That does not look like a file path or session ID."
  defp error_words(:invalid_path), do: "Use an absolute or home-relative file path."
  defp error_words(:unsupported_extension), do: "Choose a JSONL or SQLite transcript file."
  defp error_words(:forbidden_path), do: "Ontic will not read files inside protected folders."
  defp error_words(:not_found), do: "Ontic could not find a transcript with that path or ID."

  defp error_words(:domain_refused),
    do: "This host runs work only, so personal sessions stay off."

  defp error_words(:unrecognized_format), do: "Ontic could not recognize that transcript format."

  defp error_words(_reason),
    do: "Ontic could not open that session. Check the path and try again."
end
