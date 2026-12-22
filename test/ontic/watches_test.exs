defmodule Ontic.WatchesTest do
  # The watches tools (ontic.tools.watches): a session sets, lists and
  # cancels watches on its own chat, thread or worker, inside the caps the
  # table also enforces, with its text screened before anything is written.
  use Ontic.DataCase, async: true

  @moduletag :tools

  import Ecto.Query
  import Ontic.ToolsHelpers

  alias Ontic.{Repo, Tools, Watches}
  alias Ontic.Watches.Watch

  setup :clean_secrets

  setup do
    seeded = seed!()
    pm = session!(seeded.pm)
    {:ok, seeded: seeded, pm: pm}
  end

  defp create(session, args), do: Tools.call(ctx(session), "watches.create", args)

  defp jobs do
    Repo.all(from j in Oban.Job, where: j.worker == "Ontic.Jobs.WatchTick", order_by: j.id)
  end

  defp watch_row(attrs) do
    now = DateTime.utc_now()

    struct!(
      Watch,
      Map.merge(
        %{
          domain: :work,
          kind: :interval,
          target_type: :agent,
          target_id: Ecto.UUID.generate(),
          max_runs: 10,
          interval_seconds: 60,
          expires_at: DateTime.add(now, 3600),
          next_run_at: DateTime.add(now, 60),
          label: "Check"
        },
        attrs
      )
    )
  end

  @tag spec: "ontic.tools.watches"
  @tag spec: "ontic.platform.watches_queue"
  test "an interval watch targets the session's own chat, and run 1 waits exactly its interval",
       %{seeded: s, pm: pm} do
    now = DateTime.utc_now()

    assert {:ok, %{watch: watch}} =
             Tools.call(ctx(pm, now), "watches_create", %{
               "label" => "PR 2141 checks",
               "interval_seconds" => 300,
               "max_runs" => 6,
               "backoff" => "2x",
               "stop_condition" => "the PR merged"
             })

    row = Repo.get!(Watch, watch.id)
    assert {row.target_type, row.target_id} == {:agent, s.pm.id}
    assert row.created_by_session_id == pm.id
    assert row.next_run_at == DateTime.add(now, 300, :second)
    assert is_nil(row.expires_at)
    assert [%{args: %{"watch_id" => id}, scheduled_at: at, queue: "watches"}] = jobs()
    assert id == row.id and at == row.next_run_at

    # The wait before run k is the interval times 2^(k - 1), up to max_interval_seconds.
    assert Enum.map(1..6, &Watches.wait(row, &1)) == [300, 600, 1200, 2400, 3600, 3600]
  end

  @tag spec: "ontic.tools.watches"
  test "watch soft limit is advisory only and dedupe_key replacement cancels the original", %{
    pm: pm
  } do
    assert {:ok, _} = Ontic.Settings.put(:owner, :workspace, "watch_per_target_cap", 1, 0)
    args = %{"label" => "Timer", "delay_seconds" => 600}
    keyed = Map.put(args, "dedupe_key", "keep")
    assert {:ok, %{watch: first}} = create(pm, keyed)
    assert {:ok, %{watch: _}} = create(pm, args)
    assert Repo.get!(Watch, first.id).status == :active
    assert {:ok, %{watch: replacement}} = create(pm, keyed)
    refute replacement.id == first.id
    assert Repo.get!(Watch, first.id).status == :cancelled
    assert {:ok, %{watch: _}} = create(pm, args)
    assert Watches.caps().per_target == 1
  end

  @tag spec: "ontic.tools.watches"
  @tag spec: "ontic.platform.watches_queue"
  test "the bounds hold in the tool and in the table", %{pm: pm} do
    for {args, words} <- [
          {%{"interval_seconds" => 14}, "15 or more"},
          {%{"interval_seconds" => 15, "max_runs" => 0}, "positive"},
          {%{"interval_seconds" => 15, "expires_in_seconds" => 0}, "seconds"},
          {%{"kind" => "timer", "delay_seconds" => 0}, "seconds"}
        ] do
      assert {:error, message} = create(pm, Map.put(args, "label", "Bounds"))
      assert message =~ words
    end

    assert Repo.aggregate(Watch, :count) == 0

    for attrs <- [
          %{max_runs: 0},
          %{interval_seconds: 14},
          %{interval_seconds: nil},
          %{max_runs: 2, runs_count: 3},
          %{consecutive_errors: 4},
          %{max_interval_seconds: 14}
        ] do
      assert_raise Ecto.ConstraintError, fn -> Repo.insert!(watch_row(attrs)) end
    end

    # Minimum interval (15s), lifted max_interval_seconds (>3600s), and opt-in backoff: true are accepted.
    create_tool = Enum.find(Ontic.Tools.Watches.tools(), &(&1.name == "watches.create"))
    assert create_tool.description =~ "15 or more"
    refute Map.has_key?(create_tool.input_schema["properties"], "approval")

    assert create_tool.input_schema["properties"]["max_interval_seconds"]["description"] =~
             "15 or more"

    assert {:ok, %{watch: fast}} =
             create(pm, %{"label" => "Fast check", "interval_seconds" => 15})

    assert Repo.get!(Watch, fast.id).interval_seconds == 15

    assert {:ok, %{watch: slow_backoff}} =
             create(pm, %{
               "label" => "Opt-in backoff",
               "interval_seconds" => 60,
               "backoff" => true,
               "max_interval_seconds" => 7_200
             })

    slow_row = Repo.get!(Watch, slow_backoff.id)
    assert slow_row.backoff == :x1_5
    assert slow_row.max_interval_seconds == 7_200

    # Every end reason the schema knows is one the table takes.
    for reason <- Watch.end_reasons() do
      assert %Watch{} = Repo.insert!(watch_row(%{status: :cancelled, end_reason: reason}))
    end
  end

  @tag spec: "ontic.tools.watches"
  test "a label, stop condition or key that holds a secret is refused before anything is written",
       %{pm: pm} do
    use_secrets(impl: Ontic.FoundSecrets)

    for field <- ~w(label stop_condition dedupe_key) do
      args = Map.merge(%{"label" => "Deploy check", "delay_seconds" => 60}, %{field => "ghp_abc"})
      assert {:error, message} = create(pm, args)
      assert message =~ "looks like it holds a secret"
    end

    unfinished_secrets()
    assert {:error, message} = create(pm, %{"label" => "Deploy", "delay_seconds" => 60})
    assert message =~ "could not check the label"
    assert {Repo.aggregate(Watch, :count), jobs()} == {0, []}
  end

  @tag spec: "ontic.tools.watches"
  test "a work session lists no personal watch, and cancels only its own", %{seeded: s, pm: pm} do
    chief = session!(s.chief)
    assert chief.domain == :personal and pm.domain == :work
    {:ok, %{watch: theirs}} = create(chief, %{"label" => "Garden", "delay_seconds" => 600})
    {:ok, %{watch: mine}} = create(pm, %{"label" => "Triage", "delay_seconds" => 600})

    assert {:ok, %{watches: [%{label: "Triage", mine: true}]}} =
             Tools.call(ctx(pm), "watches.list", %{})

    assert {:ok, %{watches: listed}} = Tools.call(ctx(chief), "watches.list", %{})
    assert Enum.map(listed, &{&1.label, &1.mine}) == [{"Garden", true}, {"Triage", false}]

    assert {:error, _} = Tools.call(ctx(pm), "watches.cancel", %{"id" => theirs.id})

    assert {:ok, %{status: "cancelled"}} =
             Tools.call(ctx(pm), "watches.cancel", %{"id" => mine.id})

    assert Repo.get!(Watch, mine.id).end_reason == :cancelled
    assert Repo.get!(Watch, theirs.id).status == :active

    refute Enum.any?(
             jobs(),
             &(&1.args["watch_id"] == mine.id and &1.state in ["available", "scheduled"])
           )
  end

  @tag spec: "ontic.domains.req.grant_parity"
  test "a saved id cannot disclose or cancel a Personal timer after remapping", %{seeded: seeded} do
    profile = {:claude, "timer-profile"}
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :personal)
    session = session!(seeded.pm, harness: :claude, profile: "timer-profile", domain: :personal)
    args = %{"label" => "Private appointment", "delay_seconds" => 600, "dedupe_key" => "saved"}
    {:ok, %{watch: watch}} = create(session, args)
    assert {:ok, %{watches: [%{mine: true}]}} = Tools.call(ctx(session), "watches.list", %{})
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :work)
    assert {:ok, %{watches: []}} = Tools.call(ctx(session), "watches.list", %{})
    assert {:error, message} = Tools.call(ctx(session), "watches.cancel", %{"id" => watch.id})
    assert message == "This session has no active watch #{watch.id}. watches.list shows yours."

    assert {:error, "This profile cannot set a watch in this domain."} =
             create(session, Map.delete(args, "dedupe_key"))

    assert {:error, _} = create(session, Map.put(args, "label", "Replace"))
    assert Repo.get!(Watch, watch.id).status == :active

    work = Repo.insert!(watch_row(%{target_type: :agent, target_id: session.agent_id}))
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :personal)

    assert {:ok, %{status: "cancelled"}} =
             Tools.call(ctx(session), "watches.cancel", %{"id" => work.id})

    assert Repo.reload!(work).status == :cancelled
  end
end
