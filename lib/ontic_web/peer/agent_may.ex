defmodule OnticWeb.Peer.AgentMay do
  @moduledoc """
  What the agents of a linked machine may do here (ontic.access.req.peer_agent_acts):
  write to agents, ask, and start, each by its own answer in that machine's entry
  (`Ontic.Instances`). It stands behind `OnticWeb.Peer.PeerAuth` on every
  `/peer/v1/agent` route, so a route that is added later is held too: a GET asks, the
  routes that carry a message or its files write, and any other call starts.

  A machine may always look after a worker, an eval run or a helper it started itself: ask what became of
  it, read it and stop it. Else work would run on that nobody there can end.

  While Recovery works at a boot only a question is answered, the rest gets 503 and the
  other machine tries again (`Ontic.Runtime.Recovery.running?/0`).

  A refusal answers 422 with the sentence `Ontic.Instances.refusal/2` gives. One for the list
  of threads also names the project leads that machine may write to, so an agent there still
  finds whom to ask.
  """
  @behaviour Plug

  import Plug.Conn

  alias Ontic.{Instances, Messages, Workers}

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{assigns: %{peer_name: peer}} = conn, _opts) do
    # Decoded, as the router reads it.
    path = conn.path_info |> Enum.drop(3) |> Enum.map(&URI.decode/1)
    act = act(conn.method, path)

    cond do
      not (may?(peer, act) or own?(path, conn.params, peer)) ->
        refuse(conn, :unprocessable_entity, Instances.refusal(peer, act) <> leads_for(conn, peer))

      act != :ask and Ontic.Runtime.Recovery.running?() ->
        refuse(conn, :service_unavailable, "#{Instances.name()} is still starting.")

      true ->
        conn
    end
  end

  # copy: agent
  defp leads_for(%{method: "GET", path_info: ["peer", "v1", "agent", "threads"]} = conn, peer),
    do: leads(peer, if(conn.assigns.peer_scope == :agent_personal, do: :personal, else: :work))

  defp leads_for(_conn, _peer), do: ""

  @doc """
  What a refusal of the list of threads adds: the project leads that an agent of `domain` on the
  machine `peer` may write to here, or "". `Ontic.Fleet.Line` says it too.
  """
  @spec leads(String.t(), :work | :personal) :: String.t()
  def leads(peer, domain) when is_binary(peer) do
    case Instances.may_write_here?(peer) && Messages.leads_for(peer, domain) do
      [_ | _] = leads ->
        " You can write to these PMs (leads) there: " <>
          Enum.map_join(leads, "; ", &"#{Instances.name()}/#{&1.to} (#{&1.name}, #{&1.project})") <>
          "."

      _none ->
        ""
    end
  end

  defp refuse(conn, status, why),
    do: conn |> put_status(status) |> Phoenix.Controller.json(%{error: why}) |> halt()

  defp act("GET", _path), do: :ask
  # It says what a place there wants to hear, and starts nothing here.
  defp act(_post, ["events", act]) when act in ~w(check read offer page ready), do: :ask
  defp act(_post, ["workers", "message"]), do: :write

  defp act(_post, ["messages", act]) when act in ~w(deliver from-chief to-operator file),
    do: :write

  defp act(_post, ["workers", "stop"]), do: :stop
  defp act(_post, _path), do: :start

  defp may?(peer, :ask), do: Instances.may_ask_here?(peer)
  defp may?(peer, :write), do: Instances.may_write_here?(peer)
  # Who may start work here may also stop what others started, as before.
  defp may?(peer, act) when act in [:start, :stop], do: Instances.may_start_here?(peer)

  defp own?(path, params, peer) do
    case {path, params} do
      {["workers", "status"], %{"start_id" => "" <> id}} ->
        Workers.own_start?(id, peer)

      {["workers", act], %{"ticket_ref" => "" <> ref}} when act in ~w(status read stop) ->
        Workers.started_from?(ref, peer)

      # How the helpers are that it asked here (`Ontic.Helpers.Guest.how/2`).
      {["tools", "helpers.asked"], _params} ->
        true

      # These reach only what that machine started (`Ontic.Evals.Guests`).
      {["evals", "runs", _id | _more], _params} ->
        true

      {["evals", "stop"], _params} ->
        true

      _other ->
        false
    end
  end
end
