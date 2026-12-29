defmodule OnticWeb.Peer.EvalsController do
  @moduledoc """
  The trials that a linked machine runs here (ontic.evals.runs_elsewhere), on the agent endpoint
  behind `OnticWeb.Peer.PeerAuth` with the agent scopes only. The machine and the domain come from
  the key, never from the request.

    * `POST /peer/v1/agent/evals/runs` - runs one trial (`Ontic.Evals.Guests.start/2`). The
      answer's `admission` is accepted, existing, busy or ineligible with a `message`. The same
      `id` again starts nothing.
    * `POST /peer/v1/agent/evals/room` - whether it would take such a run now when nobody named
      this machine (`Ontic.Evals.Guests.room/2`). The same answers, and nothing starts.
    * `GET /peer/v1/agent/evals/runs/:id` - its `state`, and once it ended its `result` and what
      it left as `carried`.
    * `POST /peer/v1/agent/evals/runs/:id/taken` - the result is over there, so it goes here.
    * `POST /peer/v1/agent/evals/stop` - stops the trials `ids` of `experiment_id`, 500 at most.
  """
  use OnticWeb, :controller

  alias Ontic.Evals.Guests

  @most_ids 500

  def start(conn, params), do: answer(conn, Guests.start(from(conn), params))
  def room(conn, params), do: answer(conn, Guests.room(from(conn), params))

  defp answer(conn, answer) do
    case answer do
      {:ok, answer} -> json(conn, answer)
      {:error, why} -> conn |> put_status(:unprocessable_entity) |> json(%{error: why})
    end
  end

  def show(conn, %{"id" => id}), do: json(conn, Guests.status(from(conn), id))

  def taken(conn, %{"id" => id}) do
    :ok = Guests.taken(from(conn), id)
    json(conn, %{ok: true})
  end

  def stop(conn, %{"ids" => [_ | _] = ids}) when length(ids) > @most_ids do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: "A stop names #{@most_ids} runs at most."})
  end

  def stop(conn, %{"experiment_id" => experiment_id, "ids" => ids}) when is_list(ids) do
    with {:ok, experiment_id} <- Ontic.UUID.cast_text(experiment_id),
         do: Guests.stop(from(conn), experiment_id, ids)

    json(conn, %{ok: true})
  end

  defp from(%{assigns: %{peer_name: peer, peer_scope: :agent_work}}), do: {peer, :work}
  defp from(%{assigns: %{peer_name: peer, peer_scope: :agent_personal}}), do: {peer, :personal}
end
