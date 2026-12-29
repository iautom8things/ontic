defmodule OnticWeb.RailEntry do
  @moduledoc """
  One entry of the sidebar or of /threads: a thread's rows, a thread group or the threads
  one failure stopped (`OnticWeb.RailRows.entry/1`). `OnticWeb.RailRows.entries/1` hands it only
  what it draws, so LiveView sends an entry again when that changed and leaves the others
  alone. It keeps no state, and its clicks go to `target`.
  """
  use OnticWeb, :live_component

  alias OnticWeb.RailRows

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div class="contents">
      <RailRows.entry
        entry={@entry}
        link={@link}
        open={@open}
        target={@target}
        rename={@rename}
        here={@here}
        size={@size}
        unfolded={@unfolded}
        selecting={@selecting}
      />
    </div>
    """
  end
end
