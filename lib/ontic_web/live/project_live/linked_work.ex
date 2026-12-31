defmodule OnticWeb.ProjectLive.LinkedWork do
  @moduledoc """
  What the Work and Board tabs of a project on a linked machine have beside its workers and
  tickets (ontic.web.project.req.linked_project_work): pull requests, commitments, proposals,
  watches and routines, and what the owner can do with its boards.

  The pull requests come from what the machine last sent. The rest is asked when one of the two
  tabs opens and again when the machine sends something new (`OnticWeb.LinkedProjects`,
  `OnticWeb.LinkedSchedules`). What stands there stays until the next answer.

  Nothing is asked for a project that is only shared with this machine: its page shows what the
  owner opened and no more.
  """
  use OnticWeb, :html

  import OnticWeb.Components.ThreadTrustComponents,
    only: [work_commitments: 1, work_guards: 1, work_pull_requests: 1]

  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3, start_async: 3]

  alias Ontic.Fleet.Remote
  alias OnticWeb.Components.WatchPrSheet
  alias OnticWeb.{LinkedProjects, LinkedSchedules, PrWatchView}

  @commitment_acts %{
    "pm-undo" => "undo",
    "retry_commitment" => "retry",
    "resolve_commitment" => "done"
  }
  @board_acts ~w(sync_board link_board unlink_board add_board)

  def new, do: %{found: nil, guards: nil, silent: [], doing: nil, watching?: false}

  @doc "Reads them when the project there was read. Another read is on its way at most once."
  def read(%{assigns: %{instance: name, slug: slug, tab: tab, project: %{} = project}} = socket) do
    if connected?(socket) and LinkedProjects.whole?(project) do
      start_async(socket, :linked_work, fn ->
        # The Board has no watches or routines.
        {LinkedProjects.read(name, slug), if(tab == "work", do: schedules(name, project))}
      end)
    else
      socket
    end
  end

  def read(socket), do: socket

  # The list there goes by the link's domains, so it can lack those of a project shared as a whole.
  defp schedules(name, %{"shared" => true}),
    do: {:error, "Watches and routines of this project are on #{name}. Open them there."}

  defp schedules(name, _project), do: LinkedSchedules.read(name)

  def answered(%{assigns: %{slug: slug, work: work}} = socket, {:ok, {found, schedules}}) do
    {found, why} = kept(found, work.found)
    {guards, why_not} = schedules |> guards(slug, socket.assigns.instance) |> kept(work.guards)
    silent = Enum.uniq(for words <- [why, why_not], words != nil, do: words)
    change(socket, found: found, guards: guards, silent: silent)
  end

  def answered(socket, {:exit, _reason}), do: socket

  defp kept(nil, before), do: {before, nil}
  defp kept({:ok, new}, _before), do: {new, nil}
  defp kept({:older, new, why}, _before), do: {new, why}
  defp kept({:gone, why}, _before), do: {nil, why}
  defp kept({:error, why}, before), do: {before, why}

  # A command routine has no row on the Work tab of a project here either.
  defp guards({:ok, %{watches: watches, routines: routines}}, slug, name) do
    its = for row <- watches ++ routines, match?(%{slug: ^slug}, row.project), do: row

    guards = %{
      watches: for(%{watch: watch} <- its, do: watch),
      routines: for(%{schedule: _} = row <- its, do: row)
    }

    if Enum.any?(watches ++ routines, &(&1.project == :unknown)),
      do:
        {:older, guards,
         "#{name} runs an older Ontic, which does not say which watches and routines are this project's. Update it there."},
      else: {:ok, guards}
  end

  defp guards(error, _slug, _name), do: error

  defp change(socket, changes), do: update(socket, :work, &Map.merge(&1, Map.new(changes)))

  ## What the owner does

  def handle_event("watch-linked-pr", _params, socket), do: change(socket, watching?: true)

  def handle_event("linked-board", %{"act" => act, "id" => id}, socket) when act in @board_acts,
    do: ask(socket, act, id)

  def handle_event(event, %{"id" => id}, socket) when is_map_key(@commitment_acts, event),
    do: ask(socket, @commitment_acts[event], id)

  def handle_event(_event, _params, socket), do: socket

  # One at a time. A second tap does nothing.
  defp ask(%{assigns: %{instance: name, slug: slug, work: %{doing: nil}}} = socket, act, id) do
    socket
    |> change(doing: {act, id})
    |> start_async(:linked_act, fn -> LinkedProjects.act(name, slug, act, id) end)
  end

  defp ask(socket, _act, _id), do: socket

  def done(socket, answer) do
    {kind, words} =
      case answer do
        {:ok, {:ok, said}} -> {:info, said}
        {:ok, {:error, why}} -> {:error, why}
        {:exit, _why} -> {:error, "That did not work. Look again."}
      end

    socket |> change(doing: nil) |> put_flash(kind, words)
  end

  def watched(socket, %{repo_slug: repo, pr_number: number}) do
    socket |> change(watching?: false) |> put_flash(:info, "Watching #{repo} ##{number}.")
  end

  def not_watching(socket), do: change(socket, watching?: false)

  ## Work

  attr :work, :map, required: true
  attr :instance, :string, required: true
  attr :slug, :string, required: true
  attr :name, :string, required: true
  attr :repo, :string, required: true
  attr :lead, :map, required: true

  def tab(assigns) do
    groups = PrWatchView.linked_project([{assigns.instance, assigns.slug}], assigns.repo)

    assigns =
      assign(assigns,
        groups: PrWatchView.in_order(groups),
        page: Remote.project_path(assigns.instance, assigns.slug),
        now: DateTime.utc_now()
      )

    ~H"""
    <div id="linked-work" class="grid min-w-0 grid-cols-1 gap-6">
      <.work_pull_requests groups={@groups} project={@name} page={@page}>
        <:actions>
          <.button id="linked-work-prs" size="xs" intent={:tertiary} navigate={~p"/prs"}>
            View all
          </.button>
          <.button
            :if={@work.found && @work.found.watcher}
            id="linked-work-watch-pr"
            size="xs"
            intent={:tertiary}
            phx-click="watch-linked-pr"
          >
            Watch PR
          </.button>
        </:actions>
      </.work_pull_requests>
      <.silent work={@work} />
      <p
        :if={@work.found == nil and @work.guards == nil and @work.silent == []}
        id="linked-work-loading"
        class="flex items-center gap-2 text-body-sm text-graphite"
      >
        <.spinner size="sm" /> Asking {@instance} for commitments, watches and routines.
      </p>
      <.work_commitments
        :if={@work.found}
        commitments={@work.found.commitments}
        proposals={@work.found.proposals}
        page={@page}
        linked={@instance}
      />
      <.work_guards
        :if={@work.guards}
        watches={@work.guards.watches}
        routines={@work.guards.routines}
        project={@name}
        now={@now}
      />
      <.live_component
        :if={@work.watching?}
        module={WatchPrSheet}
        id="linked-watch-pr"
        show_trigger={false}
        desk={:dialog}
        linked={
          %{
            instance: @instance,
            target: @work.found.watcher,
            kind: :agent,
            name: if(@lead, do: @lead.name, else: "The PM"),
            mark: (@lead && @lead[:mark]) || :unknown
          }
        }
      />
    </div>
    """
  end

  attr :work, :map, required: true

  @doc "Why something of that machine is missing or old, a sentence each."
  def silent(assigns) do
    ~H"""
    <p
      :for={{why, i} <- Enum.with_index(@work.silent)}
      id={"linked-silent-#{i}"}
      class="text-body-sm text-ink"
    >
      {why}
    </p>
    """
  end

  ## Board

  attr :work, :map, required: true

  @doc "What the owner can add to the boards there."
  def board_actions(assigns) do
    ~H"""
    <div
      :if={@work.found && (@work.found.linkable != [] or @work.found.unlisted != [])}
      id="linked-board-actions"
      class="flex flex-wrap items-center gap-2"
    >
      <h2 class="mr-auto text-body font-semibold text-ink">Boards</h2>
      <.menu :if={@work.found.linkable != []} id="linked-board-link" label="Link a board">
        <:trigger
          label="Link board"
          chevron="hero-chevron-down-micro"
          class="inline-flex min-h-(--o-control-sm) items-center gap-1.5 rounded-md border border-edge px-3 text-meta font-semibold text-ink transition-colors duration-(--o-dur-fast) hover:bg-hover aria-expanded:bg-hover max-desk:min-h-(--o-hit)"
        >
          <.icon name="hero-link-mini" class="size-4" /> Link board
        </:trigger>
        <:item
          :for={board <- @work.found.linkable}
          id={"linked-board-link-" <> board.slug}
          on_pick={JS.push("linked-board", value: %{act: "link_board", id: board.slug})}
        >
          <OnticWeb.Glyphs.kind_glyph kind={:ticket} class="size-4 shrink-0" />
          <span class="min-w-0 wrap-anywhere">{board.name}</span>
          <.domain_tag :if={board.domain} domain={board.domain} />
        </:item>
      </.menu>
      <.button
        :for={{name, i} <- Enum.with_index(@work.found.unlisted)}
        id={"linked-board-add-#{i}"}
        size="sm"
        phx-click="linked-board"
        phx-value-act="add_board"
        phx-value-id={name}
        disabled={@work.doing != nil}
      >
        <.icon name="hero-plus-mini" class="size-4" /> Add {name}
      </.button>
    </div>
    """
  end

  attr :work, :map, required: true
  attr :board, :string, required: true, doc: "its slug there"

  @doc "Sync, and Unlink for a board that the owner linked by hand."
  def board_buttons(assigns) do
    assigns =
      assign(assigns,
        known:
          assigns.work.found && Enum.find(assigns.work.found.boards, &(&1.slug == assigns.board))
      )

    ~H"""
    <.button
      :if={@known}
      id={"linked-board-sync-" <> @board}
      size="sm"
      intent={:tertiary}
      phx-click="linked-board"
      phx-value-act="sync_board"
      phx-value-id={@board}
      disabled={@work.doing != nil}
    >
      {if @work.doing == {"sync_board", @board}, do: "Syncing", else: "Sync"}
    </.button>
    <.button
      :if={@known && @known.linked?}
      id={"linked-board-unlink-" <> @board}
      size="sm"
      intent={:tertiary}
      phx-click="linked-board"
      phx-value-act="unlink_board"
      phx-value-id={@board}
      disabled={@work.doing != nil}
    >
      Unlink
    </.button>
    """
  end
end
