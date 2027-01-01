defmodule OnticWeb.Peer.CopiesController do
  @moduledoc """
  What the machine that keeps the copies of this temporary one asks here
  (ontic.platform.copy_receipts), behind the operator key:

    * `waiting` answers the next records, of the `kinds` it knows, that it has not confirmed.
    * `receipts` takes its receipts, each with `kind`, `key`, `version` and `sha256`.

  Both answer 409 unless this machine is temporary and that one said that it keeps its copies.
  Only the domains that both entries of the link have go over it.
  """
  use OnticWeb, :controller

  alias Ontic.Fleet.Copies.Receipts
  alias Ontic.Fleet.Served
  alias Ontic.Instances

  @most 500

  plug :kept_there

  def waiting(conn, %{"kinds" => kinds}) when is_list(kinds),
    do: json(conn, %{rows: Receipts.waiting(conn.assigns.peer_name, conn.assigns.copied, kinds)})

  def waiting(conn, _params), do: refuse(conn, 422, "Send kinds.")

  def receipts(conn, %{"receipts" => receipts})
      when is_list(receipts) and length(receipts) <= @most do
    read = Enum.map(receipts, &receipt/1)

    if nil in read,
      do: refuse(conn, 422, "Send receipts with kind, key, version and sha256."),
      else:
        json(conn, %{
          kept: Receipts.confirm(conn.assigns.peer_name, conn.assigns.copied, read)
        })
  end

  def receipts(conn, _params), do: refuse(conn, 422, "Send at most #{@most} receipts.")

  defp receipt(%{"kind" => kind, "key" => key, "version" => version, "sha256" => sha})
       when is_binary(kind) and is_binary(key) and is_binary(version) and is_binary(sha),
       do: %{kind: kind, key: key, version: version, sha256: sha}

  defp receipt(_other), do: nil

  defp kept_there(conn, _opts) do
    %{peer_name: name, peer_domains: domains} = conn.assigns

    if Instances.temporary?() and Served.keeps_copies?(name),
      do: assign(conn, :copied, Served.both(name, domains)),
      else: conn |> refuse(409, "This machine has no copies made on yours.") |> halt()
  end

  defp refuse(conn, status, why), do: conn |> put_status(status) |> json(%{error: why})
end
