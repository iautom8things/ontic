defmodule Ontic.MessagesTest.ClosedBw do
  @behaviour Ontic.Bw

  @impl Ontic.Bw
  def run(["-C", _board, "show", "bw-closed", "--json"]),
    do: {:ok, ~s({"id":"bw-closed","status":"closed"})}

  @impl Ontic.Bw
  def url(_board, _id), do: :bare
end
