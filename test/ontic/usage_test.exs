defmodule Ontic.UsageTest do
  # async: false -- truncates pre-committed seeds and mutates OS env vars
  use Ontic.DataCase, async: false

  @moduletag :ops

  alias Ontic.{Domains, ToolsHelpers, Usage}
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Session
  alias OnticWeb.ThreadLive.Thread

  setup do
    # Both the executable search and the child process see this fake via PATH.
    # Passing PATH as an option would test the bypass instead of the cache.
    path = System.get_env("PATH")
    dir = Ontic.TestTmp.dir!("usage-cache")
    # It is all of PATH, or the machine's own agy answers for its signed-in owner.
    System.put_env("PATH", dir)
    on_exit(fn -> System.put_env("PATH", path) end)
    # config/test.exs hides agent-usage; these read the fake on the OS PATH.
    Ontic.TestEnv.put(Ontic.Usage, [])

    :ok = Supervisor.terminate_child(Ontic.Supervisor, Usage)
    {:ok, _pid} = Supervisor.restart_child(Ontic.Supervisor, Usage)

    on_exit(fn ->
      :ok = Supervisor.terminate_child(Ontic.Supervisor, Usage)
      {:ok, _pid} = Supervisor.restart_child(Ontic.Supervisor, Usage)
    end)

    {:ok, dir: dir}
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  @tag spec: "ontic.billing.readings"
  test "extra use is dollars only where the program says dollars or none" do
    extra = fn harness, rows ->
      extra =
        for {limit, state, detail} <- rows, do: %{limit: limit, state: state, detail: detail}

      Usage.extra_usd(%{harness: harness, error: nil, windows: [], extra: extra})
    end

    for {harness, state, detail, usd} <- [
          {:claude, :ok, "$1,079.85/$2,000.00", 1079.85},
          {:claude, :blocked, "credit balance empty; $79.85/$2,000.00 of cap used", 79.85},
          {:claude, :blocked, "$5.00/$50.00; org_level_disabled", 5.0},
          {:claude, :inactive, "$0.00/$50.00", 0.0},
          {:claude, :inactive, "-/-", 0.0},
          {:claude, :blocked, "credit balance empty; -/- of cap used", 0.0},
          {:claude, :ok, "-/$50.00", nil},
          {:claude, :ok, "€5.00/€50.00", nil},
          {:codex, :ok, "0/1,200 credits", 0.0},
          {:codex, :ok, "300/1,200 credits", nil}
        ] do
      assert {detail, extra.(harness, [{"extra credits", state, detail}])} == {detail, usd}
    end

    assert extra.(:claude, []) == nil
    assert extra.(:codex, []) == 0.0
    assert extra.(:codex, [{"credits", :ok, "balance 0"}]) == 0.0
    assert extra.(:codex, [{"credits", :ok, "balance 12.5"}]) == nil
    assert extra.(:antigravity, []) == nil
    assert extra.(:grok, []) == nil
  end

  test "visible limits hide idle extras without discarding readings or credits" do
    bin = Path.expand("../support/bin/agent-usage", __DIR__)
    file = Path.expand("../fixtures/claude/usage_secondary.json", __DIR__)
    env = [{"FAKE_AGENT_USAGE_OUT", file}]
    assert [%{profiles: [profile]}] = Usage.windows(only: [:claude], bin: bin, env: env)

    assert length(Usage.limits(profile)) == 10

    assert [
             %{limit: "default", window: "5h", state: :inactive, used: nil},
             %{limit: "default", window: "7d", used: 0},
             %{limit: "Third-party", window: "7d", used: 31}
           ] = Usage.visible_limits(profile)

    assert [%{detail: "$12 left"}] = Usage.credits(profile)
  end

  @tag spec: "ontic.harness.claude.req.usage_failure"
  @tag spec: "ontic.attention.quota_retry"
  test "five retries share one measurement and caller-supplied executables bypass it", %{dir: dir} do
    truncate_seeds!()
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    {_bin, calls} = fake!(dir, "agent-usage", 10)
    {other, other_calls} = fake!(dir, "other-usage", 70)

    ended = %Session{harness: :claude, profile: "work", end_reason: :quota}

    results =
      Task.async_stream(1..5, fn _ -> Thread.retry(%Thread{}, ended) end, max_concurrency: 5)
      |> Enum.to_list()

    assert Enum.all?(results, fn
             {:ok, %{allowed: allowed}} ->
               %{headroom: 90} = Enum.find(allowed, &(&1.profile == "personal"))

             _ ->
               false
           end)

    # One measurement for each harness, however many retries ask.
    asked = length(Ontic.Instances.enabled_harnesses())
    assert File.read!(calls) == String.duplicate("run\n", asked)

    assert Usage.headroom(:claude, bin: other) == {:ok, %{"personal" => 30}}
    assert Usage.headroom(:claude, env: [{"PATH", dir}]) == {:ok, %{"personal" => 90}}
    assert Usage.headroom(:claude) == {:ok, %{"personal" => 90}}
    assert File.read!(calls) == String.duplicate("run\n", asked + 1)
    assert File.read!(other_calls) == "run\n"
  end

  @tag spec: "ontic.harness.claude.req.limit_ends_turn"
  test "recording a quota end invalidates only that harness", %{dir: dir} do
    %{pm: pm} = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(pm, turn: 0, harness: :claude)
    {_bin, calls} = fake!(dir, "agent-usage", 10)

    assert {:ok, _} = Usage.headroom(:claude)
    assert {:ok, _} = Usage.headroom(:codex)
    assert File.read!(calls) == "run\nrun\n"

    at = DateTime.utc_now()
    :ok = Records.apply!(session, {:status, :ended, %{end_reason: :quota, ended_at: at}})
    assert {:ok, _} = Usage.headroom(:codex)
    assert File.read!(calls) == "run\nrun\n"

    assert {:ok, _} = Usage.headroom(:claude)
    assert {:ok, _} = Usage.headroom(:claude)
    assert File.read!(calls) == "run\nrun\nrun\n"
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a repeating watch wakes a profile that has used up its quota", %{dir: dir} do
    alias Ontic.Jobs.WatchTick
    alias Ontic.Repo
    %{pm: pm} = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(pm, harness: :claude, profile: "personal", domain: :personal)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    {:ok, watch} = Ontic.Watches.create(session, %{"label" => "Repeat", "interval_seconds" => 60})
    fake!(dir, "agent-usage", 100)
    assert {:ok, _} = Usage.headroom(:claude)

    assert :delivered = WatchTick.run(watch.id, watch.next_run_at)
    assert %{held: nil, runs_count: 1} = Repo.reload!(watch)
  end

  defp fake!(dir, name, used, fetched_at \\ nil) do
    bin = Path.join(dir, name)
    calls = bin <> ".calls"

    row = %{profile: "personal", used_percent: used}
    row = if fetched_at, do: Map.put(row, :cache_fetched_at, fetched_at), else: row

    File.write!(bin, """
    #!/bin/sh
    printf 'run\\n' >> "#{calls}"
    printf '%s\\n' '#{Jason.encode!([row])}'
    exit 1
    """)

    File.chmod!(bin, 0o755)
    {bin, calls}
  end
end
