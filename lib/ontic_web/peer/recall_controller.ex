defmodule OnticWeb.Peer.RecallController do
  @moduledoc """
  `GET /peer/v1/agent/recall`: what this machine remembers about one project, for an
  agent on a linked machine (ontic.platform.peer_recall). It takes `question` and
  `repo`, or `slug` for a project without a repository, and answers as
  `Ontic.Memory.Linked.answer/4` does. The domain comes from the key that matched
  (`OnticWeb.Peer.PeerAuth`), never from the request.
  """
  use OnticWeb, :controller

  alias Ontic.Memory.Linked

  def show(conn, params),
    do: json(conn, Linked.answer(conn.assigns.peer_name, domain(conn), params))

  defp domain(%{assigns: %{peer_scope: :agent_work}}), do: :work
  defp domain(%{assigns: %{peer_scope: :agent_personal}}), do: :personal
end
