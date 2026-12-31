defmodule OnticWeb.ProjectLive.ReposThere do
  @moduledoc """
  The repositories of linked machines on Projects (ontic.web.project.req.linked_repos): those that
  no project there tracks, below the projects of other machines.

  Each machine is asked in its own task when the page opens and on Refresh, so a slow one holds up
  nobody. A row opens the sheet that a repository here has, and its buttons work on that machine.
  A tap goes there once.
  """
  use OnticWeb, :html

  import OnticWeb.ProjectComponents, only: [domain_label: 1]
  import OnticWeb.ShellComponents, only: [badge: 1]
  import Phoenix.LiveView, only: [connected?: 1, push_navigate: 2, put_flash: 3, start_async: 3]

  alias OnticWeb.{Glyphs, LinkedRepos}

  @cap 15

  def new, do: %{found: %{}, silent: %{}, busy: nil, all?: false, sheet: nil}

  @doc "Asks every linked machine for its repositories. What it said before stays until it answers."
  def read(socket) do
    if connected?(socket) do
      machines = LinkedRepos.machines()
      silent = for {name, why} <- machines, why != nil, into: %{}, do: {name, why}
      names = for {name, nil} <- machines, do: name
      state = socket.assigns.repos_there

      socket =
        change(socket,
          silent: silent,
          found: Map.take(state.found, Enum.map(machines, &elem(&1, 0)))
        )

      Enum.reduce(names, socket, fn name, socket ->
        start_async(socket, {:repos_there, {:list, name}}, fn -> LinkedRepos.read(name) end)
      end)
    else
      socket
    end
  end

  @doc "The repositories of all of them that this machine does not have itself."
  def repos(%{assigns: assigns}) do
    rows = assigns.projects ++ assigns.archived_projects ++ assigns.catalog
    here = MapSet.new(rows, & &1.repo_key)

    for {_name, repos} <- Enum.sort(assigns.repos_there.found),
        repo <- repos,
        repo.key == nil or repo.key not in here,
        do: repo
  end

  @doc "Opens the sheet of one, with what the row knows at once and the rest once it is there."
  def open(socket, machine, id) do
    entry = Enum.find(socket.assigns.repos_there.found[machine] || [], &(&1.id == id))
    sheet = entry && %{entry: entry, there: machine, facts: nil, more: 0}

    socket = socket |> change(sheet: {machine, id}) |> assign(repo_sheet: sheet, starter: nil)

    if connected?(socket),
      do:
        start_async(socket, {:repos_there, {:sheet, machine, id}}, fn ->
          LinkedRepos.open(machine, id)
        end),
      else: socket
  end

  @doc "Forgets the sheet that was asked for, so a late answer opens none."
  def close(socket), do: change(socket, sheet: nil)

  def handle_event("show-all-repos-there", _params, socket), do: change(socket, all?: true)

  def handle_event(event, %{"on" => machine, "id" => id}, socket) do
    if socket.assigns.repos_there.busy do
      socket
    else
      asked = {:act, if(event == "chat-repo-there", do: :chat, else: :track), machine}

      socket
      |> change(busy: {machine, id})
      |> start_async({:repos_there, asked}, fn -> LinkedRepos.act(machine, id) end)
    end
  end

  def answered(socket, {:repos_there, {:list, name}}, result) do
    %{found: found, silent: silent} = socket.assigns.repos_there

    case result do
      {:ok, {:ok, repos}} ->
        change(socket, found: Map.put(found, name, repos), silent: Map.delete(silent, name))

      # A machine that refuses takes its rows with it.
      {:ok, {:closed, why}} ->
        change(socket, found: Map.delete(found, name), silent: Map.put(silent, name, why))

      {:ok, {:error, why}} ->
        change(socket, silent: Map.put(silent, name, why))

      {:exit, _reason} ->
        change(socket, silent: Map.put(silent, name, "#{name} did not answer. Refresh the list."))
    end
  end

  # Only the sheet that is open takes its answer. One that was closed since stays closed.
  def answered(socket, {:repos_there, {:sheet, machine, id}}, result) do
    if socket.assigns.repos_there.sheet == {machine, id},
      do: sheet(socket, machine, result),
      else: socket
  end

  def answered(socket, {:repos_there, {:act, what, machine}}, result) do
    socket = change(socket, busy: nil)

    case result do
      {:ok, {:ok, %{chat: "" <> _ = chat}}} when what == :chat ->
        push_navigate(socket, to: chat)

      {:ok, {:ok, %{no_pm: nil} = made}} ->
        socket
        |> put_flash(:info, "Created #{made.name} on #{machine}.")
        |> push_navigate(to: made.path)

      {:ok, {:ok, made}} ->
        socket
        |> put_flash(:error, "Created #{made.name} on #{machine}, but not its PM. #{made.no_pm}")
        |> push_navigate(to: made.path)

      {:ok, {_kind, why}} ->
        put_flash(socket, :error, why)

      {:exit, _reason} ->
        put_flash(socket, :error, "That stopped. Try again.")
    end
  end

  defp sheet(socket, machine, {:ok, {:ok, sheet}}),
    do: assign(socket, repo_sheet: Map.put(sheet, :there, machine))

  defp sheet(socket, _machine, result) do
    why = with {:ok, {_kind, why}} <- result, do: why, else: (_exit -> "That stopped. Try again.")
    socket |> close() |> assign(repo_sheet: nil) |> put_flash(:error, why)
  end

  defp change(socket, changes), do: update(socket, :repos_there, &Map.merge(&1, Map.new(changes)))

  attr :state, :map, required: true
  attr :repos, :list, required: true, doc: "those that the page's filters leave"

  def list(assigns) do
    assigns =
      assign(assigns,
        shown: if(assigns.state.all?, do: assigns.repos, else: Enum.take(assigns.repos, @cap)),
        total: length(assigns.repos)
      )

    ~H"""
    <section
      :if={@repos != [] or @state.silent != %{}}
      id="peer-repos"
      aria-labelledby="peer-repos-h"
      class="mt-6"
    >
      <h2
        id="peer-repos-h"
        class="mb-2 flex items-center gap-2 text-meta font-semibold text-graphite"
      >
        Repos on other machines
        <.badge :if={@total > 0} tone={:quiet}>{@total}</.badge>
      </h2>
      <ul :if={@shown != []} class="grid gap-1">
        <li :for={repo <- @shown} class="flex items-center rounded-md hover:bg-hover">
          <.link
            id={"peer-repo-row-#{repo.instance}-#{repo.id}"}
            patch={"/projects?" <> URI.encode_query(%{repo: repo.id, on: repo.instance})}
            class="flex min-h-(--o-row) min-w-0 flex-1 items-center gap-2.5 rounded-md px-2 py-1.5 max-desk:min-h-(--o-hit)"
          >
            <Glyphs.kind_glyph kind={:ticket} class="size-3.5 text-icon" />
            <span class="grid min-w-0 flex-1">
              <span class="truncate text-body-sm text-ink">{repo.name}</span>
              <span class="truncate text-meta text-graphite">
                {domain_label(repo.domain)} repo, no PM yet.
              </span>
            </span>
            <.instance_tag name={repo.instance} class="shrink-0" />
            <.icon name="hero-chevron-right-mini" class="size-4 text-icon" />
          </.link>
          <.button
            id={"peer-repo-chat-#{repo.instance}-#{repo.id}"}
            size="sm"
            phx-click="chat-repo-there"
            phx-value-id={repo.id}
            phx-value-on={repo.instance}
            disabled={@state.busy != nil}
            class="mr-2 max-desk:hidden"
          >
            <.icon name="hero-chat-bubble-left-right-mini" class="size-4" /> Chat
          </.button>
        </li>
      </ul>
      <.button
        :if={length(@shown) < @total}
        intent={:tertiary}
        id="peer-repos-show-all"
        phx-click="show-all-repos-there"
        class="mt-2"
      >
        Show all {@total} repos
      </.button>
      <p
        :for={{name, why} <- Enum.sort(@state.silent)}
        id={"peer-repos-silent-" <> name}
        class="mt-2 px-2 text-meta text-graphite"
      >
        {why}
      </p>
    </section>
    """
  end
end
