defmodule OnticWeb.ProjectLive.LinkedAutonomy do
  @moduledoc """
  The autonomy settings on the page of a project on a linked machine
  (ontic.web.project.req.linked_autonomy), drawn by the card a project here has
  (`OnticWeb.ProjectLive.AutonomyCard`). They are asked with the Overview and saved there one tap
  at a time. What stands there stays until the next answer, and what the owner typed into the two
  lists until it is saved.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3, start_async: 3]

  alias OnticWeb.LinkedAutonomy
  alias OnticWeb.ProjectLive.AutonomyCard

  def new, do: %{found: nil, silent: nil, error: nil, saving?: false, typed: nil}

  @doc "Reads them when the project there was read and is not only shared with this machine."
  def read(%{assigns: %{instance: name, slug: slug, project: %{} = project}} = socket) do
    if connected?(socket) and project["shared"] != true,
      do: start_async(socket, :linked_autonomy, fn -> LinkedAutonomy.read(name, slug) end),
      else: socket
  end

  def read(socket), do: socket

  # The answer to a save is newer than one that was asked for before it.
  def answered(%{assigns: %{autonomy: %{saving?: true}}} = socket, _answer), do: socket

  def answered(socket, {:ok, {:ok, found}}), do: change(socket, found: found, silent: nil)
  def answered(socket, {:ok, {:gone, why}}), do: change(socket, found: nil, silent: why)
  def answered(socket, {:ok, {:error, why}}), do: change(socket, silent: why)
  def answered(socket, {:exit, _reason}), do: socket

  defp change(socket, changes), do: update(socket, :autonomy, &Map.merge(&1, Map.new(changes)))

  def handle_event("toggle-project-autonomy", %{"key" => key}, socket),
    do: save(socket, &if(is_boolean(&1[key]), do: %{key => not &1[key]}, else: %{}))

  def handle_event("save-project-autonomy-allowlists", %{"autonomy" => params}, socket) do
    socket
    |> change(typed: Map.take(params, ~w(slack_channels jira_projects)))
    |> save(&Map.reject(AutonomyCard.allowlists(params), fn {k, v} -> &1[k] == v end))
  end

  def handle_event(_event, _params, socket), do: socket

  # One at a time. A second tap does nothing.
  defp save(
         %{assigns: %{autonomy: %{found: %{writes?: true, settings: was}, saving?: false}}} =
           socket,
         changes
       ) do
    %{instance: name, slug: slug} = socket.assigns
    now = changes.(was)

    if now == %{},
      do: socket,
      else:
        socket
        |> change(saving?: true, error: nil)
        |> start_async(:linked_autonomy_saved, fn -> LinkedAutonomy.save(name, slug, was, now) end)
  end

  defp save(socket, _changes), do: socket

  def saved(%{assigns: %{instance: name}} = socket, answer) do
    socket = change(socket, saving?: false)

    case answer do
      {:ok, {:ok, %{stale?: true} = found}} ->
        change(socket,
          found: found,
          error:
            "They changed on #{name} meanwhile, so nothing was saved. This is how they are now." <>
              if(socket.assigns.autonomy.typed, do: " What you typed is still here.", else: "")
        )

      {:ok, {:ok, found}} ->
        socket
        |> change(found: found, typed: unsaved(socket.assigns.autonomy.typed, found.settings))
        |> put_flash(:info, "Saved autonomy settings.")

      {:ok, {:error, why}} ->
        socket |> change(error: why) |> read()

      {:exit, _reason} ->
        socket |> change(error: "Could not save autonomy settings.") |> read()
    end
  end

  # A switch can be saved while the lists still wait.
  defp unsaved(nil, _settings), do: nil

  defp unsaved(typed, settings) do
    lists = AutonomyCard.allowlists(typed)
    if lists == Map.take(settings, Map.keys(lists)), do: nil, else: typed
  end

  attr :autonomy, :map, required: true
  attr :domain, :atom, required: true
  attr :instance, :string, required: true

  def card(assigns) do
    ~H"""
    <p :if={@autonomy.silent} id="linked-autonomy-silent" class="mb-6 text-body-sm text-graphite">
      {@autonomy.silent}
    </p>
    <AutonomyCard.card
      :if={@autonomy.found}
      settings={@autonomy.found.settings}
      domain={@domain}
      error={@autonomy.error}
      saving?={@autonomy.saving?}
      typed={@autonomy.typed}
      instance={@instance}
      writes?={@autonomy.found.writes?}
    >
      <:note :if={!@autonomy.found.writes?}>
        The link to {@instance} is for one domain, so these can only be changed on {@instance}.
      </:note>
    </AutonomyCard.card>
    """
  end
end
