defmodule OnticWeb.Peer.AgentsController do
  @moduledoc """
  The agents here for the owner on a linked machine (ontic.agents.linked_pages), in the domains
  the link serves. `OnticWeb.LinkedAgents` answers. All take the operator key only.

    * `GET /peer/v1/operator/agents` - every agent with its project and what it runs on.
    * `GET /peer/v1/operator/agents/:slug` - its definition, threads and newest versions.
    * `GET /peer/v1/operator/agents/:slug/versions` - the versions `before` one.
    * `GET /peer/v1/operator/agents/:slug/versions/:n` - what that version changed.
    * `GET /peer/v1/operator/agents/:slug/edit` - what may be changed of it from there.
    * `POST /peer/v1/operator/agents/:slug` - saves, restores or archives it
      (`OnticWeb.ThreadLive.RemoteAgent`).

  One of the other domain reads as one that is not here.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedAgents
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{RemoteAgent, Thread}

  def index(conn, _params), do: json(conn, LinkedAgents.list(Scope.one(conn)))

  def show(conn, %{"slug" => slug}), do: answer(conn, LinkedAgents.page(slug, Scope.one(conn)))

  def versions(conn, %{"slug" => slug} = params) do
    with n when is_integer(n) <- number(params["before"]),
         do: answer(conn, LinkedAgents.versions(slug, n, Scope.one(conn))),
         else: (_none -> answer(conn, nil))
  end

  def changes(conn, %{"slug" => slug, "n" => n}) do
    with n when is_integer(n) <- number(n),
         do: answer(conn, LinkedAgents.changes(slug, n, Scope.one(conn))),
         else: (_none -> answer(conn, nil))
  end

  def edit(conn, %{"slug" => slug}) do
    only = Scope.one(conn)
    agent = LinkedAgents.edited(slug, only)
    answer(conn, agent && RemoteAgent.read_json(agent, only))
  end

  def save(conn, %{"slug" => slug} = params) do
    only = Scope.one(conn)

    with %{} = agent <- LinkedAgents.edited(slug, only),
         actor = {:owner, "peer:" <> conn.assigns.peer_name},
         {:ok, json} <- RemoteAgent.save_json(agent, params, only, actor) do
      # The pages of its own chat show what it runs on.
      with %{"saved" => _n} <- json, %Thread{} = thread <- Thread.load(slug), do: switched(thread)
      json(conn, json)
    else
      nil -> answer(conn, nil)
      {:error, words} -> conn |> put_status(422) |> json(%{error: words})
    end
  end

  defp switched(thread) do
    topic = Thread.topic(thread)
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, :switched})
  end

  defp answer(conn, nil),
    do: conn |> put_status(404) |> json(%{error: "No such agent or version is here."})

  defp answer(conn, json), do: json(conn, json)

  defp number("" <> _ = text) do
    with {n, ""} when n > 0 and n < 1_000_000_000 <- Integer.parse(text), do: n, else: (_ -> nil)
  end

  defp number(_none), do: nil
end
