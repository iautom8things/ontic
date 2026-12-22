Code.require_file("backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.ThreadGroupsRemoteTest do
  # Thread groups across machines (TG2, TG3): a member on another machine
  # held by its stable key, and the auto-grouping thread.open runs, one
  # group per caller even when two opens race.
  use Ontic.DataCase, async: true

  @moduletag :runtime

  alias Ontic.{BackfillHelper, Repo, ThreadGroups, Threads, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.ThreadGroups.Member

  setup do
    s = BackfillHelper.fresh_project!()
    {:ok, thread} = Threads.create(s.triage, %{title: "Retry review"}, by: :owner)
    {:ok, s: s, thread: thread}
  end

  @tag spec: "ontic.thread_groups.remote_members"
  test "a thread on another machine is a member by its stable key, moved like any other", %{
    thread: thread
  } do
    assert {:ok, {:peer, "annex", "thread:0193-a"} = remote} =
             ThreadGroups.resolve("annex:thread:0193-a")

    assert ThreadGroups.resolve("annex:session:1") == {:error, :unknown}

    {:ok, a} = ThreadGroups.create("Release train", [{:thread, thread.id}, remote])
    {:ok, b} = ThreadGroups.create("Docs")
    Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())

    assert {:ok, _member} = ThreadGroups.put_member(b.id, remote)
    assert_receive {:thread_changed, {:group, id}} when id == b.id
    assert ThreadGroups.group_of(remote) == b.id

    index = ThreadGroups.index()
    assert index.remote == [%{group_id: b.id, peer: "annex", peer_key: "thread:0193-a"}]
    assert index.by_slug[thread.id] == a.id

    assert [%{key: "annex:thread:0193-a", kind: :remote}] =
             Enum.find(ThreadGroups.list(work: true), &(&1.id == b.id)).members

    # A member is one local target or one remote pair, never both.
    assert_raise Ecto.ConstraintError, fn ->
      Repo.insert!(%Member{group_id: a.id, thread_id: thread.id, peer: "annex", peer_key: "x"})
    end

    assert ThreadGroups.remove_member(remote) == b.id
    assert ThreadGroups.index().remote == []
  end

  @tag spec: "ontic.thread_groups.auto_group"
  test "an opened thread joins its caller's group, or a new one led by the caller", %{
    s: s,
    thread: thread
  } do
    caller = ToolsHelpers.session!(s.pm)

    assert {:ok, %{name: "Triage PM", id: id}} =
             ThreadGroups.gather(caller, {:thread, thread.id}, nil, "Triage PM")

    assert ThreadGroups.group_of({:agent, s.pm.id}) == id
    assert ThreadGroups.group_of({:thread, thread.id}) == id

    remote = {:peer, "annex", "thread:0193-b"}
    assert {:ok, %{id: ^id}} = ThreadGroups.gather(caller, remote, nil, "Triage PM")
    assert ThreadGroups.group_of(remote) == id

    # A named group takes it, whoever leads it.
    {:ok, docs} = ThreadGroups.create("Docs")
    other = {:peer, "annex", "thread:0193-c"}
    assert {:ok, %{id: docs_id}} = ThreadGroups.gather(caller, other, "docs", "Triage PM")
    assert docs_id == docs.id
  end
end
