defmodule Ontic.UsageWindowsTest do
  # async: false -- restarts the Ontic.Usage singleton and its ETS cache, and puts a fake on the OS PATH
  use Ontic.DataCase, async: false

  @moduletag :ops

  alias Ontic.{Domains, Usage}

  @fixture Path.expand("../fixtures/claude/agent_usage.json", __DIR__)

  setup do
    path = System.get_env("PATH")
    dir = Ontic.TestTmp.dir!("usage-windows")
    System.put_env("PATH", dir)
    on_exit(fn -> System.put_env("PATH", path) end)
    # config/test.exs hides agent-usage; these read the fake on the OS PATH.
    Ontic.TestEnv.put(Ontic.Usage, [])

    restart = fn ->
      :ok = Supervisor.terminate_child(Ontic.Supervisor, Usage)
      {:ok, _pid} = Supervisor.restart_child(Ontic.Supervisor, Usage)
    end

    restart.()
    on_exit(restart)

    {:ok, dir: dir}
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  test "a fresh secondary reading cannot date an older default or turn credits into limits", %{
    dir: dir
  } do
    [default, _, credit | _] = @fixture |> File.read!() |> Jason.decode!()
    fresh = %{default | "limit" => "3p", "cache_fetched_at" => "2026-12-04T22:15:11Z"}
    rows = [credit, fresh, default, %{fresh | "limit" => "Model"}]
    fake!(dir, "agent-usage", "echo '#{Jason.encode!(rows)}'")

    domains = Domains.snapshot(nil)
    assert Usage.known(domains) == []
    assert [%{profiles: [profile]}] = Usage.windows(only: [:claude])
    assert [%{harness: :claude, profiles: [^profile]}] = Usage.known(domains)
    assert profile.fetched_at == ~U[2026-12-04 22:10:11Z]
    assert [a, b, c] = Usage.limits(profile)
    assert a.fetched_at == profile.fetched_at
    assert b.fetched_at == ~U[2026-12-04 22:15:11Z]
    assert [a.limit, b.limit, c.limit] == ["default", "Third-party", "Model"]
    assert [%{detail: "$79.85/$2,000.00"}] = Usage.credits(profile)
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  test "extra usage reads as what was used of the monthly limit, and says when it cannot be used" do
    for {state, detail, words} <- [
          {:ok, "$79.85/$2,000.00", "Extra usage: $79.85 of $2,000.00 used"},
          {:blocked, "credit balance empty; $79.85/$2,000.00 of cap used",
           "Extra usage: $79.85 of $2,000.00 used · credit balance empty"},
          {:blocked, "$5.00/$50.00; org_level_disabled",
           "Extra usage: $5.00 of $50.00 used · org level disabled"},
          {:blocked, "1,200/1,200 credits", "Extra usage: 1,200 of 1,200 credits used · blocked"},
          {:inactive, "$0.00/$50.00", "Extra usage: $0.00 of $50.00 used · off"},
          {:ok, "$79.85/-", "Extra usage: $79.85 used"},
          {:blocked, "credit balance empty; -/- of cap used", "No extra credits"},
          {:blocked, "credit balance empty", "No extra credits"},
          {:inactive, "$12 left", "Extra credits: $12 left"},
          {:ok, "", "Extra credits: not reported"}
        ] do
      assert Usage.credit_words(%{state: state, detail: detail}) == words
    end
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  @tag spec: "ontic.harness.acp.req.failures_and_usage"
  test "live Gemini windows share a reading and the raw profile supplies the reset", %{dir: dir} do
    now = DateTime.utc_now()
    short = DateTime.add(now, 9_000)
    weekly = DateTime.add(now, 151_200)

    calls =
      fake!(
        dir,
        "agy",
        live(
          [
            %{id: "gemini-5h", remaining_fraction: 0.75, reset_time: short},
            %{id: "3p-weekly", remaining_fraction: 0, reset_time: weekly},
            %{id: "3p-5h", disabled: true}
          ],
          [%{id: "gemini-weekly", remaining_fraction: 0.5, reset_time: weekly}]
        )
      )

    assert [
             %{
               profiles: [
                 %{
                   profile: "default",
                   windows: [a, b],
                   extra: [idle, blocked],
                   fetched_at: fetched
                 }
               ]
             }
           ] =
             Usage.windows(only: [:antigravity])

    assert %{limit: "Third-party", window: "5h", state: :inactive} = idle
    assert %{limit: "Third-party", window: "7d", state: :blocked, used: 100.0} = blocked
    assert DateTime.compare(fetched, now) != :lt
    assert %{window: "5h", state: :ok, used: 25.0, ends_at: ^short} = a
    assert %{window: "7d", state: :ok, used: 50.0, ends_at: ^weekly} = b
    assert_in_delta a.elapsed, 50, 0.1
    assert_in_delta b.elapsed, 75, 0.1
    assert {:ok, %{"default" => 50.0}} = Usage.headroom(:antigravity)
    assert calls(calls <> ".args") == ["usage --json"]
    assert {:ok, ^weekly} = Usage.reset_at(:antigravity, "")
    Usage.windows(only: [:antigravity], force: true)
    assert calls(calls <> ".args") == List.duplicate("usage --json", 3)
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  test "the login of a CLI's own home reads as default", %{dir: dir} do
    ends_at = DateTime.utc_now() |> DateTime.add(9_000) |> DateTime.truncate(:second)

    row = %{
      "tool" => "claude",
      "profile" => "",
      "window" => "5h",
      "used_percent" => 90,
      "ends_at" => ends_at
    }

    fake!(dir, "agent-usage", "echo '#{Jason.encode!([row])}'")

    assert [%{profiles: [%{profile: "default", domain: nil}]}] = Usage.windows(only: [:claude])
    assert [%{profiles: [%{profile: "default"}]}] = Usage.known(Domains.snapshot(nil))
    assert Usage.headroom(:claude) == {:ok, %{"default" => 10}}
    assert Usage.reset_at(:claude, "default") == {:ok, ends_at}
    assert {:error, _} = Usage.reset_at(:claude, "personal")
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  test "a CLI's own home never merges with a registry profile named default", %{dir: dir} do
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "default"}, :personal)
    ends_at = DateTime.utc_now() |> DateTime.add(9_000) |> DateTime.truncate(:second)
    failed = %{"tool" => "claude", "profile" => "default", "window" => "-", "state" => "error"}

    home = %{
      "tool" => "claude",
      "profile" => "",
      "window" => "5h",
      "used_percent" => 90,
      "ends_at" => ends_at
    }

    rows = [Map.put(failed, "detail", "Not signed in"), home]
    fake!(dir, "agent-usage", "echo '#{Jason.encode!(rows)}'")
    domains = Domains.snapshot(nil)

    for [%{profiles: profiles}] <- [Usage.windows(only: [:claude]), Usage.known(domains)] do
      assert [
               %{profile: "default", domain: :personal, error: "Not signed in", windows: []},
               %{profile: "", domain: nil, error: nil, windows: [%{used: 90}]}
             ] = profiles
    end

    assert Usage.headroom(:claude) == {:ok, %{"" => 10}}
    assert Usage.reset_at(:claude, "") == {:ok, ends_at}
    assert {:error, _} = Usage.reset_at(:claude, "default")
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  test "a blocked week says how much of it has gone", %{dir: dir} do
    reset = DateTime.add(DateTime.utc_now(), 84 * 3600)
    fake!(dir, "agy", live([%{id: "gemini-weekly", remaining_fraction: 0, reset_time: reset}]))

    assert [%{profiles: [%{windows: [week]}]}] = Usage.windows(only: [:antigravity])
    assert %{window: "7d", state: :blocked} = week
    assert_in_delta week.elapsed, 50, 0.1
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  test "expired and disabled buckets cannot mask a blocked window", %{dir: dir} do
    now = DateTime.utc_now()
    later = DateTime.add(now, 20_000)

    fake!(
      dir,
      "agy",
      live([
        %{id: "gemini-5h", remaining_fraction: 0, reset_time: later},
        %{id: "gemini-weekly", remaining_fraction: 0, reset_time: DateTime.add(now, -1)}
      ])
    )

    assert [%{profiles: [%{windows: [blocked, expired]}]}] = Usage.windows(only: [:antigravity])
    assert %{state: :blocked, used: 100.0, elapsed: nil} = blocked
    assert %{state: :inactive, used: +0.0, ends_at: nil, elapsed: nil} = expired
    assert {:ok, ^later} = Usage.reset_at(:antigravity, "")

    fake!(
      dir,
      "alternate",
      live([
        %{id: "gemini-5h", remaining_fraction: 1},
        %{id: "gemini-weekly", disabled: true, reset_time: later}
      ])
    )

    assert [%{profiles: [%{windows: [full, disabled]}]}] =
             Usage.windows(only: [:antigravity], agy_bin: "alternate")

    assert %{state: :inactive, ends_at: nil} = full
    assert %{state: :inactive, ends_at: nil} = disabled
  end

  defp live(buckets, other \\ []) do
    groups = [%{buckets: buckets}, %{buckets: other}]
    json = Jason.encode!(%{command: %{data: %{groups: groups}}})
    "echo '#{json}'\nexit 0"
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  test "headroom and windows share one measurement per harness, and force measures again", %{
    dir: dir
  } do
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    calls = fake!(dir, "agent-usage", "/bin/cat '#{@fixture}'")

    assert {:ok, %{"work" => 54.0, "personal" => 61.0}} = Usage.headroom(:claude)
    assert calls(calls) == ["claude"]

    windows = Usage.windows()
    assert Enum.map(windows, & &1.harness) == [:claude, :codex, :antigravity, :grok]
    # Claude came from the cache headroom filled; the others ran once each.
    assert Enum.sort(calls(calls)) == ~w(antigravity claude codex grok)

    [claude | others] = windows
    # The fixture's rows are all Claude's, so the other tools read none.
    assert Enum.all?(others, &(&1.profiles == [] and &1.error == nil))

    assert [work, personal, k3] = claude.profiles
    assert work.profile == "work"
    assert work.domain == :work
    assert work.fetched_at == ~U[2026-12-04 22:10:11Z]

    assert [
             %{window: "5h", state: :inactive, ends_at: nil, used: +0.0},
             %{window: "7d", state: :ok, used: 46.0, ends_at: ~U[2026-12-09 12:59:59Z]}
           ] = work.windows

    assert [%{limit: "extra credits", detail: "$79.85/$2,000.00"}] = work.extra
    assert [%{state: :blocked}] = personal.extra
    assert personal.domain == :personal

    assert %{windows: [], extra: [], fetched_at: nil, error: "not authenticated" <> _} = k3

    Usage.windows()
    assert length(calls(calls)) == 4
    refute Enum.any?(calls(calls <> ".args"), &(&1 =~ "--cache-ttl"))

    # Refresh limits also asks agent-usage past its own 15 minute cache.
    Usage.windows(force: true)
    assert length(calls(calls)) == 8

    assert calls(calls <> ".args") |> Enum.drop(4) |> Enum.sort() ==
             Enum.map(
               ~w(antigravity claude codex grok),
               &"--tool #{&1} --json --all --cache-ttl 60"
             )

    assert {:ok, _} = Usage.headroom(:claude)
    assert length(calls(calls)) == 8
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  test "a missing executable and a timeout read as errors that say so", %{dir: dir} do
    assert Enum.all?(
             Usage.windows(bin: Path.join(dir, "nowhere")),
             &(&1.error == "agent-usage is not on PATH" and &1.profiles == [])
           )

    _calls = fake!(dir, "slow-usage", "/bin/sleep 5")

    assert Usage.headroom(:claude, bin: Path.join(dir, "slow-usage"), timeout: 100) ==
             {:error, "agent-usage timed out"}
  end

  @tag spec: "ontic.harness.claude.req.usage_windows"
  test "expired reset_at and elapsed cache_expires_at invalidate the cache and refresh past agent-usage cache",
       %{dir: dir} do
    t0 = DateTime.utc_now() |> DateTime.truncate(:second)
    reset_at = DateTime.add(t0, 10)
    cache_expires_at = DateTime.add(t0, 30)
    later = DateTime.add(t0, 3_600)

    before_reset = [
      %{
        "tool" => "antigravity",
        "profile" => "",
        "limit" => "default",
        "window" => "7d",
        "state" => "ok",
        "used_percent" => 26.0,
        "elapsed_percent" => 44.0,
        "ends_at" => DateTime.to_iso8601(later),
        "cache_expires_at" => DateTime.to_iso8601(cache_expires_at)
      },
      %{
        "tool" => "antigravity",
        "profile" => "",
        "limit" => "3p",
        "window" => "7d",
        "state" => "blocked",
        "used_percent" => 100.0,
        "elapsed_percent" => 99.0,
        "ends_at" => DateTime.to_iso8601(reset_at),
        "cache_expires_at" => DateTime.to_iso8601(cache_expires_at)
      }
    ]

    after_reset = [
      %{
        "tool" => "antigravity",
        "profile" => "",
        "limit" => "default",
        "window" => "7d",
        "state" => "ok",
        "used_percent" => 26.0,
        "elapsed_percent" => 44.0,
        "ends_at" => DateTime.to_iso8601(later),
        "cache_expires_at" => DateTime.to_iso8601(cache_expires_at)
      },
      %{
        "tool" => "antigravity",
        "profile" => "",
        "limit" => "3p",
        "window" => "7d",
        "state" => "inactive",
        "used_percent" => 0.0,
        "elapsed_percent" => nil,
        "ends_at" => nil,
        "cache_expires_at" => DateTime.to_iso8601(cache_expires_at)
      }
    ]

    out = Path.join(dir, "usage.json")
    File.write!(out, Jason.encode!(before_reset))
    calls = fake!(dir, "agent-usage", "/bin/cat '#{out}'; exit 0")

    assert [%{profiles: [%{extra: [%{state: :blocked, used: 100.0}]}]}] =
             Usage.windows(only: [:antigravity], now: t0)

    assert length(calls(calls)) == 1

    # Before reset_at, the cached snapshot is reused.
    File.write!(out, Jason.encode!(after_reset))

    assert [%{profiles: [%{extra: [%{state: :blocked, used: 100.0}]}]}] =
             Usage.windows(only: [:antigravity], now: DateTime.add(t0, 5))

    assert length(calls(calls)) == 1

    # Once reset_at passes, ETS invalidates and refreshes with --no-cache.
    assert [%{profiles: [%{extra: [%{state: :inactive, used: +0.0, ends_at: nil}]}]}] =
             Usage.windows(only: [:antigravity], now: DateTime.add(t0, 11))

    assert length(calls(calls)) == 2
    assert List.last(calls(calls <> ".args")) =~ "--no-cache"

    # Once cache_expires_at elapses (even when ends_at is still in the future), ETS refreshes.
    updated =
      List.update_at(after_reset, 0, &Map.put(&1, "used_percent", 30.0))

    File.write!(out, Jason.encode!(updated))

    assert [%{profiles: [%{windows: [%{used: 30.0}]}]}] =
             Usage.windows(only: [:antigravity], now: DateTime.add(t0, 31))

    assert length(calls(calls)) == 3
    assert List.last(calls(calls <> ".args")) =~ "--no-cache"
  end

  defp fake!(dir, name, body) do
    bin = Path.join(dir, name)
    calls = bin <> ".calls"
    File.write!(calls, "")
    File.write!(calls <> ".args", "")

    File.write!(bin, """
    #!/bin/sh
    printf '%s\\n' "$2" >> "#{calls}"
    printf '%s\\n' "$*" >> "#{calls}.args"
    #{body}
    exit 1
    """)

    File.chmod!(bin, 0o755)
    calls
  end

  defp calls(file), do: file |> File.read!() |> String.split("\n", trim: true)
end
