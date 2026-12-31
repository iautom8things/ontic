defmodule OnticWeb.Peer.LineRoutes do
  @moduledoc """
  The routes under `/peer/v1` that a machine answers over the event stream it holds open to
  another one (ontic.platform.line_requests). Both ends ask here: the one that asks sends
  nothing else, and the one that answers runs nothing else.

  Every read of the owner's pages is one, and every act, as the router has them, so a new page
  works over the stream as it does over a direct link. What stays closed is named here.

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

  # These carry files or whole conversations, which are no words of a page.
  @closed_acts ~w(
    /peer/v1/operator/threads/:slug/files
    /peer/v1/operator/projects/:slug/uploads
    /peer/v1/operator/moves/:id
    /peer/v1/operator/moves/:id/conversation
    /peer/v1/operator/backfill/sessions
    /peer/v1/operator/backfill/sessions/fetch
  )

  @doc "The groups this machine answers, as it names them when it opens a stream."
  @spec groups() :: [String.t()]
  def groups, do: ["reads", "acts"]

  @doc "The group that the route `method` `path` is in, or nil for one that no line carries."
  @spec group(String.t(), String.t()) :: String.t() | nil
  def group(method, path) do
    case {method, Phoenix.Router.route_info(AgentRouter, method, path, "127.0.0.1")} do
      # An agent's own key opens these, and its questions have their own way (`Ontic.Fleet.Line`).
      {_method, %{route: "/peer/v1/agent/" <> _rest}} ->
        nil

      {"GET", %{route: "/peer/v1/" <> _rest = route}} when route not in @closed ->
        "reads"

      {"POST", %{route: "/peer/v1/operator/" <> _ = route}} when route not in @closed_acts ->
        "acts"

      _closed_or_unknown ->
        nil
    end
  end
end
