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
    System.put_env("PATH", dir <> ":" <> path)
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
             {:ok, %{allowed: [%{harness: :claude, profile: "personal", headroom: 90}]}} -> true
             _ -> false
           end)

    assert File.read!(calls) == "run\n"

    assert Usage.headroom(:claude, bin: other) == {:ok, %{"personal" => 30}}
    assert Usage.headroom(:claude, env: [{"PATH", dir}]) == {:ok, %{"personal" => 90}}
    assert Usage.headroom(:claude) == {:ok, %{"personal" => 90}}
    assert File.read!(calls) == "run\nrun\n"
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
  test "a refresh holds only an exhausted profile (never ahead/near pace) and logs a warning", %{
    dir: dir
  } do
    import ExUnit.CaptureLog
    alias Ontic.Jobs.{WatchTick, WatchUsage}
    alias Ontic.Repo
    %{pm: pm} = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(pm, harness: :claude, profile: "personal", domain: :personal)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    {:ok, w} = Ontic.Watches.create(session, %{"label" => "Repeat", "interval_seconds" => 60})
    {:ok, timer} = Ontic.Watches.create(session, %{"label" => "Once", "delay_seconds" => 60})

    # Ahead of pace (20%, 50%) and near limit (85%) must NEVER hold repeating watches.
    for used <- [20, 50, 85] do
      fake!(dir, "agent-usage", used)
      assert :ok = WatchUsage.perform(%Oban.Job{})
      refute Usage.constrained?(:claude, "personal")
    end

    {_, calls} = fake!(dir, "agent-usage", 95)
    File.rm(calls)
    assert :ok = WatchUsage.perform(%Oban.Job{})
    assert Usage.constrained?(:claude, "personal")
    refute Usage.constrained?(:claude, "personal", DateTime.add(DateTime.utc_now(), 5, :minute))
    refute Usage.constrained?(:claude, "other")

    w
    |> Ecto.Changeset.change(
      reserved: true,
      budget_count: 1,
      budget_until: DateTime.add(w.next_run_at, -1, :day)
    )
    |> Repo.update!()

    log =
      capture_log(fn ->
        assert :deferred = WatchTick.run(w.id, w.next_run_at)
      end)

    assert log =~ "held for"
    assert log =~ "profile=personal"
    assert :delivered = WatchTick.run(timer.id, timer.next_run_at)
    assert File.read!(calls) == "run\n"
    assert %{held: :quota, next_run_at: at, reserved: false, budget_count: 0} = Repo.reload!(w)
    fake!(dir, "agent-usage", 5)
    assert :ok = WatchUsage.perform(%Oban.Job{})
    assert :delivered = WatchTick.run(w.id, at)
    assert Enum.any?(Ontic.Runtime.Inbox.waiting(session.id), &(&1.text =~ "short on quota"))
    assert File.read!(calls) == "run\nrun\n"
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
