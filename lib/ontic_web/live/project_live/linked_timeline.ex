defmodule OnticWeb.ProjectLive.LinkedTimeline do
  @moduledoc """
  The Timeline tab of a project on a linked machine (ontic.web.project.req.linked_timeline),
  drawn as the one of a project here (`OnticWeb.ProjectLive.Timeline`).

  It is asked when the tab opens, when that machine sends something new and with Show earlier.
  What stands there stays until the next answer.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [connected?: 1, start_async: 3]

  alias OnticWeb.{LinkedProjects, LinkedTimeline}
  alias OnticWeb.ProjectLive.Timeline

  def new, do: %{found: nil, silent: nil, count: LinkedTimeline.step()}

  @doc "Reads it when the project there was read and is not only shared with this machine."
  def read(%{assigns: %{instance: name, slug: slug, project: %{} = project} = assigns} = socket) do
    count = assigns.timeline.count

    if connected?(socket) and LinkedProjects.whole?(project),
      do: start_async(socket, :linked_timeline, fn -> LinkedTimeline.read(name, slug, count) end),
      else: socket
  end

  def read(socket), do: socket

  @doc "Asks for as many changes more as a project here shows with Show earlier."
  def more(%{assigns: %{timeline: %{found: %{more?: true}, count: count}}} = socket) do
    count = min(count + LinkedTimeline.step(), LinkedTimeline.most())
    socket |> change(count: count) |> read()
  end

  def more(socket), do: socket

  def answered(socket, {:ok, {:ok, found}}), do: change(socket, found: found, silent: nil)
  def answered(socket, {:ok, {:gone, why}}), do: change(socket, found: nil, silent: why)
  def answered(socket, {:ok, {:error, why}}), do: change(socket, silent: why)

  def answered(socket, {:exit, _reason}),
    do: change(socket, silent: "That did not work. Try again.")

  defp change(socket, changes), do: update(socket, :timeline, &Map.merge(&1, Map.new(changes)))

  attr :timeline, :map, required: true
  attr :instance, :string, required: true
  attr :there, :any, required: true, doc: "the page that opens a ref of that machine"

  def tab(assigns) do
    ~H"""
    <section id="linked-timeline" class="grid min-w-0 grid-cols-1 gap-2">
      <p
        :if={@timeline.silent}
        id="linked-timeline-silent"
        class="px-2 text-body-sm wrap-anywhere text-graphite"
      >
        {@timeline.silent}
      </p>
      <p
        :if={@timeline.found == nil and @timeline.silent == nil}
        id="linked-timeline-loading"
        class="flex items-center gap-2 px-2 text-body-sm text-graphite"
      >
        <.spinner size="sm" /> Asking {@instance}
      </p>
      <div :if={@timeline.found} class="min-w-0">
        <Timeline.list
          entries={@timeline.found.entries}
          empty={@timeline.found.entries == [] and !@timeline.found.more?}
          more={@timeline.found.more?}
          there={@there}
        />
        <p
          :if={@timeline.found.older?}
          id="linked-timeline-older"
          class="px-2 py-2 text-meta text-graphite"
        >
          Older changes are on {@instance}.
        </p>
      </div>
    </section>
    """
  end
end
