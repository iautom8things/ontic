defmodule OnticWeb.Peer.DraftController do
  @moduledoc """
  The owner changes the text of a draft that waits here from another machine
  (ontic.attention.linked_draft_edit), under `/peer/v1/operator/approvals/draft/:id`:

    * `POST .../revise` with `base`, the revision their page drew, and `texts`, as
      `Ontic.Holds.Draft.revise/5` takes them. It answers with the draft as it is now.
    * `GET .../versions` answers with the draft and all its versions. The snapshot carries only the
      current text, so an old one goes over the link when a card with versions is drawn.

  Neither sends a draft. Only a link that serves the draft's own domain gets here
  (`OnticWeb.Peer.Scope`), and no text enters the request log.
  """
  use OnticWeb, :controller

  alias Ontic.{Attention, Holds}
  alias Ontic.Holds.{Draft, Hold}
  alias OnticWeb.Peer.OperatorController
  alias OnticWeb.ThreadLive.Home

  def revise(conn, %{"id" => "hold-" <> ref, "base" => base, "texts" => %{} = texts})
      when is_integer(base) do
    if Enum.all?(texts, fn {_field, text} -> is_binary(text) or text == nil end) do
      case Draft.revise(ref, "ontic-peer-" <> conn.assigns.peer_name, base, texts) do
        {:ok, hold} ->
          :ok = Attention.broadcast()
          json(conn, %{hold: OperatorController.hold_json(hold)})

        {:error, :changed} ->
          refuse(conn, "changed")

        {:error, reason} ->
          refuse(conn, Home.message(reason))
      end
    else
      malformed(conn)
    end
  end

  def revise(conn, _params), do: malformed(conn)

  def versions(conn, %{"id" => "hold-" <> ref}) do
    case Holds.get(ref) do
      %Hold{kind: :draft} = hold ->
        versions =
          for version <- Draft.versions(hold), do: Map.take(version, ~w(n by fields)a)

        json(conn, %{hold: OperatorController.hold_json(hold), versions: versions})

      _other ->
        conn |> put_status(410) |> json(%{error: "gone"})
    end
  end

  def versions(conn, _params), do: malformed(conn)

  defp refuse(conn, words), do: conn |> put_status(409) |> json(%{error: words})

  defp malformed(conn),
    do: conn |> put_status(422) |> json(%{error: "Name the version you read and the new text."})
end
