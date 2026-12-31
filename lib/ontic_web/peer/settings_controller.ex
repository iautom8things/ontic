defmodule OnticWeb.Peer.SettingsController do
  @moduledoc """
  The settings of this machine for the owner on a linked one
  (ontic.web.shell.req.linked_settings). It takes the operator key only, and only over a link that
  sees all of this machine (`OnticWeb.Peer.WholeMachine`).

    * `GET /peer/v1/operator/settings` - what `OnticWeb.LinkedSettings.answer/2` tells.
    * `POST /peer/v1/operator/settings` - one change of the owner: what to `set`, its new value,
      and what the page had `seen`. Answers the settings after it.
    * `POST /peer/v1/operator/settings/servers` - one change of its MCP servers
      (`OnticWeb.LinkedServers.run/2`). What is wrong comes back as `errors` by field.
  """
  use OnticWeb, :controller

  alias OnticWeb.{LinkedServers, LinkedSettings}
  alias OnticWeb.Peer.Scope

  plug OnticWeb.Peer.WholeMachine

  def index(conn, _params), do: answer(conn)

  def change(conn, params) do
    case LinkedSettings.run(params, Scope.one(conn)) do
      :ok -> answer(conn)
      {:error, why} -> conn |> put_status(422) |> json(%{error: why})
    end
  end

  def servers(conn, params) do
    case LinkedServers.run(params, Scope.one(conn)) do
      {:ok, answer} -> json(conn, answer)
      {:error, errors} -> json(conn, %{errors: errors})
    end
  end

  defp answer(conn),
    do: json(conn, LinkedSettings.answer(Scope.one(conn), conn.assigns.peer_name))
end
