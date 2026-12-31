defmodule OnticWeb.SessionLive.Shown do
  @moduledoc """
  A chart, a widget or a file in a session of another machine (ontic.web.shell.req.linked_session).
  Its place waits as in a linked thread, and once it comes near, that machine is asked for it
  through the session's thread (`OnticWeb.ThreadLive.RemoteArtifacts.shown/2`).
  """
  use OnticWeb, :live_component

  alias OnticWeb.PartComponents
  alias OnticWeb.ThreadComponents
  alias OnticWeb.ThreadLive.{Remote, RemoteArtifacts}

  @impl Phoenix.LiveComponent
  def update(%{entry: entry}, socket) do
    {:ok,
     socket
     |> assign_new(:entry, fn ->
       case RemoteArtifacts.kept(entry.of, entry) do
         nil -> entry
         fields -> ready(entry, fields)
       end
     end)
     |> assign_new(:reading?, fn -> false end)}
  end

  @impl Phoenix.LiveComponent
  def handle_event("shown_near", _params, socket), do: {:noreply, read(socket)}

  def handle_event("shown_retry", _params, socket),
    do: {:noreply, socket |> update(:entry, &Map.delete(&1, :failure)) |> read()}

  def handle_event("part_view", %{"mode" => mode}, socket) when mode in ["chart", "table"],
    do: {:noreply, update(socket, :entry, &Map.merge(&1, %{mode: mode, show_all: false}))}

  def handle_event("part_expand", _params, socket),
    do: {:noreply, update(socket, :entry, &Map.put(&1, :show_all, !&1[:show_all]))}

  defp read(%{assigns: %{reading?: true}} = socket), do: socket

  defp read(%{assigns: %{entry: entry}} = socket) do
    socket
    |> assign(reading?: true)
    |> start_async(:shown, fn -> RemoteArtifacts.shown(entry.of, entry) end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:shown, result, %{assigns: %{entry: entry}} = socket) do
    entry =
      case result do
        {:ok, {:ok, fields}} -> ready(entry, fields)
        {:ok, {:error, words}} -> Map.put(entry, :failure, words)
        {:exit, _reason} -> Map.put(entry, :failure, "#{entry.of.instance} did not answer.")
      end

    {:noreply, assign(socket, entry: entry, reading?: false)}
  end

  defp ready(entry, fields) do
    {domain, fields} = Map.pop(fields, :domain)
    owner = entry.of.instance <> "/" <> entry.of.slug

    entry
    |> Map.merge(fields)
    |> Map.merge(%{
      ready?: true,
      widget_context: %{scope: :session_parts, owner: owner, domain: domain}
    })
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={"shown-" <> @entry.id} class="min-w-0">
      <%= cond do %>
        <% @entry[:failure] -> %>
          <Remote.not_shown
            entry={Map.put(@entry, :text, "Could not show this. " <> @entry.failure)}
            target={@myself}
          />
        <% !@entry[:ready?] -> %>
          <Remote.waiting entry={@entry} />
        <% @entry.type == :files -> %>
          <ThreadComponents.shown_files entry={@entry} />
        <% true -> %>
          <PartComponents.part entry={@entry} reader target={@myself} />
      <% end %>
    </div>
    """
  end
end
