defmodule OnticWeb.Peer.EditController do
  @moduledoc """
  What the owner changes here from another of their machines, beside the
  decisions and starts of `OnticWeb.Peer.OperatorController`: the wake triggers
  of a pull request watch, the end of a flow, and a thread's agent
  (ontic.web.threads.req.linked_agent). All take the operator key only and touch
  only a domain that key serves: anything else reads as one that is not here. The
  snapshot's capability `owner_edits` says that this machine knows the first two,
  and a thread's `agent` that it has the last.
  """
  use OnticWeb, :controller

  alias Ontic.{Flows, PrWatcher, Repo}
  alias Ontic.Flows.Run
  alias Ontic.PrWatcher.Watch
  alias OnticWeb.Peer.Scope
  alias Ontic.Projects.Project
  alias OnticWeb.ThreadLive.{RemoteAgent, Thread}

  @gone "That pull request watch is no longer active."

  @doc "Sets `wake_on` of the watch `watch_id`."
  def wake_on(conn, %{"watch_id" => "" <> id, "wake_on" => wake_on}) when is_list(wake_on) do
    with %Watch{} = watch <- fetch(Watch, id),
         true <- serves?(conn, watch.domain),
         true <- Scope.watch?(conn, watch),
         {:ok, watch} <- PrWatcher.update_wake_on(watch.id, wake_on) do
      json(conn, %{"watch_id" => watch.id, "wake_on" => watch.wake_on})
    else
      {:error, message} when is_binary(message) -> refuse(conn, 422, message)
      _gone -> refuse(conn, 409, @gone)
    end
  end

  def wake_on(conn, _params),
    do: refuse(conn, 422, "Name the pull request watch and its triggers.")

  @doc "Cancels the flow `flow_id`. One that is over already is a refusal."
  def cancel_flow(conn, %{"flow_id" => "" <> id}) do
    with %Run{} = run <- fetch(Run, id),
         true <- serves?(conn, domain(run)) and Scope.flow?(Scope.one(conn), run),
         {:ok, run} <- Flows.cancel_run(run.id, Flows.owner_reason()) do
      json(conn, %{"flow_id" => run.id, "status" => to_string(run.status)})
    else
      {:error, {:already_finished, _status}} -> refuse(conn, 409, "That flow already finished.")
      _gone -> refuse(conn, 409, "That flow is gone.")
    end
  end

  def cancel_flow(conn, _params), do: refuse(conn, 422, "Name the flow to cancel.")

  @doc "The agent of the thread `slug`, with what may be changed of it from there."
  def agent(conn, params) do
    with_agent(conn, params, fn _thread, agent ->
      {:ok, RemoteAgent.read_json(agent, Scope.one(conn), conn.assigns.peer_name)}
    end)
  end

  @doc "Saves the agent of the thread `slug` as its next version, or takes the last one back."
  def save_agent(conn, params) do
    with_agent(conn, params, fn thread, agent ->
      actor = {:owner, "peer:" <> conn.assigns.peer_name}
      saved = RemoteAgent.save_json(agent, params, Scope.one(conn), actor)

      with {:ok, %{"saved" => _n}} <- saved do
        topic = Thread.topic(thread)
        Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, :switched})
      end

      saved
    end)
  end

  defp with_agent(conn, %{"slug" => slug}, run) do
    with %Thread{} = thread <- Thread.load(slug),
         true <- Scope.shared?(conn, Thread.domain(thread)),
         %{} = agent <- RemoteAgent.agent(thread, Scope.one(conn)) do
      case run.(thread, agent) do
        {:ok, json} -> json(conn, json)
        {:error, words} -> refuse(conn, 422, words)
      end
    else
      nil -> refuse(conn, 404, "This thread has no agent to edit from there.")
      false -> refuse(conn, 403, "This thread is outside the allowed domains.")
    end
  end

  defp fetch(schema, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id), do: Repo.get(schema, uuid)
  end

  # The project counts first: a flow that names no domain is kept as work.
  defp domain(%Run{project_id: nil, domain: domain}), do: domain

  defp domain(%Run{project_id: id}) do
    with %Project{domain: domain} <- Repo.get(Project, id), do: domain
  end

  # A flow without a domain is for a machine that serves both, as in the snapshot.
  defp serves?(conn, nil), do: serves?(conn, :work) and serves?(conn, :personal)
  defp serves?(conn, domain), do: domain in (conn.assigns[:peer_domains] || [])

  defp refuse(conn, status, message), do: conn |> put_status(status) |> json(%{error: message})
end
