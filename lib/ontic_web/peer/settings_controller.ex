defmodule OnticWeb.Peer.SettingsController do
  @moduledoc """
  The settings of this machine for the owner on a linked one
  (ontic.web.shell.req.linked_settings). It takes the operator key only, and only over a link that
  manages this machine (`OnticWeb.Peer.WholeMachine`).

    * `GET /peer/v1/operator/settings` - what `OnticWeb.LinkedSettings.answer/2` tells.
    * `POST /peer/v1/operator/settings` - one change of the owner: what to `set`, its new value,
      and what the page had `seen`. Answers the settings after it.
    * `POST /peer/v1/operator/settings/servers` - one change of its MCP servers
      (`OnticWeb.LinkedServers.run/2`). What is wrong comes back as `errors` by field.
    * `POST /peer/v1/operator/settings/github` - one tap on its GitHub accounts or on the sign-in
      to one (`OnticWeb.LinkedGithub.run/2`), with `errors` as well.
    * `POST /peer/v1/operator/settings/teardown` - how a temporary machine stands before its end,
      and one tap on that (`OnticWeb.LinkedTeardown.run/2`), with `errors` as well.
  """
  use OnticWeb, :controller

  alias OnticWeb.{LinkedGithub, LinkedServers, LinkedSettings, LinkedTeardown}
  alias OnticWeb.Peer.Scope

  plug OnticWeb.Peer.WholeMachine when action != :teardown
  # It names folders and branches of both domains.
  plug OnticWeb.Peer.WholeMachine, [all: true] when action == :teardown

  def index(conn, _params), do: answer(conn)

  def change(conn, params) do
    case LinkedSettings.run(params, Scope.one(conn)) do
      :ok -> answer(conn)
      {:error, why} -> conn |> put_status(422) |> json(%{error: why})
    end
  end

  def servers(conn, params), do: done(conn, LinkedServers.run(params, Scope.one(conn)))
  def teardown(conn, params), do: done(conn, LinkedTeardown.run(params, conn.assigns.peer_name))
  def github(conn, params), do: done(conn, LinkedGithub.run(params, Scope.one(conn)))

  defp done(conn, {:ok, answer}), do: json(conn, answer)
  defp done(conn, {:error, errors}), do: json(conn, %{errors: errors})

  defp answer(conn),
    do: json(conn, LinkedSettings.answer(Scope.one(conn), conn.assigns.peer_name))
end
