defmodule OnticWeb.Peer.LineRoutes do
  @moduledoc """
  The routes under `/peer/v1` that a machine answers over the event stream it holds open to
  another one (ontic.platform.line_requests). Both ends ask here: the one that asks sends
  nothing else, and the one that answers runs nothing else.

  Every read of the owner's pages is one, as the router has it, so a new page works over the
  stream as it does over a direct link. What stays closed is named here.

  Each group has a name, which a machine says when it opens its stream, so an older Ontic is
  asked for none.
  """
  alias OnticWeb.AgentRouter

  # That machine fetches and sends its messages itself, moving a conversation is no read,
  # and a preview is a WebSocket.
  @closed ~w(
    /peer/v1/outbox/pending
    /peer/v1/outbox/file
    /peer/v1/operator/threads/:slug/conversation
    /peer/v1/operator/threads/:slug/preview
  )

  # These stay open and say what changes.
  @streams ~w(
    /peer/v1/events
    /peer/v1/operator/threads/:slug/stream
  )

  @doc "Whether `path` is a stream that stays open, so that it takes no place of a read."
  @spec stream?(String.t()) :: boolean()
  def stream?(path),
    do:
      match?(
        %{route: route} when route in @streams,
        Phoenix.Router.route_info(AgentRouter, "GET", path, "127.0.0.1")
      )

  @doc "The groups this machine answers, as it names them when it opens a stream."
  @spec groups() :: [String.t()]
  def groups, do: ["reads"]

  @doc "The group that the route `method` `path` is in, or nil for one that no line carries."
  @spec group(String.t(), String.t()) :: String.t() | nil
  def group("GET", path) do
    case Phoenix.Router.route_info(AgentRouter, "GET", path, "127.0.0.1") do
      # An agent's own key opens these, and its questions have their own way (`Ontic.Fleet.Line`).
      %{route: "/peer/v1/agent/" <> _rest} -> nil
      %{route: "/peer/v1/" <> _rest = route} when route not in @closed -> "reads"
      _closed_or_unknown -> nil
    end
  end

  def group(_method, _path), do: nil
end
