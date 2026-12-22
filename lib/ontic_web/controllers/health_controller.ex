defmodule OnticWeb.HealthController do
  @moduledoc """
  GET /healthz on the agent endpoint. The fields and the verdict come from
  `Ontic.Ops.Health.report/1`; bin/ontic-ship's job reads them to verify a
  deploy.
  """

  use OnticWeb, :controller

  def show(conn, _params) do
    {status, body} = Ontic.Ops.Health.report()

    conn
    |> put_status(status)
    |> json(Map.put(body, :recovery_ready, Ontic.Runtime.Recovery.ready?()))
  end
end
