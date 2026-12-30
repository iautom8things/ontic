defmodule Ontic.HostCatalog.TranscriptsTest do
  # Which made-up programs are set to delete their transcripts, in a home of the test's own.
  use ExUnit.Case, async: true

  @moduletag :ops

  import ExUnit.CaptureLog

  alias Ontic.HostCatalog
  alias Ontic.HostCatalog.Transcripts

  @secret "not-a-real-credential"

  setup do
    Ontic.TestEnv.mark_async()
    home = Ontic.TestTmp.dir!("transcripts")
    Ontic.TestEnv.put(Transcripts, home: home)
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: Path.join(home, "registries"))
    %{home: home}
  end

  defp settings!(home, dir, settings) do
    dir = Path.join(home, dir)
    File.mkdir_p!(dir)
    text = if is_binary(settings), do: settings, else: Jason.encode!(settings)
    File.write!(Path.join(dir, "settings.json"), text)
  end

  defp registry!(home, registry) do
    dir = Path.join(home, "registries/claude-profiles")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "config.json"), Jason.encode!(registry))
  end

  defp scan(names \\ []), do: Transcripts.scan(names, fn _path, read -> read.() end)
  defp states, do: for(f <- scan(), do: {f.place |> Path.basename(), f.state, f.days})

  @tag spec: "ontic.platform.transcripts_kept"
  test "a Claude profile that deletes transcripts is found, and one that keeps them is not",
       %{home: home} do
    settings!(home, ".claude", %{"env" => %{"KEY" => @secret}})
    settings!(home, ".claude-edge", %{"cleanupPeriodDays" => 3_650})
    settings!(home, ".claude-kept", %{"cleanupPeriodDays" => 99_999})
    settings!(home, ".claude-odd", %{"cleanupPeriodDays" => @secret})
    settings!(home, ".claude-short", %{"cleanupPeriodDays" => 3_649})
    settings!(home, ".claude-torn", ~s({"env": "#{@secret}))
    File.mkdir_p!(Path.join(home, ".claude-new/projects"))
    # A helper's folder, a file and another program's folder are no profiles.
    File.mkdir_p!(Path.join(home, ".claude-telemetry/bin"))
    File.write!(Path.join(home, ".claude-notes"), "")
    settings!(home, ".clauder", %{})

    assert states() == [
             {".claude", :unset, nil},
             {".claude-new", :missing, nil},
             {".claude-odd", :unset, nil},
             {".claude-short", :days, 3_649},
             {".claude-torn", :unreadable, nil}
           ]

    refute inspect(scan()) =~ @secret
    refute inspect(scan()) =~ home
  end

  @tag spec: "ontic.platform.transcripts_kept"
  test "a profile Ontic knows counts wherever its home is, once, and an archived one does not",
       %{home: home} do
    settings!(home, ".claude-old", %{})
    settings!(home, "elsewhere/client", %{})
    settings!(home, ".claude-main", %{})
    File.ln_s!(Path.join(home, ".claude-main"), Path.join(home, ".claude"))
    dir = &%{"config_dir" => Path.join(home, &1)}

    registry!(home, %{
      "profiles" => %{
        "client" => dir.("elsewhere/client"),
        "main" => dir.(".claude-main"),
        "unused" => dir.(".claude-unused")
      },
      "archived_profiles" => %{"old" => dir.(".claude-old")}
    })

    assert for(f <- scan(~w(client main unused)), do: f.profile) == ["client", "main"]
  end

  @tag spec: "ontic.platform.transcripts_kept"
  test "Gemini is found unless its retention is off", %{home: home} do
    state = fn settings ->
      settings!(home, ".gemini", settings)
      for f <- scan(), do: {f.program, f.state, f.days}
    end

    retention = &%{"general" => %{"sessionRetention" => &1}}

    assert state.(retention.(%{"enabled" => false, "maxAge" => "30d"})) == []
    assert state.(retention.(%{"enabled" => true, "maxAge" => "120d"})) == [{:gemini, :on, 120}]
    assert state.(retention.(%{"enabled" => true, "maxAge" => "4w"})) == [{:gemini, :on, 28}]
    assert state.(retention.(%{"enabled" => true, "maxAge" => @secret})) == [{:gemini, :on, nil}]
    assert state.(retention.(%{"maxAge" => "7d"})) == [{:gemini, :unset, 7}]
    assert state.(%{"general" => @secret}) == [{:gemini, :unset, nil}]
    assert state.(%{}) == [{:gemini, :unset, nil}]
    assert state.(~s({"key": "#{@secret})) == [{:gemini, :unreadable, nil}]

    # Comments are fine, and what looks like one in a string is none.
    kept = ~s("sessionRetention": {"enabled": false})
    assert state.(~s({// one\n"a": "http://x \\"/*", /* two\n */ "general": {#{kept}}})) == []
  end

  @tag spec: "ontic.platform.transcripts_kept"
  test "without a settings file Gemini is found once it has chats", %{home: home} do
    assert scan() == []
    # Antigravity's data in the same folder is no sign of Gemini CLI.
    File.mkdir_p!(Path.join(home, ".gemini/antigravity-cli"))
    File.mkdir_p!(Path.join(home, ".gemini/tmp/one"))
    assert scan() == []
    File.mkdir_p!(Path.join(home, ".gemini/tmp/two/chats"))
    assert [%{program: :gemini, state: :missing}] = scan()
  end

  @tag spec: "ontic.platform.transcripts_kept"
  test "a check that fails finds nothing and says so once, without the text" do
    log =
      capture_log(fn ->
        assert Transcripts.scan([], fn _path, _read -> raise @secret end) == []
      end)

    assert log =~ "the check failed: RuntimeError"
    refute log =~ @secret
  end

  @tag spec: "ontic.platform.transcripts_kept"
  test "a scan keeps what it found with its snapshot", %{home: home} do
    settings!(home, ".claude", %{"cleanupPeriodDays" => 7})
    found = HostCatalog.discover(skills_root: home, mounts_path: home, mcpd_dir: home)
    assert [%{program: :claude, state: :days, days: 7}] = found.transcripts
  end

  @tag spec: "ontic.platform.transcripts_kept"
  test "a link for one domain gets no profile of the other and no name nobody marked" do
    row = &%{program: :claude, place: &1, profile: &2, state: :unset, days: nil}
    findings = [row.("the-client", "client"), row.("the-hobby", "hobby"), row.("the-new", nil)]

    domains = %{profiles: %{{:claude, "hobby"} => :personal}}

    places = fn focus ->
      for r <- Transcripts.to_json(findings, focus, domains), do: r["place"]
    end

    assert places.(:all) == ["the-client", "the-hobby", "the-new"]
    # A profile with no domain counts as work.
    assert places.(:work) == ["the-client", nil]
    assert places.(:personal) == ["the-hobby", nil]
    assert places.(:none) == []
  end

  @tag spec: "ontic.platform.transcripts_kept"
  test "a linked machine's rows read back, and an older or odd snapshot has none" do
    finding = %{program: :gemini, place: "g", profile: nil, state: :on, days: 120}
    json = [finding] |> Transcripts.to_json(:all, %{}) |> Jason.encode!() |> Jason.decode!()
    assert Transcripts.from_snapshot(%{"transcripts" => json}) == [finding]

    odd = [%{"program" => "other", "state" => "on"}, %{"program" => "claude", "state" => "x"}, 1]

    for old <- [nil, %{}, %{"transcripts" => nil}, %{"transcripts" => odd}],
        do: assert(Transcripts.from_snapshot(old) == [])
  end
end
