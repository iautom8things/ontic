defmodule OnticWeb.UpdateRow do
  @moduledoc """
  Says to the page that the Update button stands on the phone's tab bar, so what keeps clear of
  the bar keeps clear of the button's row too (ontic.web.shell.req.update_button). It draws
  nothing and stands right before the page, where app.css reads it.
  """
  use OnticWeb, :live_component

  alias Ontic.Updates.Everywhere

  @doc "Tells the calling page the `state` its Update button draws."
  @spec put(Everywhere.t()) :: :ok
  def put(state) do
    send_update(__MODULE__, id: "update-row", shown?: shown?(state))
    :ok
  end

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, :shown?, shown?(Everywhere.state()))}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <span id={@id} data-shown={@shown?} hidden></span>
    """
  end

  defp shown?(%{show: show}), do: show != nil
end
