Code.require_file("../backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.Tools.ThreadGroupToolTest do
  # thread.group (ontic.tools.thread_group): an agent groups related threads
  # by key, with no hold, and a work session never lists or adds a personal
  # thread.
  use Ontic.DataCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, BackfillHelper, FleetStub, Projects, Repo, ThreadGroups, Threads, Tools}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Normalize

  setup do
    s = BackfillHelper.fresh_project!()
    u = System.unique_integer([:positive])
    {:ok, thread} = Threads.create(s.triage, %{title: "Retry review"}, by: :owner)

    {:ok, home} =
      Projects.create(:owner, %{name: "Home #{u}", slug: "home-#{u}", domain: :personal})

    pm_v = Agents.current_version(s.pm)

    {:ok, %{agent: personal}} =
      Agents.create(:owner, %{
        slug: "home-pm-#{u}",
        name: "Home PM",
        kind: :chat,
        project_id: home.id,
        harness: :claude,
        model: pm_v.model,
        profile: "personal",
        permission: pm_v.permission,
        tools: pm_v.tools
      })

    work = Tools.Context.for_session(session!(s.pm, %{profile: "work"}))
    mine = Tools.Context.for_session(session!(s.pm, %{profile: "personal"}))
    {:ok, s: s, thread: thread, personal: personal, work: work, mine: mine}
  end

  defp group(ctx, args), do: Tools.call(ctx, "thread.group", args)

  @tag spec: "ontic.tools.thread_group"
  test "thread.group supports CRUD with no hold and hides personal threads from work sessions", %{
    s: s,
    thread: thread,
    personal: personal,
    work: work,
    mine: mine
  } do
    holds = Repo.aggregate(Hold, :count)

    assert {:ok, %{group: %{id: id, name: "Retry work", threads: threads}}} =
             group(mine, %{
               "action" => "create",
               "name" => "Retry work",
               "threads" => ["me", thread.id, "chief-of-staff"]
             })

    assert Enum.map(threads, & &1.key) == [s.pm.slug, thread.id, "chief-of-staff"]
    assert {:ok, _} = group(mine, %{"action" => "remove", "threads" => ["chief-of-staff"]})

    assert {:ok, %{group: %{name: "Retries"}}} =
             group(mine, %{"action" => "rename", "group" => "retry work", "name" => "Retries"})

    assert {:ok, %{message: message}} =
             group(mine, %{"action" => "remove", "threads" => [thread.id]})

    assert message =~ "1 thread"
    assert ThreadGroups.group_of({:thread, thread.id}) == nil

    assert {:ok, %{group: %{threads: [_, %{key: key}]}}} =
             group(mine, %{"action" => "add", "group" => id, "threads" => [thread.id]})

    assert key == thread.id
    assert {:ok, %{groups: groups}} = group(mine, %{"action" => "list"})
    assert Enum.any?(groups, &(&1.id == id))

    assert {:ok, _} = group(mine, %{"action" => "ungroup", "group" => "Retries"})
    assert ThreadGroups.get(id) == nil
    assert {:error, not_found} = group(mine, %{"action" => "ungroup", "group" => "Retries"})
    assert not_found =~ "No group"
    assert Repo.aggregate(Hold, :count) == holds

    context = Gate.context(cwd: "/tmp", workdir: "/tmp", tmpdir: "/tmp", home: "/Users/example")
    call = Normalize.call(%{tool: "mcp__ontic__thread_group", input: %{}, cwd: "/tmp"}, context)
    assert Gate.classify(call, context) == :allow

    # Work sessions never list or add personal threads, nor see personal-only groups.
    assert {:ok, %{group: %{id: mixed_id}}} =
             group(mine, %{
               "action" => "create",
               "name" => "Mixed",
               "threads" => [s.pm.slug, personal.slug]
             })

    {:ok, %{groups: work_groups}} = group(work, %{"action" => "list"})
    assert [%{threads: [%{key: only_key}]}] = Enum.filter(work_groups, &(&1.id == mixed_id))
    assert only_key == s.pm.slug

    {:ok, %{group: updated, errors: [add_err]}} =
      group(work, %{"action" => "add", "group" => mixed_id, "threads" => [personal.slug]})

    assert add_err =~ "no thread has that key"
    assert Enum.map(updated.threads, & &1.key) == [s.pm.slug]

    {:ok, %{group: %{id: home_id}}} =
      group(mine, %{"action" => "create", "name" => "Home stuff", "threads" => [personal.slug]})

    {:ok, %{groups: after_groups}} = group(work, %{"action" => "list"})
    refute Enum.any?(after_groups, &(&1.id == home_id))
  end

  @tag spec: "ontic.tools.thread_group"
  test "a thread on a linked machine joins as one here does, and one it does not list is not confirmed",
       %{thread: thread, work: work, mine: mine} do
    FleetStub.use_stub!()

    rows = [
      %{"key" => "thread:t-1", "slug" => "t-1", "domain" => "work"},
      %{"key" => "thread:t-2", "slug" => "t-2", "domain" => "personal"},
      %{"key" => "thread:t-3", "slug" => "t-3", "domain" => "personal", "shared" => true}
    ]

    snapshot = Map.put(FleetStub.snapshot(), "agents", rows)

    FleetStub.peer!("annex", %{
      status: :online,
      snapshot: snapshot,
      allowed_domains: [:work, :personal]
    })

    FleetStub.peer!("attic", %{status: :online, snapshot: snapshot, allowed_domains: [:personal]})

    keys = [thread.id, "annex:thread:t-1", "annex:thread:t-3"]
    args = %{"action" => "create", "name" => "Both", "threads" => keys}
    assert {:ok, %{group: %{id: id, threads: known}} = made} = group(work, args)
    assert Enum.map(known, & &1.key) == keys
    refute Enum.any?(known, &Map.has_key?(&1, :confirmed))
    refute Map.has_key?(made, :note) or Map.has_key?(made, :errors)

    # A thread that is not there, here and there.
    add = &group(&1, %{"action" => "add", "group" => id, "threads" => [&2]})
    gone = Ecto.UUID.generate()
    assert {:ok, %{message: "Added 0 threads.", errors: [error]}} = add.(work, gone)
    assert error =~ "no thread has that key"

    assert {:ok, %{note: note, group: %{threads: threads}}} = add.(work, "annex:thread:#{gone}")
    assert note =~ "Not confirmed: annex:thread:#{gone}."
    assert %{confirmed: false} = List.last(threads)

    # A personal thread reads to a work session as one that is not there.
    assert {:ok, %{note: hidden}} = add.(work, "annex:thread:t-2")
    assert hidden == String.replace(note, gone, "t-2")
    assert {:ok, answer} = add.(mine, "annex:thread:t-2")
    refute Map.has_key?(answer, :note)

    # So does a machine that is linked for personal work only.
    assert {:ok, %{message: "Added 0 threads.", errors: [none]}} = add.(work, "shed:thread:t-1")
    assert {:ok, %{errors: [attic]}} = add.(work, "attic:thread:t-1")
    assert attic == String.replace(none, "shed", "attic")

    # Once the machine lists it, it is confirmed.
    late = %{"key" => "thread:#{gone}", "slug" => gone, "domain" => "work"}

    FleetStub.peer!("annex", %{status: :online, snapshot: %{snapshot | "agents" => [late | rows]}})

    assert {:ok, %{groups: groups}} = group(work, %{"action" => "list"})
    member = groups |> Enum.flat_map(& &1.threads) |> Enum.find(&(&1.key =~ gone))
    refute Map.has_key?(member, :confirmed)
  end
end
