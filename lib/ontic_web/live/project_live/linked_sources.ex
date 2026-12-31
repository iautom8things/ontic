defmodule OnticWeb.ProjectLive.LinkedSources do
  @moduledoc """
  The sources on the Overview of a project on a linked machine
  (ontic.web.project.req.linked_sources). They are read when Overview opens. A file and the archive
  open on this machine, which asks for them then.
  """
  use OnticWeb, :html

  import OnticWeb.ProjectComponents, only: [section: 1, source_row: 1]
  import Phoenix.LiveView, only: [connected?: 1, start_async: 3]

  alias OnticWeb.{LinkedProjects, LinkedSources}

  def new, do: %{rows: [], total: 0, next: nil, silent: nil, busy?: false, read?: false}

  @doc "Reads the first page, once for each time that Overview opens."
  def read(%{assigns: %{project: %{} = project, sources: %{read?: false}}} = socket) do
    if connected?(socket) and LinkedProjects.whole?(project), do: ask(socket, nil), else: socket
  end

  def read(socket), do: socket

  def opened(socket), do: change(socket, read?: false)

  def more(%{assigns: %{sources: %{next: "" <> _ = next, busy?: false}}} = socket),
    do: ask(socket, next)

  def more(socket), do: socket

  defp ask(%{assigns: %{instance: name, slug: slug}} = socket, next) do
    socket
    |> change(busy?: true, read?: true)
    |> start_async(:linked_sources, fn -> {next, LinkedSources.read(name, slug, next)} end)
  end

  def answered(socket, {:ok, {next, {:ok, page}}}) do
    before = if next, do: socket.assigns.sources.rows, else: []
    rows = Enum.uniq_by(before ++ page.rows, & &1.source.id)
    change(socket, %{page | rows: rows}) |> change(silent: nil, busy?: false)
  end

  def answered(socket, {:ok, {_next, {:gone, why}}}),
    do: change(socket, rows: [], total: 0, next: nil, silent: why, busy?: false)

  def answered(socket, {:ok, {_next, {:error, why}}}),
    do: change(socket, silent: why, busy?: false, read?: false)

  def answered(socket, {:exit, _reason}), do: change(socket, busy?: false, read?: false)

  defp change(socket, changes), do: update(socket, :sources, &Map.merge(&1, Map.new(changes)))

  attr :sources, :map, required: true

  def list(assigns) do
    ~H"""
    <p :if={@sources.silent} id="linked-sources-silent" class="px-2 text-body-sm text-ink">
      {@sources.silent}
    </p>
    <.section
      :if={@sources.rows != []}
      id="sources"
      title="Sources"
      glyph={:source}
      count={@sources.total}
    >
      <.source_row
        :for={row <- @sources.rows}
        :key={row.source.id}
        source={row.source}
        label={row.label}
        count={row.count}
        open={row.open}
      />
      <.button
        :if={@sources.next}
        id="sources-more"
        phx-click="linked-sources-more"
        intent={:secondary}
        disabled={@sources.busy?}
        class="self-start m-2"
      >
        Show {OnticWeb.ProjectLive.Facts.sources_limit()} more
      </.button>
    </.section>
    """
  end
end
