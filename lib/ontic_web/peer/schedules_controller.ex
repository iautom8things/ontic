defmodule OnticWeb.Peer.SchedulesController do
  @moduledoc """
  The routines and watches here for the owner on a linked machine
  (ontic.web.shell.req.linked_schedules):

    * `GET /peer/v1/operator/schedules` - every routine and agent watch of the domains the
      link serves, with only what a row shows.
    * `GET /peer/v1/operator/schedules/routines/:id` - the prompt of a routine and its runs.
    * `GET /peer/v1/operator/schedules/commands/:id` - the page of a command: what it runs, its
      runs, and the log of the one that `run` picks, with `earlier` a longer one.
    * `GET /peer/v1/operator/schedules/choices` - what the forms there offer for this machine.
    * `POST /peer/v1/operator/schedules` with `action` save - writes a routine, new or changed.
    * `POST /peer/v1/operator/schedules` - one tap of the owner on a row: `kind`, `id` and
      `action`, and `run` to stop a run.

  `OnticWeb.LinkedSchedules` reads and acts, and `OnticWeb.LinkedScheduleEdits` writes.
  """
  use OnticWeb, :controller

  alias OnticWeb.{LinkedScheduleEdits, LinkedSchedules}

  def index(conn, _params), do: json(conn, LinkedSchedules.answer(conn.assigns.peer_domains))

  def choices(conn, _params) do
    %{peer_domains: domains, peer_name: peer} = conn.assigns
    json(conn, LinkedScheduleEdits.offer(domains, peer))
  end

  def routine(conn, %{"id" => id}),
    do: answer(conn, LinkedSchedules.told_routine(id, conn.assigns.peer_domains))

  def command(conn, %{"id" => id} = params),
    do: answer(conn, LinkedSchedules.told_command(id, params, conn.assigns.peer_domains))

  defp answer(conn, {:ok, answer}), do: json(conn, answer)
  defp answer(conn, {:error, why}), do: conn |> put_status(422) |> json(%{error: why})

  def act(conn, %{"action" => "save"} = params) do
    %{peer_domains: domains, peer_name: peer} = conn.assigns
    answer(conn, LinkedScheduleEdits.keep(params, domains, peer))
  end

  def act(conn, params) do
    case LinkedSchedules.run(params, conn.assigns.peer_domains) do
      :ok -> json(conn, %{"done" => true})
      {:error, _why} = error -> answer(conn, error)
    end
  end
end
