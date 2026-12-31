defmodule OnticWeb.Components.CardAskButtons do
  @moduledoc """
  Ask and Send to the agent under the one field of a draft
  (`OnticWeb.Components.CardChat.ask_buttons/1`). Where no login may answer, only the agent
  stays (ontic.attention.card_ask_domain).
  """
  use OnticWeb, :live_component

  alias OnticWeb.Components.CardChat

  @impl Phoenix.LiveComponent
  def update_many(all) do
    why =
      CardChat.off(
        for {%{chat: chat}, %{assigns: now}} <- all,
            chat.remote != nil or not is_map_key(now, :off),
            do: chat
      )

    for {%{chat: chat} = assigns, socket} <- all do
      socket = assign(socket, assigns)

      if chat.remote,
        do: assign(socket, off: why[chat.card]),
        else: assign_new(socket, :off, fn -> why[chat.card] end)
    end
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div data-with-words class="flex flex-wrap items-center justify-end gap-2">
      <.button
        :if={@chat.talks?}
        id={@card <> "-tell"}
        type="button"
        size="sm"
        intent={if @off, do: :secondary, else: :tertiary}
        data-send
        class="max-w-full"
      >
        <span class="truncate">
          {if @off, do: "Ask the agent", else: "Send to #{CardChat.agent(@chat.name)}"}
        </span>
      </.button>
      <.button
        :if={!@off}
        id={@card <> "-ask"}
        type="button"
        size="sm"
        intent={:secondary}
        data-ask
      >
        Ask
      </.button>
    </div>
    """
  end
end
