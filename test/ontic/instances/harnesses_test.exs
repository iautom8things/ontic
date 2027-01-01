defmodule Ontic.Instances.HarnessesTest do
  # Which programs are on: installed is on, the owner's off wins, and one that a scan found
  # comes last wherever a program is picked by itself.
  use Ontic.DataCase, async: true, group: :logins

  @moduletag :domains
  @moduletag spec: "ontic.platform.enabled_harnesses"

  alias Ontic.{Canary, Domains, HostCatalog, ImageGen, Instances, Settings}
  alias Ontic.Instances.Harnesses
  alias Ontic.Runtime.Executables
  alias OnticWeb.AgentLive.Grid
  alias OnticWeb.ThreadLive.Thread

  @all [:claude, :codex, :antigravity, :grok]

  defp host!(listed, installed, fields \\ %{}) do
    Ontic.TestEnv.put(Instances.Config, enabled_harnesses: listed)
    fields = Map.put_new(fields, :profiles, Map.new(@all, &{&1, ["work"]}))
    HostCatalog.put_for_test(Map.put(fields, :installed, Map.new(@all, &{&1, &1 in installed})))
  end

  defp signed_in(pairs) do
    Map.new(pairs, &{&1, %{signed_in?: true, name: nil, at: DateTime.utc_now()}})
  end

  test "installed is on, also when the instance file leaves it out, and the owner's off wins" do
    host!([:claude, :grok], [:claude, :antigravity])
    assert Instances.enabled_harnesses() == [:claude, :antigravity]
    assert Harnesses.found?(:antigravity)
    refute Harnesses.found?(:claude)

    assert :ok = Harnesses.set(:owner, :antigravity, false)
    assert Instances.enabled_harnesses() == [:claude]
    assert Domains.refusal({:antigravity, "work"}) =~ "Antigravity is off. Turn it on in Settings"
    assert Domains.refusal({:claude, "work"}) == nil

    # On for a program that is not here offers nothing until it is installed.
    assert :ok = Harnesses.set(:owner, :codex, true)
    assert Instances.enabled_harnesses() == [:claude]
    host!([:claude, :grok], [:claude, :antigravity, :codex])
    assert Instances.enabled_harnesses() == [:claude, :codex]
    refute Harnesses.found?(:codex)
  end

  test "the file's list answers until the first scan has" do
    Ontic.TestEnv.put(Instances.Config, enabled_harnesses: [:claude, :codex])
    assert HostCatalog.snapshot().installed == nil
    assert Instances.enabled_harnesses() == [:claude, :codex]
    assert :ok = Harnesses.set(:owner, :codex, false)
    assert Instances.enabled_harnesses() == [:claude]
  end

  test "only the owner switches, and the limits beside it stay" do
    {:ok, _} = Settings.put_limits(:owner, %{"worker_cap" => 3}, 0)

    for actor <- [{:agent, "a"}, {:system, :seeds}, {:owner, "laptop"}],
        do: assert({:error, :owner_only} = Harnesses.set(actor, :codex, false))

    refute Harnesses.off?(:codex)
    assert :ok = Harnesses.set(:owner, :codex, false)
    assert Settings.limit(:worker_cap) == 3
    {:ok, _} = Settings.put_limits(:owner, %{"worker_cap" => 4}, 2)
    assert Harnesses.off?(:codex)
  end

  test "the canary, and what a picker offers, follow the switch" do
    host!(@all, [:claude, :codex])

    thread = %Thread{
      kind: :chat,
      version: %Ontic.Agents.Version{harness: :claude, profile: "work"}
    }

    offers = fn -> thread |> Thread.pairs() |> Enum.map(& &1.harness) |> Enum.uniq() end
    assert Canary.harnesses() == [:claude, :codex]
    assert offers.() == [:claude, :codex]

    :ok = Harnesses.set(:owner, :codex, false)
    assert Canary.harnesses() == [:claude]
    assert offers.() == [:claude]
    assert Enum.map(Grid.rows(nil, []), & &1.key) == [:claude]

    # An agent that runs on it still sees where it runs, and why nothing starts.
    row = Grid.find(Grid.rows(nil, [{:codex, "work"}]), :codex)
    assert row.off? and not row.allowed?
    assert Enum.all?(row.profiles, &(&1.reason =~ "Codex is off." and not &1.allowed?))
  end

  test "a found program never takes the place of one that was used before" do
    Ontic.TestEnv.put(Domains, defaults: %{})
    pair = {:antigravity, "work"}
    host!([:claude], [:claude, :antigravity], %{accounts: signed_in([pair])})
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, pair, :personal)

    # Its mark fits better, and it still comes last.
    assert {:ok, %{harness: :claude}} = Domains.default_runtime(:personal)
    assert {:claude, _} = Grid.default_login(Grid.rows(nil, []), {nil, nil}, :personal)
  end

  test "a found program needs a working login and, with both domains, a mark" do
    pair = {:codex, "work"}
    host!([:claude], [:claude, :codex])
    refute Domains.automatic?(Domains.snapshot(nil), pair)

    host!([:claude], [:claude, :codex], %{accounts: signed_in([{:codex, "new"}])})
    refute Domains.automatic?(Domains.snapshot(nil), {:codex, "new"})
    Ontic.TestEnv.put(Instances.Config, enabled_harnesses: [:claude], domains: [:work])
    assert Domains.automatic?(Domains.snapshot(nil), {:codex, "new"})

    Ontic.TestEnv.put(Instances.Config, enabled_harnesses: [:claude])
    {:ok, _} = Domains.set_profile_domain(:owner, {:codex, "new"}, :work)
    assert Domains.automatic?(Domains.snapshot(nil), {:codex, "new"})
  end

  test "Auto for images keeps the program it had when another is found" do
    choice = fn harness, found? ->
      %{harness: harness, profile: "work", domain: :work, automatic?: true, found?: found?}
    end

    auto = %{mode: :auto}

    assert %{harness: :grok} =
             ImageGen.resolve(:work, auto, [choice.(:codex, true), choice.(:grok, false)])

    assert %{harness: :codex} = ImageGen.resolve(:work, auto, [choice.(:codex, true)])
    assert nil == ImageGen.resolve(:work, auto, [%{choice.(:codex, true) | automatic?: false}])
  end

  test "a shim without its program is not an installed program" do
    dir = Ontic.TestTmp.dir!("shims")
    Ontic.TestEnv.put(Instances.Config, seed_set: :home)
    Ontic.TestEnv.put(Ontic.Runtime.Launch, shim_dir: dir, grok: Path.join(dir, "grok"))

    for {name, body} <- [{"claude", "echo /opt/claude"}, {"codex", "exit 127"}, {"agy", "exit 3"}] do
      File.write!(
        Path.join(dir, name),
        "#!/bin/sh\n# AGENT_SHIM_RESOLVE=1 prints the program\n#{body}\n"
      )

      File.chmod!(Path.join(dir, name), 0o755)
    end

    assert Executables.program_installed?(:claude)
    refute Executables.program_installed?(:codex)
    # A shim that fails for another reason proves nothing.
    assert Executables.program_installed?(:antigravity)
    refute Executables.program_installed?(:grok)

    # The program itself is never started to ask, and a pin to a shim is asked too.
    ran = Path.join(dir, "ran")
    File.write!(Path.join(dir, "codex"), "#!/bin/sh\ntouch #{ran}\nexit 127\n")
    assert Executables.program_installed?(:codex)
    refute File.exists?(ran)

    File.write!(Path.join(dir, "codex"), "#!/bin/sh\n# AGENT_SHIM_RESOLVE\nexit 127\n")
    Ontic.TestEnv.put(Executables, codex: Path.join(dir, "codex"))
    refute Executables.program_installed?(:codex)
  end

  test "a program that is nowhere on the machine is named by its harness" do
    Ontic.TestEnv.put(:service_path, Ontic.TestTmp.dir!("empty-bin"))
    assert Executables.candidate(:grok) == {:error, {:no_executable, :grok}}
  end

  test "Ontic's own model and helpers stop at a program that is off, and say so" do
    host!([:claude, :codex], [:claude, :codex])

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Pick a model", fn _change ->
        pick = %Ontic.JobModel{job: :small, domain: :work, harness: :codex}
        {:ok, Ontic.Repo.insert!(%{pick | model: "gpt", profile: "work"})}
      end)

    assert %{harness: :codex} = Ontic.House.pick(:work)

    :ok = Harnesses.set(:owner, :codex, false)
    refute match?(%{harness: :codex}, Ontic.House.pick(:work))
    assert Ontic.House.setting(:work).why =~ "Codex is off. Turn it on"

    assert {:error, "On " <> why} =
             Ontic.Workers.Admission.login(%{harness: :codex, profile: "work"}, "here")

    assert why =~ "Codex is off."
  end

  test "a form preselects a found program only once it may be picked by itself" do
    host!([], [:codex], %{profiles: %{codex: ["new"]}, accounts: signed_in([{:codex, "new"}])})
    login = fn from -> nil |> Grid.rows([]) |> Grid.default_login(from, :work) end
    assert login.({:claude, "work"}) == nil
    # The owner clicked Codex: then its login shows.
    assert login.({:codex, nil}) == {:codex, "new"}
    {:ok, _} = Domains.set_profile_domain(:owner, {:codex, "new"}, :work)
    assert login.({:claude, "work"}) == {:codex, "new"}
  end
end
