Code.require_file("backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.ThreadGroupsTest do
  # Thread groups (ontic.thread_groups): stable members, one group per
  # thread, the one-query index the rail reads, the broadcasts and the
  # worker's inheritance from its starter.
  use Ontic.DataCase, async: true

  @moduletag :runtime

  alias Ontic.{BackfillHelper, Ledger, Repo, ThreadGroups, Threads, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.ThreadGroups.Member
  alias Ontic.Workers.Worker

  setup do
    s = BackfillHelper.fresh_project!()
    {:ok, thread} = Threads.create(s.triage, %{title: "Retry review"}, by: :owner)
    {:ok, s: s, thread: thread}
  end

  defp worker!(ref) do
    {:ok, {_change, worker}} =
      Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Fix #{ref}",
           repo: "/tmp/#{ref}",
           status: :started,
           session_ids: []
         })}
      end)

    worker
  end

  defp rename_slug!(agent, slug) do
    {:ok, {_change, agent}} =
      Ledger.transact(:owner, "Rename #{agent.slug}", fn _change ->
        {:ok, agent |> Ecto.Changeset.change(slug: slug) |> Repo.update!()}
      end)

    agent
  end

  describe "members" do
    @tag spec: "ontic.thread_groups.stable_members"
    @tag spec: "ontic.thread_groups.inherit"
    test "members stay stable across slug renames, sit in one group, and workers inherit from their starter",
         %{s: s, thread: thread} do
      ref = "tg-#{System.unique_integer([:positive])}"
      worker!(ref)

      {:ok, first} =
        ThreadGroups.create("Retry work", [{:agent, s.pm.id}, {:thread, thread.id}])

      {:ok, second} = ThreadGroups.create("Release", [{:worker, ref}])

      renamed = rename_slug!(s.pm, s.pm.slug <> "-renamed")
      index = ThreadGroups.index()
      assert index.by_slug[renamed.slug] == first.id
      refute Map.has_key?(index.by_slug, s.pm.slug)
      assert index.by_slug[thread.id] == first.id
      assert index.by_slug[ref] == second.id

      # Adding it to another group moves it, last in its new group.
      {:ok, _member} = ThreadGroups.put_member(second.id, {:agent, s.pm.id})
      assert ThreadGroups.group_of({:agent, s.pm.id}) == second.id
      assert Repo.aggregate(from(m in Member, where: m.agent_id == ^s.pm.id), :count) == 1

      # A worker inherits its starter's group through a helper's parent.
      pm_session = ToolsHelpers.session!(s.pm, %{thread_id: thread.id})
      helper = ToolsHelpers.session!(s.pm, %{kind: :helper, parent_session_id: pm_session.id})
      inherited = "tg-#{System.unique_integer([:positive])}"
      worker!(inherited)
      assert ThreadGroups.inherit(%{agent_id: s.pm.id, session_id: helper.id}, inherited) == :ok
      assert ThreadGroups.group_of({:worker, inherited}) == first.id

      assert ThreadGroups.remove_member({:thread, thread.id}) == first.id
      assert ThreadGroups.group_of({:thread, thread.id}) == nil
      assert ThreadGroups.resolve("chief-of-staff") == {:ok, {:agent, s.chief.id}}
    end
  end

  describe "the index and its broadcasts" do
    @tag spec: "ontic.thread_groups.index"
    @tag spec: "ontic.thread_groups.broadcasts"
    test "groups come oldest first, a change broadcasts and a fold does not", %{
      s: s,
      thread: thread
    } do
      :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())

      {:ok, a} = ThreadGroups.create("Alpha", [{:thread, thread.id}])
      assert_receive {:thread_changed, {:group, id}} when id == a.id
      {:ok, b} = ThreadGroups.create("Beta", [{:agent, s.pm.id}])
      assert_receive {:thread_changed, {:group, id}} when id == b.id

      ids = Enum.map(ThreadGroups.index().groups, & &1.id)
      assert Enum.filter(ids, &(&1 in [a.id, b.id])) == [a.id, b.id]

      {:ok, renamed} = ThreadGroups.rename(a.id, "  Alpha work  ")
      assert renamed.name == "Alpha work"
      assert_receive {:thread_changed, {:group, id}} when id == a.id

      assert ThreadGroups.toggle_collapsed(a.id) == {:ok, true}
      assert ThreadGroups.toggle_collapsed(a.id) == {:ok, false}
      refute_receive {:thread_changed, _}, 50

      assert {:error, %Ecto.Changeset{}} = ThreadGroups.rename(a.id, "   ")
    end
  end
end
