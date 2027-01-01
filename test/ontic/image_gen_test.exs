defmodule Ontic.ImageGenTest do
  # Where media.generate_image runs, against a test registry of Codex and
  # Grok profiles: Automatic takes Codex first, then Grok, and never a work
  # profile for a personal thread; each domain's pick and Off override it.
  use Ontic.DataCase, async: true, group: :logins

  @moduletag :tools

  alias Ontic.{Domains, ImageGen}

  setup do
    root = Ontic.TestTmp.dir!("image-gen-registry")

    for {harness, names} <- [codex: ~w(acme home), grok: ~w(home), claude: ~w(home)] do
      dir = Path.join(root, "#{harness}-profiles")
      File.mkdir_p!(dir)
      profiles = Map.new(names, &{&1, %{"config_dir" => Path.join(root, "#{harness}-#{&1}")}})
      File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"profiles" => profiles}))
    end

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)

    for {profile, domain} <- [
          {{:codex, "acme"}, :work},
          {{:codex, "home"}, :personal},
          {{:grok, "home"}, :personal},
          {{:antigravity, "default"}, :personal}
        ] do
      {:ok, _row} = Domains.set_profile_domain(:owner, profile, domain)
    end

    :ok
  end

  @tag spec: "ontic.tools.image_gen_setting"
  test "Automatic picks Codex by domain, falls back to Grok, and skips disabled profiles" do
    assert [%{domain: :work, saved: nil}, %{domain: :personal, saved: nil}] = ImageGen.settings()
    assert %{harness: :codex, profile: "home", model: nil} = ImageGen.resolve(:personal)
    assert %{harness: :codex, profile: "acme"} = ImageGen.resolve(:work)

    {:ok, _row} = Domains.set_profile_disabled(:owner, {:codex, "home"}, true)
    assert %{harness: :grok, profile: "home"} = ImageGen.resolve(:personal)
    assert %{harness: :codex, profile: "acme"} = ImageGen.resolve(:work)
  end

  @tag spec: "ontic.tools.image_gen_setting"
  test "each domain has its own pick, and Off is for one domain or both" do
    pick = {"grok", "home", ImageGen.model()}
    assert :ok = ImageGen.save_picks(personal: pick)
    assert %{harness: :grok, profile: "home", model: nil} = ImageGen.resolve(:personal)
    assert %{harness: :codex, profile: "acme"} = ImageGen.resolve(:work)

    # A login of the other domain, and one that makes no pictures.
    assert {:error, "That profile is not one" <> _} = ImageGen.save_picks(work: pick)

    assert {:error, "That profile is not one" <> _} =
             ImageGen.save_picks(personal: {:claude, "home", ImageGen.model()})

    assert :ok = ImageGen.save_picks(work: :off)
    assert %{turned_off?: true, saved: nil, now: nil} = ImageGen.setting(:work)
    refute ImageGen.available?(:work)
    assert ImageGen.available?(:personal)

    assert :ok = ImageGen.save_picks(work: :automatic, personal: :off)
    assert ImageGen.available?(:work)
    refute ImageGen.available?(:personal)
  end

  @tag spec: "ontic.tools.image_gen_setting"
  test "a pick that cannot run gives way to Automatic, and says why" do
    assert :ok = ImageGen.save_picks(personal: {:grok, "home", ImageGen.model()})
    {:ok, _row} = Domains.set_profile_disabled(:owner, {:grok, "home"}, true)
    assert %{saved: %{harness: :grok}, why: why, now: now} = ImageGen.setting(:personal)
    assert why == "Grok home is disabled."
    assert %{harness: :codex, profile: "home"} = now
    assert %{harness: :codex} = ImageGen.resolve(:personal)
  end
end
