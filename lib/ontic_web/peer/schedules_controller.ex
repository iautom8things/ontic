defmodule OnticWeb.Peer.SchedulesController do
  @moduledoc """
  The routines and watches here for the owner on a linked machine
  (ontic.web.shell.req.linked_schedules):

    * `GET /peer/v1/operator/schedules` - every routine and agent watch of the domains the
      link serves, with only what a row shows.
    * `POST /peer/v1/operator/schedules` - one tap of the owner on a row: `kind`, `id` and
      `action`, and `run` to stop a run.

  `OnticWeb.LinkedSchedules` reads and acts.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedSchedules

  def index(conn, _params), do: json(conn, LinkedSchedules.answer(conn.assigns.peer_domains))

  def act(conn, params) do
    case LinkedSchedules.run(params, conn.assigns.peer_domains) do
      :ok -> json(conn, %{"done" => true})
      {:error, why} -> conn |> put_status(422) |> json(%{error: why})
    end
  end
end
