defmodule OnticWeb.Peer.PageController do
  @moduledoc """
  Hands a request of a linked machine for a setup page to `OnticWeb.PageEndpoint`, with its
  sockets and assets (ontic.decision.peer_ui_embed). `OnticWeb.Peer.PageLink` says which machine
  may.
  """
  use OnticWeb, :controller

  alias OnticWeb.PageEndpoint
  alias OnticWeb.Peer.PageLink

  def show(conn, %{"path" => path}) do
    name = conn.assigns.peer_name
    serves = PageLink.serves(conn)

    if PageLink.may?(name, serves) do
      conn |> bare(path) |> PageEndpoint.enter(name, serves) |> halt()
    else
      why = "#{Ontic.Instances.name()} shows #{name} no setup pages."
      conn |> put_status(403) |> json(%{error: why})
    end
  end

  # With the path that the browser asked for, and without what this router read from the request or
  # set for its own answers.
  defp bare(conn, path) do
    unread = %Plug.Conn.Unfetched{aspect: :params}

    %{
      conn
      | path_info: path,
        request_path: Enum.join([PageEndpoint.prefix() | path], "/"),
        params: unread,
        query_params: %{unread | aspect: :query_params},
        path_params: %{},
        private: Map.reject(conn.private, fn {key, _} -> phoenix?(key) end)
    }
  end

  defp phoenix?(key), do: key |> Atom.to_string() |> String.starts_with?("phoenix_")
end
