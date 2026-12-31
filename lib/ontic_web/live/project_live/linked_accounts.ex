defmodule OnticWeb.ProjectLive.LinkedAccounts do
  @moduledoc """
  The Accounts tab of a project on a linked machine (ontic.web.project.req.linked_accounts), drawn by
  the tab a project here has (`OnticWeb.ProjectLive.People`). It is asked when the tab opens, when
  that machine sends something new and after each link. What stands there stays until the next answer.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3, start_async: 3]

  alias OnticWeb.LinkedAccounts
  alias OnticWeb.ProjectLive.People

  def new do
    %{found: nil, silent: nil, doing: nil, creating: nil, form: name_form(""), refused: %{}}
  end

  defp name_form(name), do: to_form(%{"name" => name}, as: :person)

  @doc "Reads them when the project there was read and is not only shared with this machine."
  def read(%{assigns: %{instance: name, slug: slug, project: %{} = project}} = socket) do
    if connected?(socket) and project["shared"] != true,
      do: start_async(socket, :linked_accounts, fn -> LinkedAccounts.read(name, slug) end),
      else: socket
  end

  def read(socket), do: socket

  def answered(socket, {:ok, {:ok, found}}) do
    ids = MapSet.new(found.unlinked, & &1.id)
    %{creating: creating, refused: refused} = socket.assigns.accounts

    change(socket,
      found: found,
      silent: nil,
      creating: if(creating in ids, do: creating),
      refused: Map.filter(refused, fn {id, _why} -> id in ids end)
    )
  end

  def answered(socket, {:ok, {:gone, why}}), do: change(socket, found: nil, silent: why)
  def answered(socket, {:ok, {:error, why}}), do: change(socket, silent: why)
  def answered(socket, {:exit, _reason}), do: socket

  defp change(socket, changes), do: update(socket, :accounts, &Map.merge(&1, Map.new(changes)))

  ## What the owner does

  def handle_event("ppl-link", %{"account" => id, "person" => person}, socket),
    do: link(socket, id, %{"person" => person})

  def handle_event("ppl-new", %{"account" => id}, socket),
    do: change(socket, creating: id, form: name_form(""))

  def handle_event("ppl-cancel", _params, socket), do: change(socket, creating: nil)

  def handle_event("ppl-name", %{"person" => %{"name" => name}}, socket),
    do: change(socket, form: name_form(name))

  def handle_event("ppl-create", %{"person" => %{"name" => name}}, socket) do
    %{creating: id} = socket.assigns.accounts

    if id != nil and String.trim(name) != "",
      do: socket |> change(form: name_form(name)) |> link(id, %{"name" => name}),
      else: change(socket, form: name_form(""))
  end

  def handle_event(_event, _params, socket), do: socket

  # One at a time. A second tap does nothing.
  defp link(%{assigns: %{accounts: %{doing: nil}}} = socket, id, params) do
    %{instance: name, slug: slug} = socket.assigns

    socket
    |> change(doing: id)
    |> start_async(:linked_account, fn ->
      LinkedAccounts.act(name, slug, Map.put(params, "account", id))
    end)
  end

  defp link(socket, _id, _params), do: socket

  def done(%{assigns: %{accounts: %{doing: id, refused: refused}}} = socket, answer) do
    socket = change(socket, doing: nil, creating: nil)

    case answer do
      {:ok, {:ok, said}} ->
        socket |> put_flash(:info, said) |> read()

      {:ok, {:error, why}} ->
        socket |> change(refused: Map.put(refused, id, why)) |> read()

      {:exit, _reason} ->
        socket |> put_flash(:error, "That did not work. Look again.") |> read()
    end
  end

  ## The tab

  attr :accounts, :map, required: true
  attr :instance, :string, required: true
  attr :slug, :string, required: true

  def tab(assigns) do
    ~H"""
    <p :if={@accounts.silent} id="linked-accounts-silent" class="text-body-sm text-ink">
      {@accounts.silent}
    </p>
    <p
      :if={@accounts.found == nil and @accounts.silent == nil}
      id="linked-accounts-loading"
      class="flex items-center gap-2 text-body-sm text-graphite"
    >
      <.spinner size="sm" /> Asking {@instance} for the accounts.
    </p>
    <People.tab
      :if={@accounts.found}
      ppl={Map.merge(@accounts, @accounts.found)}
      project={%{slug: @slug}}
    />
    """
  end
end
