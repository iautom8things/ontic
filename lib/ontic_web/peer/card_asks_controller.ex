defmodule OnticWeb.Peer.CardAsksController do
  @moduledoc """
  The owner's questions about a card that waits here, asked from another machine
  (ontic.attention.linked_card_asks). This machine picks the login, reads the files and keeps the
  answer. All of it stays under `/peer/v1/operator/approvals/:kind/:id/asks`:

    * `POST` asks `question` and answers with the row of it at once. It needs the `digest` of the
      card they saw, and `domain` when a card has none. An `idempotency_key` that came before gets
      the same answer again.
    * `GET` answers all questions of the card, whether it still waits, and its detail and digest now.
    * `POST .../stop` stops the question that runs.
    * `POST .../source` gives what an answer is read from, when this machine has no login for it
      and the other one has: the card, the conversation and the folders, or with `read` the files.

  None of them decides anything. Only a link that serves the card's own domain gets here
  (`OnticWeb.Peer.Scope`).
  """
  use OnticWeb, :controller

  alias Ontic.Attention.Row
  alias Ontic.Cards.Asks
  alias Ontic.Fleet.{Remote, Store}
  alias OnticWeb.Peer.{OperatorController, ScribeNote}

  def create(conn, params) do
    peer = conn.assigns.peer_name
    key = params["idempotency_key"] && {:card_ask, peer, params["idempotency_key"]}

    case key && Store.idem_get(key) do
      {status, body} ->
        answer(conn, status, body)

      nil ->
        {status, body} = with_card(conn, params, &ask(&1, params, peer))
        if key && status == 200, do: Store.idem_put(key, {status, body})
        answer(conn, status, body)
    end
  end

  def index(conn, %{"id" => id} = params) do
    {status, body} =
      case with_card(conn, params, &{200, seen(&1)}) do
        {410, _gone} -> {200, %{waiting: false}}
        other -> other
      end

    body =
      if status == 200, do: Map.put(body, :asks, Enum.map(Asks.list(id), &json_of/1)), else: body

    answer(conn, status, body)
  end

  def stop(conn, %{"id" => id} = params) do
    {status, body} =
      with_card(conn, params, fn _row ->
        Asks.stop(id)
        {200, %{outcome: "stopped"}}
      end)

    answer(conn, status, body)
  end

  def source(conn, params) do
    {status, body} =
      with_card(conn, params, fn row ->
        as_seen(row, params, fn ->
          case Asks.source(row, List.wrap(params["read"])) do
            {:ok, source} -> {200, source}
            {:error, words} -> {422, %{error: words}}
          end
        end)
      end)

    answer(conn, status, body)
  end

  defp ask(row, params, peer) do
    as_seen(row, params, fn ->
      case Asks.ask(row, text(params["question"]),
             domain: domain(params["domain"]),
             by: "peer:" <> peer
           ) do
        {:ok, ask} -> {200, %{ask: json_of(ask)}}
        {:pick, domains} -> {409, %{pick: domains}}
        {:error, words} -> {422, %{error: words}}
      end
    end)
  end

  defp as_seen(row, params, fun) do
    if params["digest"] == Remote.digest(OperatorController.detail(row)),
      do: fun.(),
      else: {409, %{error: "The card changed since you saw it. Read it again, then ask."}}
  end

  defp seen(row) do
    detail = OperatorController.detail(row)
    %{waiting: true, detail: detail, digest: Remote.digest(detail)}
  end

  defp with_card(conn, %{"kind" => kind, "id" => id}, fun) do
    with nil <- ScribeNote.refusal(id, conn.assigns[:peer_domains] || []),
         %Row{} = row <- Asks.waiting(id),
         true <- to_string(row.kind) == kind do
      fun.(row)
    else
      {status, body} -> {status, body}
      _gone -> {410, %{error: "This card no longer waits."}}
    end
  end

  defp json_of(ask) do
    ask
    |> Map.take(~w(id n question reply reads status error harness model changes revision)a)
    |> Map.put(:at, DateTime.to_iso8601(ask.inserted_at))
  end

  defp text(text) when is_binary(text), do: text
  defp text(_other), do: ""

  defp domain("work"), do: :work
  defp domain("personal"), do: :personal
  defp domain(_other), do: nil

  defp answer(conn, status, body), do: conn |> put_status(status) |> json(body)
end
