defmodule OnticWeb.ProjectLive.LinkedWorktrees do
  @moduledoc """
  The Worktrees tab of a project on a linked machine (ontic.web.project.req.linked_worktrees),
  drawn by the tab a project here has (`OnticWeb.ProjectLive.Worktrees`).

  It is asked when the tab opens, when that machine sends something new, and every few seconds
  while a worktree is being set up there. What stands there stays until the next answer.
  """
  use OnticWeb, :html

  import Phoenix.LiveView,
    only: [connected?: 1, push_navigate: 2, put_flash: 3, start_async: 3]

  alias OnticWeb.LinkedWorktrees
  alias OnticWeb.ProjectLive.Worktrees

  @again_ms 3_000

  def new do
    %{
      state: :loading,
      rows: [],
      pending: [],
      status: nil,
      form: branch_form(""),
      refused: %{},
      error: nil,
      silent: nil,
      doing: nil,
      soon?: false
    }
  end

  defp branch_form(branch), do: to_form(%{"branch" => branch}, as: :worktree)

  @doc "Reads them when the project there was read and is not only shared with this machine."
  def read(%{assigns: %{instance: name, slug: slug, project: %{} = project}} = socket) do
    if connected?(socket) and project["shared"] != true,
      do: start_async(socket, :linked_worktrees, fn -> LinkedWorktrees.read(name, slug) end),
      else: socket
  end

  def read(socket), do: socket

  def answered(socket, {:ok, {:ok, found}}),
    do: socket |> change(Map.put(found, :silent, nil)) |> again()

  def answered(socket, {:ok, {:gone, why}}),
    do: change(socket, state: :silent, rows: [], pending: [], silent: why)

  def answered(%{assigns: %{worktrees: %{state: state}}} = socket, {:ok, {:error, why}}),
    do: change(socket, state: if(state == :loading, do: :silent, else: state), silent: why)

  def answered(socket, {:exit, _reason}), do: socket

  # That machine says nothing to this page when a worktree is made.
  defp again(%{assigns: %{worktrees: %{soon?: false, pending: pending}}} = socket) do
    if Enum.any?(pending, &(&1.worktree_state == :pending)) do
      Process.send_after(self(), :read_linked_worktrees, @again_ms)
      change(socket, soon?: true)
    else
      socket
    end
  end

  defp again(socket), do: socket

  def read_again(socket) do
    socket = change(socket, soon?: false)
    if socket.assigns.tab == "worktrees", do: read(socket), else: socket
  end

  defp change(socket, changes), do: update(socket, :worktrees, &Map.merge(&1, Map.new(changes)))

  ## What the owner does

  def handle_event("wt-validate", %{"worktree" => %{"branch" => branch}}, socket),
    do: change(socket, form: branch_form(branch), error: nil)

  def handle_event("wt-new", %{"worktree" => %{"branch" => branch}}, socket),
    do: socket |> change(form: branch_form(branch), error: nil) |> ask("new", branch)

  def handle_event("wt-thread", %{"path" => id}, socket), do: ask(socket, "thread", id)

  def handle_event("wt-remove", %{"path" => id} = params, socket) do
    ask(socket, "remove", id, %{
      "force" => params["force"] == "true",
      "end" => params["end"] == "true"
    })
  end

  def handle_event("wt-archive", %{"thread" => id}, socket), do: ask(socket, "archive", id)
  def handle_event(_event, _params, socket), do: socket

  # One at a time. A second tap does nothing.
  defp ask(socket, act, id, more \\ %{})

  defp ask(%{assigns: %{worktrees: %{doing: nil}} = assigns} = socket, act, id, more) do
    %{instance: name, slug: slug} = assigns
    params = Map.merge(more, %{"act" => act, "id" => id})

    socket
    |> change(doing: {act, id})
    |> start_async(:linked_worktree_act, fn -> LinkedWorktrees.act(name, slug, params) end)
  end

  defp ask(socket, _act, _id, _more), do: socket

  def done(%{assigns: %{worktrees: %{doing: {act, id}, refused: refused}}} = socket, answer) do
    socket = change(socket, doing: nil)

    case answer do
      {:ok, {:ok, {:open, path}}} ->
        push_navigate(socket, to: path)

      {:ok, {:ok, {:refused, text}}} ->
        socket |> change(refused: Map.put(refused, id, text)) |> read()

      {:ok, {:ok, {:said, said}}} ->
        socket
        |> change(refused: Map.delete(refused, id))
        |> change(if(act == "new", do: [form: branch_form("")], else: []))
        |> put_flash(:info, said)
        |> read()

      {:ok, {:error, why}} when act == "new" ->
        change(socket, error: why)

      {:ok, {:error, why}} ->
        socket |> put_flash(:error, why) |> read()

      {:exit, _reason} ->
        socket |> put_flash(:error, "That did not work. Look again.") |> read()
    end
  end

  ## The tab

  attr :worktrees, :map, required: true
  attr :instance, :string, required: true
  attr :slug, :string, required: true
  attr :lead, :map, default: nil

  def tab(assigns) do
    ~H"""
    <p :if={@worktrees.silent} id="linked-worktrees-silent" class="text-body-sm text-ink">
      {@worktrees.silent}
    </p>
    <Worktrees.tab
      :if={@worktrees.state != :silent}
      wt={@worktrees}
      project={%{slug: @slug}}
      lead={@lead}
      instance={@instance}
    />
    """
  end
end
