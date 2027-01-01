defmodule Ontic.AccountsFixtures do
  @moduledoc """
  The owner and session tokens for tests. Each test's sandbox holds its own
  owner, so async tests can all use owner@example.com.
  """

  import Ecto.Query

  alias Ontic.Accounts

  def owner_email, do: "owner@example.com"
  def owner_password, do: "correct horse battery staple"

  @doc """
  Pre-commits the default test owner once in `test/test_helper.exs` so async
  tests read it without contending on `users_single_owner_index`.
  """
  def seed_owner! do
    Accounts.owner() ||
      case Accounts.create_owner(%{email: owner_email(), password: owner_password()}) do
        {:ok, owner} -> owner
        {:error, :owner_exists} -> Accounts.owner()
      end
  end

  def owner_fixture(attrs \\ %{}) do
    attrs = Map.new(attrs)

    if attrs == %{} do
      Accounts.owner() || create_owner!(attrs)
    else
      create_owner!(attrs)
    end
  end

  defp create_owner!(attrs) do
    {:ok, owner} =
      attrs
      |> Enum.into(%{email: owner_email(), password: owner_password()})
      |> Accounts.create_owner()

    owner
  end

  @doc "Moves a session token's insert time by `amount` `unit`s; negative is the past."
  def offset_user_token(token, amount, unit) do
    at = DateTime.add(DateTime.utc_now(), amount, unit)

    Ontic.Repo.update_all(
      from(t in Accounts.UserToken, where: t.token == ^Accounts.UserToken.hash(token)),
      set: [inserted_at: at]
    )
  end
end
