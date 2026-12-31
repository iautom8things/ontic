defmodule OnticWeb.Peer.ReaderClock do
  @moduledoc """
  Answers a linked machine in the clock of who reads there (ontic.web.shell.req.stamps): its zone,
  and 12 or 24 hours, as `Ontic.Stamp.headers/0` sends them.
  """
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    Ontic.Stamp.from_headers(conn.req_headers)
    conn
  end
end
