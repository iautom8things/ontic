defmodule OnticWeb.SetupController do
  @moduledoc """
  Handles the local-loopback owner claim POST (`POST /setup`) triggered by
  `OnticWeb.SetupLive` (ontic.access.req.loopback_owner_claim).

  Runs behind `OnticWeb.Plugs.LoopbackOnly`, CSRF protection, and
  `UserAuth.require_no_owner/2`. Atomically verifies and consumes the setup
  claim while creating the single owner and saving how agents work here, then signs the owner in with the
  60-day session cookie.
  """
  use OnticWeb, :controller

  alias Ontic.Accounts
  alias Ontic.Safety.Presets
  alias OnticWeb.{SetupLive, UserAuth}

  def create(conn, %{"setup" => params}) when is_map(params) do
    code = Map.get(params, "code", "")
    password = Map.get(params, "password", "")
    confirmation = Map.get(params, "password_confirmation")
    preset = Map.get(params, "preset")
    # When the claim is refused, the page comes back with the pick as it was.
    picked? = match?({:ok, _settings}, Presets.at_claim(preset))
    conn = if picked?, do: put_flash(conn, :preset, preset), else: conn

    if not is_binary(confirmation) or confirmation != password do
      refuse(conn, SetupLive.message(:password_mismatch))
    else
      owner = Map.take(params, ~w(email password))

      case Accounts.claim_owner(code, owner, preset: preset) do
        {:ok, user} ->
          conn |> clear_flash() |> UserAuth.log_in_user(user)

        {:error, :owner_exists} ->
          UserAuth.owner_exists_not_found(conn)

        {:error, %Ecto.Changeset{} = changeset} ->
          refuse(conn, first_changeset_error(changeset))

        {:error, reason} ->
          refuse(conn, SetupLive.message(reason))
      end
    end
  end

  def create(conn, _params) do
    refuse(conn, SetupLive.message(:empty_code))
  end

  defp refuse(conn, message) do
    conn
    |> put_flash(:error, message)
    |> redirect(to: ~p"/setup")
  end

  defp first_changeset_error(changeset) do
    errors =
      Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
        Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
          opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
        end)
      end)

    cond do
      msg = List.first(Map.get(errors, :email, [])) -> "Email #{msg}."
      msg = List.first(Map.get(errors, :password, [])) -> "Password #{msg}."
      true -> "Check your email and password and try again."
    end
  end
end
