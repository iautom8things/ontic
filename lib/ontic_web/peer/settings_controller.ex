defmodule OnticWeb.Peer.SettingsController do
  @moduledoc """
  The settings of this machine for the owner on a linked one
  (ontic.web.shell.req.linked_settings). It takes the operator key only, and only over a link that
  sees all of this machine (`OnticWeb.Peer.WholeMachine`).

    * `GET /peer/v1/operator/settings` - what `OnticWeb.LinkedSettings.answer/0` tells.
    * `POST /peer/v1/operator/settings` - one change of the owner: what to `set`, its new value,
      and what the page had `seen`. Answers the settings after it.
  """
  use OnticWeb, :controller

  alias OnticWeb.LinkedSettings

  plug OnticWeb.Peer.WholeMachine

  def index(conn, _params), do: json(conn, LinkedSettings.answer())

  def change(conn, params) do
    case LinkedSettings.run(params) do
      :ok -> json(conn, LinkedSettings.answer())
      {:error, why} -> conn |> put_status(422) |> json(%{error: why})
    end
  end
end
