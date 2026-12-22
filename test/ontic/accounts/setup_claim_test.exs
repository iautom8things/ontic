defmodule Ontic.Accounts.SetupClaimTest do
  # Single-use setup claim lifecycle: SHA-256 digest-only storage, expiry,
  # attempt limits, replay refusal, invalid-changeset preservation, and
  # single-owner DB index enforcement.
  # async: false -- deletes and re-inserts the pre-committed baseline owner row under users_single_owner_index
  use Ontic.DataCase, async: false

  @moduletag :web_platform

  alias Ontic.Accounts
  alias Ontic.Accounts.{SetupClaim, User}
  alias Ontic.Repo

  setup do
    Repo.delete_all(User)
    :ok
  end

  @tag spec: "ontic.access.req.loopback_owner_claim"
  test "issues digest-only 10-minute claims, rotates prior claims, and consumes atomically on claim" do
    t0 = ~U[2026-12-12 12:00:00.000000Z]

    assert {:ok, first} = Accounts.issue_setup_claim(now: t0)
    assert first.code =~ ~r/\A[0-9A-Z]{5}-[0-9A-Z]{5}-[0-9A-Z]{5}-[0-9A-Z]{5}\z/
    assert DateTime.diff(first.expires_at, t0, :second) == 600

    # DB stores only the 32-byte SHA-256 digest, never the raw code
    [row] = Repo.all(SetupClaim)
    assert byte_size(row.token_digest) == 32
    refute row.token_digest == first.code
    assert row.token_digest == SetupClaim.digest(first.code)

    # Issuing a second claim invalidates the first immediately
    assert {:ok, second} = Accounts.issue_setup_claim(now: DateTime.add(t0, 10, :second))
    refute second.code == first.code

    assert {:error, {:invalid_code, 4}} =
             Accounts.claim_owner(
               first.code,
               %{email: "owner@example.com", password: "correct horse battery staple"},
               now: DateTime.add(t0, 15, :second)
             )

    # Invalid user password rolls back without consuming the valid claim code
    assert {:error, %Ecto.Changeset{valid?: false}} =
             Accounts.claim_owner(
               second.code,
               %{email: "owner@example.com", password: "short"},
               now: DateTime.add(t0, 20, :second)
             )

    assert Accounts.owner() == nil

    # Normalized input (lowercase, spaces instead of hyphens) claims ownership atomically
    messy_code = second.code |> String.downcase() |> String.replace("-", " ")

    assert {:ok, owner} =
             Accounts.claim_owner(
               messy_code,
               %{email: "Owner@Example.com", password: "correct horse battery staple"},
               now: DateTime.add(t0, 30, :second)
             )

    assert owner.email == "owner@example.com"
    assert Repo.aggregate(User, :count) == 1
    assert Enum.all?(Repo.all(SetupClaim), &(&1.consumed_at != nil))

    # Replay after consumption and issuing new claims are both refused with :owner_exists
    assert {:error, :owner_exists} =
             Accounts.claim_owner(
               second.code,
               %{email: "second@example.com", password: "another valid password"},
               now: DateTime.add(t0, 35, :second)
             )

    assert {:error, :owner_exists} =
             Accounts.issue_setup_claim(now: DateTime.add(t0, 40, :second))
  end

  @tag spec: "ontic.access.req.single_owner"
  test "users_single_owner_index refuses a raw second user row and create_owner consumes pending claims" do
    assert {:ok, _claim} = Accounts.issue_setup_claim()

    assert {:ok, owner} =
             Accounts.create_owner(%{
               email: "first@example.com",
               password: "correct horse battery staple"
             })

    assert owner.email == "first@example.com"
    assert Enum.all?(Repo.all(SetupClaim), &(&1.consumed_at != nil))

    # Even bypassing Accounts.create_owner/1, Postgres enforces single owner
    assert {:error, changeset} =
             %{email: "second@example.com", password: "another long password"}
             |> User.owner_changeset()
             |> Repo.insert()

    assert {"an owner already exists", opts} = changeset.errors[:email]
    assert opts[:constraint_name] == "users_single_owner_index"
    assert Repo.aggregate(User, :count) == 1
  end
end
