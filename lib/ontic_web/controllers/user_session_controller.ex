defmodule OnticWeb.UserSessionController do
  @moduledoc """
  POST /login and DELETE /logout (ontic.access.req.password_sign_in,
  ontic.access.req.sign_out). LoginLive's form posts here once the password is
  filled in, so the session cookie is set on a plain HTTP response.
  """
  use OnticWeb, :controller

  alias Ontic.Accounts
  alias OnticWeb.{LoginLive, UserAuth}

  def create(conn, %{"user" => %{"password" => password} = params})
      when is_binary(password) and password != "" do
    with email when is_binary(email) <- params["email"],
         %Accounts.User{} = user <- Accounts.get_user_by_email_and_password(email, password) do
      UserAuth.log_in_user(conn, user)
    else
      _ -> refuse(conn, :wrong_password)
    end
  end

  def create(conn, _params), do: refuse(conn, :empty_password)

  def delete(conn, _params), do: UserAuth.log_out_user(conn)

  # Back to the form with the reason. No counter, delay or lockout
  # (ontic.access.req.no_lockout).
  defp refuse(conn, reason) do
    conn
    |> put_flash(:error, LoginLive.message(reason))
    |> redirect(to: ~p"/login")
  end
end
