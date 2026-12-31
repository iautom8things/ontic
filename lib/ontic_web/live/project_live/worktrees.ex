defmodule OnticWeb.ProjectLive.Worktrees do
  @moduledoc """
  The project's Worktrees tab, `?tab=worktrees` (ontic.worktrees.project_tab):
  the primary checkout and each linked worktree of the project's repo
  (`Ontic.Worktrees.Inventory.for_project/1`), each with its branch or
  short sha, its folder, Locked and Detached when they apply, what
  changed and how far it is ahead or behind, the threads and workers in
  it and their PRs.

    * New thread here opens a thread bound to that checkout and lands in it.
    * New worktree takes a branch name. A branch checked out in one of the
      worktrees opens a thread there. Any other gets a thread bound to it while
      `Ontic.Jobs.WorktreeCreate` makes the worktree; the row reads Setting
      up until the job broadcasts on `Ontic.Threads.worktree_topic/1`, then
      the thread shows under its worktree.
    * A setup that failed shows its words with Diagnose and Archive thread.
    * Remove runs `Ontic.Worktrees.remove/2` on a linked worktree. While a
      session runs there it reads End session and remove. When git keeps it
      because of changes, the row says so and offers Remove and lose its
      changes, the owner's irreversible call.

  `OnticWeb.ProjectLive` calls `load/1` from its tab load. This module
  attaches its own hooks once per page: "wt-" events, the topic's
  messages and the status read, which runs in `start_async/3` so git never
  holds the page.
  """
  use OnticWeb, :html

  import Phoenix.LiveView,
    only: [attach_hook: 4, connected?: 1, put_flash: 3, push_navigate: 2, start_async: 3]

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.{Threads, Worktrees}
  alias Ontic.Worktrees.{Inventory, Status}
  alias OnticWeb.WorktreeComponents

  @doc "Reads the tab's worktrees asynchronously and starts the status read. Hooks attach on the first call."
  def load(%{assigns: %{project: project}} = socket) do
    socket = hook(socket)

    previous =
      socket.assigns[:wt] ||
        %{
          state: :loading,
          rows: [],
          pending: [],
          form: branch_form(""),
          refused: %{},
          error: nil,
          status: nil
        }

    socket = Phoenix.Component.assign(socket, :wt, previous)

    if connected?(socket) do
      start_async(socket, :wt_inventory, fn -> Inventory.for_project(project) end)
    else
      socket
    end
  end

  defp load_sync(%{assigns: %{project: project}} = socket) do
    socket = hook(socket)
    apply_inventory(socket, Inventory.for_project(project))
  end

  defp apply_inventory(socket, result) do
    previous =
      socket.assigns[:wt] ||
        %{form: branch_form(""), refused: %{}, error: nil}

    wt =
      case result do
        {:ok, %{repo: repo, rows: rows, pending: pending}} ->
          Map.merge(previous, %{
            state: :ok,
            repo: repo,
            rows: rows,
            pending: pending,
            status: nil
          })

        {:error, :no_repo} ->
          Map.merge(previous, %{state: :no_repo, rows: [], pending: [], status: %{}})
      end

    socket = Phoenix.Component.assign(socket, :wt, wt)

    if wt.state == :ok and connected?(socket) do
      paths = Enum.map(wt.rows, & &1.entry.path)
      start_async(socket, :wt_status, fn -> Status.read_all(paths) end)
    else
      socket
    end
  end

  defp hook(socket) do
    if socket.private[:wt_hooked] do
      socket
    else
      if connected?(socket),
        do:
          Phoenix.PubSub.subscribe(
            Ontic.PubSub,
            Threads.worktree_topic(socket.assigns.project.id)
          )

      socket
      |> Phoenix.LiveView.put_private(:wt_hooked, true)
      |> attach_hook(:worktrees, :handle_event, &handle_event/3)
      |> attach_hook(:worktrees, :handle_info, &handle_info/2)
      |> attach_hook(:worktrees, :handle_async, &handle_async/3)
    end
  end

  defp branch_form(branch), do: to_form(%{"branch" => branch}, as: :worktree)

  ## Hooks

  @doc false
  def handle_event("wt-validate", %{"worktree" => %{"branch" => branch}}, socket),
    do: {:halt, update_wt(socket, form: branch_form(branch), error: nil)}

  def handle_event("wt-new", %{"worktree" => %{"branch" => branch}}, socket) do
    branch = String.trim(branch)

    case Threads.create_in_worktree(socket.assigns.project, {:new, branch}, %{}, by: :owner) do
      {:ok, %{worktree_state: :ready} = thread} ->
        thread_changed(thread)
        {:halt, push_navigate(socket, to: "/chat/" <> thread.id)}

      {:ok, thread} ->
        thread_changed(thread)

        {:halt,
         socket
         |> update_wt(form: branch_form(""), error: nil)
         |> load_sync()
         |> put_flash(
           :info,
           "Setting up #{branch}. Its thread opens here once the worktree is ready."
         )}

      {:error, reason} ->
        {:halt, update_wt(socket, form: branch_form(branch), error: words(reason))}
    end
  end

  def handle_event("wt-thread", %{"path" => path}, socket) do
    with %{} <- row(socket, path),
         {:ok, thread} <-
           Threads.create_in_worktree(socket.assigns.project, path, %{}, by: :owner) do
      thread_changed(thread)
      {:halt, push_navigate(socket, to: "/chat/" <> thread.id)}
    else
      {:error, reason} -> {:halt, put_flash(socket, :error, words(reason))}
      nil -> {:halt, load_sync(socket)}
    end
  end

  def handle_event("wt-remove", %{"path" => path} = params, socket) do
    opts = [force: params["force"] == "true", end_sessions: params["end"] == "true"]

    case row(socket, path) do
      %{entry: %{primary?: false} = entry} ->
        case Worktrees.remove(path, opts) do
          :ok ->
            {:halt,
             socket
             |> update_wt(refused: Map.delete(socket.assigns.wt.refused, path))
             |> load_sync()
             |> put_flash(:info, "Removed the worktree #{entry.name}. Its branch stays.")}

          {:error, text} ->
            {:halt,
             socket
             |> update_wt(refused: Map.put(socket.assigns.wt.refused, path, text))
             |> load_sync()}
        end

      _primary_or_gone ->
        {:halt, load_sync(socket)}
    end
  end

  def handle_event("wt-archive", %{"thread" => id}, socket) do
    case Enum.find(socket.assigns.wt.pending, &(&1.id == id)) do
      nil ->
        {:halt, load_sync(socket)}

      thread ->
        {:ok, thread} = Threads.archive(thread)
        thread_changed(thread)
        {:halt, load_sync(socket)}
    end
  end

  def handle_event(_event, _params, socket), do: {:cont, socket}

  @doc false
  def handle_info({:thread_worktree, _id, _state}, socket) do
    if socket.assigns[:tab] == "worktrees",
      do: {:halt, load(socket)},
      else: {:halt, socket}
  end

  def handle_info(_message, socket), do: {:cont, socket}

  @doc false
  def handle_async(:wt_inventory, {:ok, result}, socket),
    do: {:halt, apply_inventory(socket, result)}

  def handle_async(:wt_inventory, {:exit, _reason}, socket),
    do: {:halt, apply_inventory(socket, {:error, :no_repo})}

  def handle_async(:wt_status, {:ok, status}, socket),
    do: {:halt, update_wt(socket, status: status)}

  def handle_async(:wt_status, {:exit, _reason}, socket),
    do: {:halt, update_wt(socket, status: %{})}

  def handle_async(_name, _result, socket), do: {:cont, socket}

  defp update_wt(socket, changes),
    do: Phoenix.Component.assign(socket, :wt, Map.merge(socket.assigns.wt, Map.new(changes)))

  # Only a worktree the tab listed can be acted on, never a path from the page.
  defp row(socket, path), do: Enum.find(socket.assigns.wt.rows, &(&1.entry.path == path))

  defp thread_changed(thread) do
    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.Agents.Presence.topic(),
      {:thread_changed, {:thread, thread.id}}
    )
  end

  defp words(reason), do: OnticWeb.Live.Shell.thread_error(reason)

  ## Rendering

  attr :wt, :map, required: true
  attr :project, :map, required: true
  attr :lead, :map, default: nil

  attr :instance, :string,
    default: nil,
    doc: "the linked machine that has them (OnticWeb.ProjectLive.LinkedWorktrees)"

  attr :at, :string, default: "", doc: "stands before each id, beside the tab of another machine"
  attr :target, :any, default: nil, doc: "the component that takes the taps, for the page nil"

  def tab(assigns) do
    assigns =
      assign(assigns,
        mark: assigns.lead && lead_mark(assigns.lead, assigns.instance),
        busy: assigns.wt[:doing] != nil
      )

    ~H"""
    <section
      id={@at <> "worktrees"}
      aria-labelledby="tab-worktrees"
      class="grid max-w-(--o-layout-column) grid-cols-1 gap-6"
    >
      <p
        :if={@wt.state == :loading}
        id={@at <> "worktrees-loading"}
        class="flex items-center gap-2 px-1 text-body-sm text-graphite"
      >
        <.spinner size="sm" /> Reading worktrees
      </p>

      <.empty_state
        :if={@wt.state == :no_repo}
        id={@at <> "worktrees-no-repo"}
        icon="hero-code-bracket"
      >
        This project has no git repo in its domain yet. Track its repo from Projects, and its worktrees show here.
      </.empty_state>

      <%= if @wt.state == :ok do %>
        <ul id={@at <> "worktrees-list"} class="grid grid-cols-1 divide-y divide-line">
          <li
            :for={row <- @wt.rows}
            id={@at <> "worktree-" <> slug(row.entry)}
            data-path={row.entry.path}
            class="grid grid-cols-1 gap-2 py-3"
          >
            <.worktree_row
              row={row}
              at={@at}
              target={@target}
              repo={@wt[:repo]}
              instance={@instance}
              busy={@busy}
              status={@wt.status && Map.get(@wt.status, row.entry.path, :unknown)}
              refused={@wt.refused[row.entry.path]}
              lead={@lead}
              mark={@mark}
            />
          </li>
        </ul>

        <ul :if={@wt.pending != []} id={@at <> "worktrees-pending"} class="grid grid-cols-1 gap-2">
          <li :for={thread <- @wt.pending} id={@at <> "worktree-pending-" <> thread.id}>
            <p
              :if={thread.worktree_state == :pending}
              class="flex min-h-(--o-hit) items-center gap-2 text-body-sm text-ink-2"
            >
              <.spinner size="sm" /> Setting up
              <WorktreeComponents.badge name={thread.worktree_branch} />
            </p>
            <.failure
              :if={thread.worktree_state == :failed}
              id={@at <> "worktree-failed-" <> thread.id}
              failure={if @instance, do: %{}, else: failure(thread, @project)}
              linked={@instance != nil}
            >
              <:title>
                <WorktreeComponents.badge name={thread.worktree_branch} />
              </:title>
              {thread.worktree_error}
              <:retry>
                <.button
                  id={@at <> "worktree-archive-" <> thread.id}
                  type="button"
                  size="sm"
                  phx-click="wt-archive"
                  phx-target={@target}
                  phx-value-thread={thread.id}
                  disabled={@busy}
                >
                  <.icon name="hero-archive-box-mini" class="size-4" /> Archive thread
                </.button>
              </:retry>
            </.failure>
          </li>
        </ul>

        <.form
          for={@wt.form}
          id={@at <> "worktree-new"}
          phx-change="wt-validate"
          phx-submit="wt-new"
          phx-target={@target}
          class="grid grid-cols-1 gap-3 rounded-xl border border-line p-4"
        >
          <h2 class="text-body-sm font-semibold text-ink">New worktree</h2>
          <.input
            field={@wt.form[:branch]}
            id={@at <> "worktree_branch"}
            label="Branch"
            placeholder="feat/my-change"
            autocomplete="off"
            required
          />
          <.refusal :if={@wt.error} id={@at <> "worktree-new-refused"}>{@wt.error}</.refusal>
          <p class="text-meta text-graphite">
            Ontic opens the branch, or makes it when it is new, and starts a thread in it.
          </p>
          <div>
            <.button
              id={@at <> "worktree-new-submit"}
              type="submit"
              phx-disable-with="Setting up"
              disabled={@busy}
            >
              Make worktree
            </.button>
          </div>
        </.form>
      <% end %>
    </section>
    """
  end

  attr :row, :map, required: true
  attr :at, :string, required: true
  attr :target, :any, required: true
  attr :repo, :string, required: true, doc: "nil for a linked machine, which sends the folder"
  attr :instance, :string, required: true
  attr :busy, :boolean, required: true
  attr :status, :any, required: true
  attr :refused, :string, default: nil
  attr :lead, :map, default: nil
  attr :mark, :any, default: nil

  defp worktree_row(assigns) do
    assigns = assign(assigns, entry: assigns.row.entry, id: slug(assigns.row.entry))

    ~H"""
    <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
      <WorktreeComponents.badge
        id={@at <> "worktree-name-" <> @id}
        name={@entry.branch || @entry.sha || @entry.name}
        size="body"
      />
      <.lamp :if={@entry.primary?} variant={:text}>Main checkout</.lamp>
      <.lamp :if={@entry.branch == nil} id={@at <> "worktree-detached-" <> @id} variant={:text}>
        Detached
      </.lamp>
      <.lamp :if={@entry.locked?} id={@at <> "worktree-locked-" <> @id} variant={:text}>Locked</.lamp>
      <.pr_chip :for={pr <- @row.prs} pr={pr} at={@at} />
    </div>
    <p class="font-mono text-meta wrap-anywhere text-graphite">
      {@entry[:folder] || relative(@entry.path, @repo)}
    </p>
    <p id={@at <> "worktree-status-" <> @id} class="min-h-5 text-meta text-ink-2">
      {status_text(@status)}
    </p>

    <ul :if={@row.threads != [] or @row.workers != []} class="grid grid-cols-1">
      <li :for={thread <- @row.threads}>
        <.link
          navigate={chat(@instance, thread.id)}
          id={@at <> "worktree-thread-" <> thread.id}
          class="flex min-h-(--o-hit) items-center gap-2.5 rounded-md px-2 py-1.5 text-body-sm text-ink hover:bg-hover"
        >
          <.agent_mark :if={@mark} mark={@mark} size={24} />
          <span class="min-w-0 flex-1 truncate font-semibold">
            {Threads.Thread.display_title(thread.title) || (@lead && @lead.name) || "Thread"}
          </span>
          <.harness_mark :if={thread.harness} harness={thread.harness} />
        </.link>
      </li>
      <li :for={worker <- @row.workers}>
        <.link
          navigate={chat(@instance, worker.ticket_ref)}
          id={@at <> "worktree-worker-" <> worker.ticket_ref}
          class="flex min-h-(--o-hit) items-center gap-2.5 rounded-md px-2 py-1.5 text-body-sm text-ink hover:bg-hover"
        >
          <.agent_mark mark={worker_mark(worker)} size={24} />
          <span class="min-w-0 flex-1 truncate font-semibold">
            {worker.title || worker.ticket_ref}
          </span>
          <span class="shrink-0 text-meta text-graphite">{worker.ticket_ref}</span>
        </.link>
      </li>
    </ul>

    <div class="flex flex-wrap items-center gap-2">
      <.button
        id={@at <> "worktree-new-thread-" <> @id}
        type="button"
        size="sm"
        phx-click="wt-thread"
        phx-target={@target}
        phx-value-path={@entry.path}
        disabled={@busy}
      >
        <.icon name="hero-pencil-square-mini" class="size-4" /> New thread here
      </.button>
      <.button
        :if={Map.get(@row, :removable?, not @entry.primary?)}
        id={@at <> "worktree-remove-" <> @id}
        type="button"
        size="sm"
        intent={:tertiary}
        phx-click="wt-remove"
        phx-target={@target}
        phx-value-path={@entry.path}
        phx-value-end={@row.live? && "true"}
        disabled={@busy}
      >
        <.icon name="hero-trash-mini" class="size-4" />
        {if @row.live?, do: "End session and remove", else: "Remove worktree"}
      </.button>
    </div>
    <.refusal :if={@refused} id={@at <> "worktree-refused-" <> @id}>
      {@refused}
      <span class="mt-2 block">
        <.button
          id={@at <> "worktree-force-" <> @id}
          type="button"
          size="sm"
          intent={:irreversible}
          phx-click="wt-remove"
          phx-target={@target}
          phx-value-path={@entry.path}
          phx-value-force="true"
          disabled={@busy}
        >
          Remove and lose its changes
        </.button>
      </span>
    </.refusal>
    """
  end

  attr :pr, :map, required: true
  attr :at, :string, required: true

  defp pr_chip(assigns) do
    ~H"""
    <.link
      href={"https://github.com/#{@pr.repo_slug}/pull/#{@pr.pr_number}"}
      target="_blank"
      rel="noopener"
      id={@at <> "worktree-pr-#{@pr.id}"}
      class="inline-flex min-h-(--o-control-sm) items-center gap-1.5 rounded-md px-1.5 text-meta text-ink-2 hover:bg-hover hover:text-ink"
    >
      PR {@pr.pr_number}
      <.lamp :if={@pr.checks_state == :failure} kind="stuck" variant={:text}>Checks failed</.lamp>
      <.lamp :if={@pr.checks_state == :success} kind="done" variant={:text}>Checks passed</.lamp>
    </.link>
    """
  end

  defp chat(nil, id), do: "/chat/" <> id
  defp chat(instance, id), do: Ontic.Fleet.Remote.thread_path(instance, id)

  # A linked machine sends its marks ready to draw.
  defp lead_mark(lead, nil), do: Ontic.Agents.Icon.mark_for(lead)
  defp lead_mark(lead, _instance), do: lead[:mark]

  defp worker_mark(%Ontic.Workers.Worker{} = worker), do: Ontic.Agents.Icon.mark_for(worker)
  defp worker_mark(%{mark: mark}), do: mark

  # A DOM id from the worktree's folder name.
  defp slug(entry), do: entry.name |> String.replace(~r/[^A-Za-z0-9_-]/, "-")

  # The folder beside or under the primary checkout's parent.
  defp relative(path, repo), do: Path.relative_to(path, Path.dirname(repo))

  defp status_text(nil), do: "Checking for changes"
  defp status_text(:unknown), do: ""

  defp status_text(%{dirty: dirty, ahead: ahead, behind: behind}) do
    changed =
      case dirty do
        0 -> "No changes"
        1 -> "1 changed file"
        n -> "#{n} changed files"
      end

    [changed, ahead > 0 && "#{ahead} ahead", behind > 0 && "#{behind} behind"]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  defp failure(thread, project) do
    %{
      what: "Setting up the worktree #{thread.worktree_branch}",
      error: thread.worktree_error,
      at: thread.updated_at,
      records: [{"project", project.slug}, {"thread", thread.id}],
      modules: ["Ontic.Jobs.WorktreeCreate", "Ontic.Worktrees"]
    }
  end
end
