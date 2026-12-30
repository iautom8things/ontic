defmodule OnticWeb.QuietView do
  @moduledoc "What a page sends its browser when something changes that no part of it reads."

  @doc "The answers to `change`, which gets the page's process. Without one, a value nothing reads changes."
  @spec answers(Phoenix.LiveViewTest.View.t(), (pid() -> any())) :: [map()]
  def answers(%{pid: pid} = view, change \\ &change_unread/1) do
    # Anything the page still had to say goes out first.
    Phoenix.LiveViewTest.render(view)
    :erlang.trace(pid, true, [:send])
    change.(pid)
    :sys.get_state(pid)
    :erlang.trace(pid, false, [:send])
    ref = :erlang.trace_delivered(pid)

    receive do
      {:trace_delivered, ^pid, ^ref} -> diffs(pid)
    end
  end

  @doc "Hands the page a snapshot of what waits that differs in nothing it draws."
  @spec new_snapshot(pid()) :: any()
  def new_snapshot(pid) do
    :sys.replace_state(pid, fn %{socket: socket} = state ->
      attention = Map.update!(socket.assigns.attention, :count, &(&1 + 1))
      %{state | socket: Phoenix.Component.assign(socket, :attention, attention)}
    end)

    send(pid, :nothing_new)
  end

  defp change_unread(pid) do
    :sys.replace_state(pid, fn state ->
      %{state | socket: Phoenix.Component.assign(state.socket, :read_by_nothing, make_ref())}
    end)

    send(pid, :nothing_new)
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
