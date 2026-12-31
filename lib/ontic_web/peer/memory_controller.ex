defmodule OnticWeb.Peer.MemoryController do
  @moduledoc """
  The facts and decisions here for the owner on a linked machine
  (ontic.web.shell.req.linked_memory):

    * `GET /peer/v1/operator/memory` - one page of `tab` facts or decisions, narrowed by the words
      `q`, a `domain` and a `review`, after the cursor `after`, of what the link may see.
    * `POST /peer/v1/operator/memory` - one tap of the owner on a fact: `id`, `ask` and the version
      `seen`, with `value` for a correction and `change` for Undo.

  The rest is for a link that sees all of this machine:

    * `GET /peer/v1/operator/memory/kinds` - the kinds and link kinds (ontic.web.shell.req.linked_kinds).
    * `POST /peer/v1/operator/memory/kinds` - one tap of the owner on a kind: `ask`, `key` and the
      version `seen`, or undo of a `change`.
    * `GET /peer/v1/operator/memory/people` - one page of the people, by `q` and `domain`
      (ontic.web.shell.req.linked_merge).
    * `GET /peer/v1/operator/memory/thing` - the thing `id` and those that can be the same, by `words`.
    * `GET /peer/v1/operator/memory/merge` - what a merge of `goes` into `stays` would do.
    * `POST /peer/v1/operator/memory/merge` - the owner's merge with what the page had `seen`, or
      `take_back` of one.

  `OnticWeb.LinkedMemory`, `OnticWeb.MemoryKinds` and `OnticWeb.MemoryThings` read and act.
  """
  use OnticWeb, :controller

  alias OnticWeb.{LinkedMemory, MemoryKinds, MemoryThings}
  alias OnticWeb.Peer.Scope

  plug OnticWeb.Peer.WholeMachine, [all: true] when action not in [:index, :act]

  def index(conn, params) do
    domains = conn.assigns.peer_domains
    json(conn, LinkedMemory.answer(params, domains, nil, Scope.manages?(conn)))
  end

  # A fact of a project that the owner opened with all of it takes the same taps.
  def act(conn, params) do
    domains =
      case Scope.wide_reach(conn) do
        {:opened, _only} = reach -> reach
        _own -> conn.assigns.peer_domains
      end

    reply(conn, LinkedMemory.run(params, domains))
  end

  def kinds(conn, _params), do: json(conn, MemoryKinds.answer())
  def kind_act(conn, params), do: reply(conn, MemoryKinds.tap(params))

  def people(conn, params), do: json(conn, MemoryThings.people_answer(params))
  def merge_act(conn, params), do: reply(conn, MemoryThings.tap(params))

  def thing(conn, params) do
    words = with words when not is_binary(words) <- params["words"], do: ""

    reply(
      conn,
      with({:ok, id} <- MemoryThings.id(params["id"]), do: MemoryThings.thing(nil, id, words))
    )
  end

  def preview(conn, params) do
    reply(
      conn,
      with(
        {:ok, stays} <- MemoryThings.id(params["stays"]),
        {:ok, goes} <- MemoryThings.id(params["goes"]),
        do: MemoryThings.preview(nil, stays, goes)
      )
    )
  end

  defp reply(conn, {:ok, done}), do: json(conn, done)
  defp reply(conn, {:error, why}), do: conn |> put_status(422) |> json(%{error: why})
end
