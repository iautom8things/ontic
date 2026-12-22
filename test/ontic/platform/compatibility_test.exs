defmodule Ontic.Platform.CompatibilityTest do
  # Pinned scrubbed compatibility snapshots for both existing production host
  # shapes: Home (homebox) and Work-only (annex). Fails on unexplained drift in
  # instance config, domain grants, boards, links, Look, writing rules, usage,
  # gate/policy, peers, or scheduling without reading real host config or
  # ontic_prod. Full OS-env-isolated launch snapshots run alongside seed
  # verification in `Ontic.Platform.CompatibilitySeedsTest`.
  use Ontic.DataCase, async: true

  @moduletag :ops
  @moduletag :platform

  alias Ontic.{Canary, CompatibilityFixtures}

  describe "Home (homebox) compatibility contract" do
    @tag spec: "ontic.platform.compatibility_fixtures"
    test "matches pinned scrubbed Home host baseline with zero drift" do
      fx = CompatibilityFixtures.home_fixture() |> CompatibilityFixtures.apply_env!()
      snap = CompatibilityFixtures.snapshot(fx, include_launch?: false)
      expected = CompatibilityFixtures.expected_home_snapshot(include_launch?: false)

      diffs = CompatibilityFixtures.diff_snapshots(expected, snap)
      assert diffs == [], CompatibilityFixtures.format_diff(diffs)

      # Reproducibility: a second capture produces zero diff
      assert CompatibilityFixtures.diff_snapshots(
               snap,
               CompatibilityFixtures.snapshot(fx, include_launch?: false)
             ) == []
    end
  end

  describe "Work-only (annex) compatibility contract" do
    @tag spec: "ontic.platform.compatibility_fixtures"
    test "matches pinned scrubbed Work-only host baseline with zero drift" do
      fx =
        CompatibilityFixtures.work_only_fixture(enabled_harnesses: ["claude", "codex"])
        |> CompatibilityFixtures.apply_env!()

      snap = CompatibilityFixtures.snapshot(fx, include_launch?: false)
      expected = CompatibilityFixtures.expected_work_only_snapshot(include_launch?: false)

      diffs = CompatibilityFixtures.diff_snapshots(expected, snap)
      assert diffs == [], CompatibilityFixtures.format_diff(diffs)

      # Canary follows enabled_harnesses strictly
      Ontic.TestEnv.put(Ontic.Instances.Config,
        id: snap.instance.parsed.id,
        name: "annex",
        domains: [:work],
        seed_set: :work,
        enabled_harnesses: [:claude]
      )

      assert Canary.harnesses() == [:claude]
    end
  end
end
