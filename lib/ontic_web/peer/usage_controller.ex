defmodule OnticWeb.Peer.UsageController do
  @moduledoc """
  What this machine's sessions spent, for the owner on a linked machine
  (ontic.web.shell.req.linked_usage):

    * `GET /peer/v1/operator/usage` - sums per login and project and the quota pauses of
      `range` (day, week or month), of the domains the link serves, or of the one `domain`
      names.

    * `POST /peer/v1/operator/usage/measure` - asks the services for the limits of the logins
      here once more, as Refresh limits does, and answers `logins` as the snapshot has them:
      those of the domains the link serves.

    * `GET /peer/v1/operator/usage/entries` - what was used here after the mark `at`, `id` and
      `link`, a page at a time (`Ontic.Usage.ForLink`), for `Ontic.Usage.Linked`. With `who` it
      says only which install this is and the domains of the link.

  `OnticWeb.LinkedUsage` reads and asks the first two.
  """
  use OnticWeb, :controller

  alias Ontic.Logins
  alias Ontic.Usage.ForLink
  alias OnticWeb.LinkedUsage
  alias OnticWeb.Peer.ReadController

  def measure(conn, _params) do
    _measured = Logins.windows(force: true)
    json(conn, %{"logins" => ReadController.logins_json(conn.assigns.peer_domains)})
  end

  def entries(conn, %{"who" => _}), do: json(conn, ForLink.who(conn.assigns.peer_domains))

  def entries(conn, params) do
    with {:ok, at} <- time(params["at"]), {:ok, link} <- uuid(params["link"]) do
      mark = %{at: at, id: to_string(params["id"]), link: link}
      json(conn, ForLink.page(mark, conn.assigns.peer_domains))
    else
      :error -> conn |> put_status(422) |> json(%{error: "Send at as a time and link as an id."})
    end
  end

  defp time(nil), do: {:ok, nil}

  defp time(value) do
    with {:ok, %{microsecond: {us, _}} = at, 0} <- DateTime.from_iso8601(value),
         do: {:ok, %{at | microsecond: {us, 6}}},
         else: (_bad -> :error)
  end

  defp uuid(nil), do: {:ok, nil}
  defp uuid(value), do: Ecto.UUID.cast(value)

  def index(conn, params) do
    case LinkedUsage.answer(params, conn.assigns.peer_domains) do
      {:ok, summary} -> json(conn, summary)
      {:error, why} -> conn |> put_status(422) |> json(%{error: why})
    end
  end
end
