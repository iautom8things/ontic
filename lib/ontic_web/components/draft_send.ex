defmodule OnticWeb.Components.DraftSend do
  @moduledoc """
  Approve on a draft whose text changed (ontic.attention.draft_edit). mcpd gets a fresh card for
  it on this tap, and Ontic waits up to 10 seconds to compare that card with the text on the
  screen. So the tap runs off the page's process, and the button says that it works.

  It answers `att_signoff` as the page does for a draft nobody changed, so the shortcut and the
  note of `OnticWeb.Components.OwnWords` find it.
  """
  use OnticWeb, :live_component

  alias Ontic.Attention
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.Home

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, busy?: false)}

  @impl Phoenix.LiveComponent
  def handle_event("att_signoff", _params, %{assigns: %{busy?: true}} = socket),
    do: {:noreply, socket}

  def handle_event("att_signoff", params, socket) do
    %{hold: %{ref: ref}, digest: digest} = socket.assigns
    {actor, card} = {Shell.actor(), %{"digest" => digest}}

    {:noreply,
     socket
     |> assign(busy?: true)
     |> start_async(:send, fn ->
       Attention.approve_draft(ref, actor, [card: card] ++ Home.approval(params))
     end)}
  end

  @impl Phoenix.LiveComponent
  def handle_async(:send, result, socket) do
    case result do
      {:ok, {:ok, decided}} ->
        Shell.flash(:info, Home.approved(decided))

      {:ok, {:error, reason}} ->
        Shell.flash(:error, Home.message(reason))

      {:exit, _reason} ->
        Shell.flash(:error, "That did not finish. Look at the draft before you try again.")
    end

    :ok = Attention.broadcast()
    {:noreply, assign(socket, busy?: false)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <span id={@id} class={["contents", @class]} data-no-words>
      <.button
        id={@button}
        type="button"
        intent={:irreversible}
        phx-click="att_signoff"
        phx-target={@myself}
        phx-value-hold={@hold.ref}
        phx-value-revision={@hold.revision}
        aria-busy={@busy?}
        disabled={@disabled or @busy?}
        class={@class}
      >
        {if @busy?, do: "Sending…", else: @label}
      </.button>
    </span>
    """
  end
end
