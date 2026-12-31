defmodule OnticWeb.Peer.MemoryController do
  @moduledoc """
  The facts and decisions here for the owner on a linked machine
  (ontic.web.shell.req.linked_memory):

    * `GET /peer/v1/operator/memory` - one page of `tab` facts or decisions, narrowed by the words
      `q`, a `domain` and a `review`, after the cursor `after`, of what the link may see.
    * `POST /peer/v1/operator/memory` - one tap of the owner on a fact: `id`, `ask` and the version
      `seen`, with `value` for a correction and `change` for Undo.

    * `GET /peer/v1/operator/memory/kinds` - the kinds and link kinds (ontic.web.shell.req.linked_kinds),
      over a link that sees all of this machine.
    * `POST /peer/v1/operator/memory/kinds` - one tap of the owner on a kind: `ask`, `key` and the
      version `seen`, or undo of a `change`.

  `OnticWeb.LinkedMemory` and `OnticWeb.MemoryKinds` read and act.
  """
  use OnticWeb, :controller

  alias OnticWeb.{LinkedMemory, MemoryKinds}

  plug OnticWeb.Peer.WholeMachine when action in [:kinds, :kind_act]

  def index(conn, params), do: json(conn, LinkedMemory.answer(params, conn.assigns.peer_domains))

  def act(conn, params), do: reply(conn, LinkedMemory.run(params, conn.assigns.peer_domains))

  def kinds(conn, _params), do: json(conn, MemoryKinds.answer())
  def kind_act(conn, params), do: reply(conn, MemoryKinds.tap(params))

  defp reply(conn, {:ok, done}), do: json(conn, done)
  defp reply(conn, {:error, why}), do: conn |> put_status(422) |> json(%{error: why})
end
