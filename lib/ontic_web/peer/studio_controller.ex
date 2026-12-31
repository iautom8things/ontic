defmodule OnticWeb.Peer.StudioController do
  @moduledoc """
  The experiments here for the owner on a linked machine (ontic.studio.linked):

    * `GET /peer/v1/operator/experiments` - one `page`: index, show with an `id`, or pair with
      an `id`, a `task` and `n`.
    * `POST /peer/v1/operator/experiments` - one tap on an experiment `id`: `ask` step or place
      (ontic.studio.linked_runs), over a link that sees all of this machine. Such a link also reads
      the page new, with an `agent`, and sends plan, add_folder and remove_folder for that agent
      (ontic.studio.linked_change).
    * `GET /peer/v1/operator/experiments/sweep` - what the sweep of an `agent` would be with the tasks
      in a `folder`, and `POST` sets it up or marks its parts (ontic.evals_sweeps.linked), over a
      link that sees all of this machine.

  `OnticWeb.LinkedEvals` reads and acts. Trials that a linked machine runs here are
  `OnticWeb.Peer.EvalsController`.
  """
  use OnticWeb, :controller

  alias OnticWeb.{LinkedEvals, SweepSetup}
  alias OnticWeb.Peer.Scope

  plug OnticWeb.Peer.WholeMachine, [all: true] when action != :show

  def show(conn, params) do
    case LinkedEvals.answer(params, conn.assigns.peer_domains, Scope.manages?(conn)) do
      {:ok, page} -> json(conn, page)
      {:error, why} -> conn |> put_status(404) |> json(%{error: why})
    end
  end

  def act(conn, params), do: reply(conn, LinkedEvals.run(params, conn.assigns.peer_domains))
  def sweep(conn, params), do: reply(conn, SweepSetup.answer(params))
  def set_sweep(conn, params), do: reply(conn, SweepSetup.tap(params))

  defp reply(conn, {:ok, answer}), do: json(conn, answer)
  defp reply(conn, {:error, why}), do: conn |> put_status(422) |> json(%{error: why})
end
