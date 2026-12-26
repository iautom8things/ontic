defmodule OnticWeb.PreviewSessionController do
  @moduledoc """
  Signs the reader of a branch's preview in as the owner of its own empty data
  (ontic.worktrees.preview). Only a dev build has the route, and only `bin/preview`
  turns it on.
  """
  use OnticWeb, :controller

  def create(conn, _params) do
    if Ontic.Env.get(:preview, false),
      do: OnticWeb.UserAuth.log_in_user(conn, Ontic.Accounts.preview_owner()),
      else: send_resp(conn, 404, "Not found")
  end
end
