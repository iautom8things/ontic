defmodule OnticWeb.CommandSheet do
  @moduledoc """
  The form of a command routine, with Test on the draft (ontic.command_routines.req.page).
  Schedules and the routine's own page show it.

  The parent gives `routine` (nil for a new one), `draft` (params to start from),
  `agents` and `focus`, and passes what it hears from
  `Ontic.CommandRoutines.topic/0` to `hear/1`. The component answers with
  `{:command_sheet, :closed | :to_prompt | {:saved, routine} | {:deleted, routine}}`.
  """
  use OnticWeb, :live_component

  @id "command-sheet"

  @doc "The component's id. A page shows one at a time."
  @spec id() :: String.t()
  def id, do: @id

  @doc "Hands a routine message from the parent's `handle_info/2` to the open sheet."
  @spec hear(message :: tuple()) :: :ok
  def hear(_message), do: :ok

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id}></div>
    """
  end
end
