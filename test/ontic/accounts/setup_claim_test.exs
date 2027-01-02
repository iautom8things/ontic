defmodule Ontic.Accounts.SetupClaimTest do
  # Single-use setup claim lifecycle: SHA-256 digest-only storage, expiry,
  # attempt limits, replay refusal, invalid-changeset preservation, and
  # single-owner DB index enforcement.
  # async: false -- deletes and re-inserts the pre-committed baseline owner row under users_single_owner_index
  use Ontic.DataCase, async: false

  @moduletag :web_platform

  alias Ontic.Accounts
  alias Ontic.Accounts.{SetupClaim, User}
  alias Ontic.{Agents, Repo, Settings}
  alias Ontic.Safety.{AskFirst, Presets}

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

  @owner %{email: "owner@example.com", password: "correct horse battery staple"}
  @switches ~w(permission safety_preset ask_first_starts_free terminals new_links_allowed
               setup_pages_here linked_facts_confirmed)

  defp saved, do: Map.take(Settings.Resolve.export(), @switches)

  defp claim(opts, attrs \\ @owner) do
    {:ok, %{code: code}} = Accounts.issue_setup_claim()
    Accounts.claim_owner(code, attrs, opts)
  end

  @tag spec: "ontic.access.req.claim_preset"
  test "the picked preset and its switches are saved with the owner, and new agents follow it" do
    Ontic.TestEnv.put(Ontic.Terminals, backends: [])

    for {picked, on?} <- [{"standard", true}, {"locked", false}] do
      Repo.delete_all(User)
      assert {:ok, %User{}} = claim(preset: picked)

      assert saved() == %{
               "permission" => "ask",
               "safety_preset" => picked,
               "ask_first_starts_free" => on?,
               "terminals" => on?,
               "new_links_allowed" => on?,
               "setup_pages_here" => on?,
               "linked_facts_confirmed" => on?
             }

      assert to_string(Presets.picked()) == picked
      assert Presets.plan(Presets.picked()).switches == []
      assert AskFirst.starts_free?() == on?
      assert AskFirst.default(:run_free) == :ask
      assert Agents.Blueprints.apply_to_draft(%{}, "project_pm").permission == :ask
    end
  end

  @tag spec: "ontic.access.req.claim_preset"
  test "a claim that is refused saves no preset, and only Standard and Locked can be picked" do
    before = Settings.current(:workspace)

    for other <- ["open", "by_hand", "", "Locked", :locked, %{"a" => "b"}] do
      assert {:error, :unknown_preset} = claim(preset: other)
    end

    # None of them counted as a try, or used the code up.
    assert {:active, %{attempts_left: 5}} = Accounts.setup_claim_status()

    assert {:error, {:invalid_code, 4}} =
             Accounts.claim_owner("ZZZZZ-ZZZZZ-ZZZZZ-ZZZZZ", @owner, preset: "locked")

    assert {:error, %Ecto.Changeset{}} = claim([preset: "locked"], %{@owner | password: "short"})
    assert Accounts.owner() == nil
    assert Settings.current(:workspace) == before

    # A claim without a pick leaves the settings alone.
    assert {:ok, _owner} = claim([])
    assert {:error, :owner_exists} = Accounts.claim_owner("any", @owner, preset: "locked")
    assert Settings.current(:workspace) == before
    refute AskFirst.picked?()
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
