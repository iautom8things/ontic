defmodule Ontic.ImageGenTest do
  # Where media.generate_image runs, against a test registry of Codex and
  # Grok profiles: Auto takes Codex first, then Grok, and never a work
  # profile for a personal thread; a custom pick and Off override it.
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
  test "Auto picks Codex by domain, falls back to Grok, and skips disabled profiles" do
    setting = ImageGen.setting()
    assert %{mode: :auto, saved?: false} = setting
    assert %{harness: :codex, profile: "home"} = ImageGen.resolve(:personal)
    assert %{harness: :codex, profile: "acme"} = ImageGen.resolve(:work)
    assert ImageGen.label(setting) == "Auto (Codex · home)"

    {:ok, _row} = Domains.set_profile_disabled(:owner, {:codex, "home"}, true)
    assert %{harness: :grok, profile: "home"} = ImageGen.resolve(:personal)
    assert %{harness: :codex, profile: "acme"} = ImageGen.resolve(:work)
  end

  @tag spec: "ontic.tools.image_gen_setting"
  test "a custom pick serves both domains, and Off turns it all off" do
    assert {:ok, %{mode: :custom, harness: :grok, saved?: true} = setting} =
             ImageGen.save({"grok", "home"})

    assert %{harness: :grok, profile: "home", model: nil} = ImageGen.resolve(:personal)

    # One audited singleton row, so each save is one ledger change by the owner.
    assert Ontic.ImageGen.Pick.__ledger__(:audited?)
    assert %{mode: :custom, harness: :grok} = Ontic.Repo.get!(Ontic.ImageGen.Pick, true)
    assert ImageGen.label(setting) == "Grok · home"

    assert {:ok, _work} = ImageGen.save({:codex, "acme"})
    assert %{harness: :codex, profile: "acme"} = ImageGen.resolve(:personal)
    assert %{harness: :codex, profile: "acme"} = ImageGen.resolve(:work)

    assert {:ok, off} = ImageGen.save(:off)
    assert ImageGen.label(off) == "Off"
    assert ImageGen.resolve(:work) == nil
    refute ImageGen.available?(:personal)

    assert {:error, "That profile cannot make images here."} = ImageGen.save({:claude, "home"})
    assert {:ok, %{mode: :auto}} = ImageGen.save(:auto)

    # The table itself refuses a custom pick that names no profile.
    assert {:error, _reason} =
             Ontic.Ledger.transact(:owner, "A custom pick with no profile", fn _change ->
               Ontic.Repo.get!(Ontic.ImageGen.Pick, true)
               |> Ontic.ImageGen.Pick.change(:custom, nil, nil)
               |> Ontic.Repo.update()
             end)
  end
end
