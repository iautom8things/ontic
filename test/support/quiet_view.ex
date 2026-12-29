defmodule OnticWeb.QuietView do
  @moduledoc "What a page sends its browser when something changes that no part of it reads."

  @spec answers(Phoenix.LiveViewTest.View.t()) :: [map()]
  def answers(%{pid: pid} = view) do
    # Anything the page still had to say goes out first.
    Phoenix.LiveViewTest.render(view)

    :sys.replace_state(pid, fn state ->
      %{state | socket: Phoenix.Component.assign(state.socket, :read_by_nothing, make_ref())}
    end)

    :erlang.trace(pid, true, [:send])
    send(pid, :nothing_new)
    :sys.get_state(pid)
    :erlang.trace(pid, false, [:send])
    ref = :erlang.trace_delivered(pid)

    receive do
      {:trace_delivered, ^pid, ^ref} -> diffs(pid)
    end
  end

  defp diffs(pid) do
    receive do
      {:trace, ^pid, :send, %Phoenix.Socket.Message{event: "diff", payload: diff}, _to} ->
        [diff | diffs(pid)]

      {:trace, ^pid, :send, _other, _to} ->
        diffs(pid)
    after
      0 -> []
    end
  end
end
