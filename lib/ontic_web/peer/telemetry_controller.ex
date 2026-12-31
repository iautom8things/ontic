defmodule OnticWeb.Peer.TelemetryController do
  @moduledoc """
  How full this machine is and who works on it, for the owner who looks at it on a linked
  machine (ontic.web.shell.req.host_telemetry):

    * `GET /peer/v1/operator/telemetry` - the figures of `Ontic.Ops.HostTelemetry` as
      `telemetry`, and the agents at work that the link may know as `working`.

  With `since`, a slot of the history, it also answers the columns from there on as `history`.
  Each request counts as somebody looking for the next seconds.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedTelemetry

  def show(conn, params) do
    %{peer_name: peer, peer_domains: domains} = conn.assigns
    json(conn, LinkedTelemetry.answer(peer, domains, slot(params["since"])))
  end

  defp slot("" <> _ = text) do
    case Integer.parse(text) do
      {slot, ""} when slot >= 0 -> slot
      _odd -> nil
    end
  end

  defp slot(_none), do: nil
end
