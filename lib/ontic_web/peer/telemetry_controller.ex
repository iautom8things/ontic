defmodule OnticWeb.Peer.TelemetryController do
  @moduledoc """
  How full this machine is and who works on it, for the owner who looks at it on a linked
  machine (ontic.web.shell.req.host_telemetry):

    * `GET /peer/v1/operator/telemetry` - the figures of `Ontic.Ops.HostTelemetry` as
      `telemetry`, and the agents at work that the link may know as `working`.

  Each request counts as somebody looking for the next seconds.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedTelemetry

  def show(conn, _params),
    do: json(conn, LinkedTelemetry.answer(conn.assigns.peer_name, conn.assigns.peer_domains))
end
