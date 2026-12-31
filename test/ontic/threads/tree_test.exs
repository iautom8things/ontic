defmodule Ontic.Threads.TreeTest do
  # Which row a thread stands under and what counts below it
  # (ontic.runtime.session.req.thread_tree), and what old rows get
  # (ontic.runtime.session.req.thread_starter).
  use Ontic.DataCase, async: true

  @moduletag :runtime

  alias Ontic.{Attention, Ledger, Projects, Threads, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.Runtime.Inbox
  alias Ontic.Threads.{Starter, Tree}
  alias Ontic.Workers.Worker

  setup do
    ToolsHelpers.clean_secrets(%{})
    s = ToolsHelpers.seed!()
    {:ok, project} = Projects.create(:owner, %{name: "Billing", domain: :work})
    {:ok, _} = Projects.Lead.ensure(:owner, project)
    project = Projects.get(project.id, as: :owner)
    %{s: s, project: project, pm: Projects.Lead.lead(project)}
  end

  defp thread!(project, title, bind \\ %{}) do
    {:ok, thread} = Threads.create(project, %{title: title}, by: :owner, bind: bind)
    thread
  end

  defp child!(project, title, from),
    do: thread!(project, title, Starter.agent("PM", from && "thread:" <> from.id))

  defp lead!(project, thread) do
    {:ok, project} = Projects.update(:owner, project, %{lead_thread_id: thread.id})
    project
  end

  defp put!(row, changes), do: row |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp worker!(ref, fields) do
    {:ok, {_change, worker}} =
      Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        base = %Worker{
          ticket_ref: ref,
          title: ref,
          repo: "/tmp/x",
          status: :started,
          domain: :work
        }

        {:ok, base |> struct!(fields) |> Repo.insert!()}
      end)

    worker
  end

  defp tree(agents),
    do:
      agents
      |> Enum.map(&Ontic.Agents.get(&1.id))
      |> Presence.threads()
      |> Attention.presence_rows(open_threads: true)
      |> Tree.read()

  defp up(tree, %Threads.Thread{id: id}), do: tree[{:thread, id}].parent
  defp all(tree, key), do: Tree.counts(tree[key], fn _domain -> true end)
  defp ago(hours), do: DateTime.add(DateTime.utc_now(), -hours, :hour)

  @tag spec: "ontic.runtime.session.req.thread_tree"
  test "a child stands under the nearest row above it, and else under the lead", c do
    lead = thread!(c.project, "Lead")
    lead!(c.project, lead)
    top = thread!(c.project, "Top")
    middle = child!(c.project, "Middle", top)
    leaf = child!(c.project, "Leaf", middle)
    lost = child!(c.project, "Lost", nil)
    mine = thread!(c.project, "Mine")

    tree = tree([c.pm])
    assert up(tree, leaf) == {:thread, middle.id}
    assert up(tree, lost) == {:thread, lead.id}
    assert {up(tree, mine), up(tree, top), up(tree, lead)} == {nil, nil, nil}

    # A settled and an archived one hand on what is under them.
    {:ok, _} = Threads.settle(middle)
    assert up(tree([c.pm]), leaf) == {:thread, top.id}
    {:ok, _} = Threads.archive(Threads.get(middle.id))
    assert up(tree([c.pm]), leaf) == {:thread, top.id}
    {:ok, _} = Threads.settle(top)
    assert up(tree([c.pm]), leaf) == {:thread, lead.id}

    # With the lead away too it has a row of its own, and one that is gone is no error.
    {:ok, _} = Threads.settle(lead)
    assert up(tree([c.pm]), leaf) == nil
    put!(leaf, parent_thread_id: Ecto.UUID.generate())
    assert up(tree([c.pm]), leaf) == nil
  end

  @tag spec: "ontic.runtime.session.req.thread_tree"
  test "a row says its project's lead, and where a parent without a row went on", c do
    lead = thread!(c.project, "Lead")
    lead!(c.project, lead)
    top = thread!(c.project, "Top")
    leaf = child!(c.project, "Leaf", top)

    assert %{lead: {:thread, id}, moved: nil} = tree([c.pm])[{:thread, leaf.id}]
    assert id == lead.id

    put!(top, away: %{"state" => "gone", "instance" => "annex", "slug" => "far"})
    assert %{moved: nil} = tree([c.pm])[{:thread, leaf.id}]
    {:ok, _} = Threads.settle(Threads.get(top.id))
    assert %{moved: "annex:thread:far"} = tree([c.pm])[{:thread, leaf.id}]
  end

  @tag spec: "ontic.runtime.session.req.thread_tree"
  test "an agent's own chat leads and opens too, and a new lead takes the orphans over", c do
    orphan = child!(c.project, "Orphan", nil)
    session = ToolsHelpers.session!(c.pm)
    opened = thread!(c.project, "Opened", Starter.session(session.id))
    assert {opened.parent_thread_id, opened.opener} == {nil, "chat:" <> c.pm.id}
    assert opened.started_by == :agent and is_binary(opened.starter_name)

    tree = tree([c.pm])
    assert up(tree, orphan) == {:chat, c.pm.id}
    assert up(tree, opened) == {:chat, c.pm.id}

    # A thread an agent started leads now. Its line up and its orphan make no loop.
    under = child!(c.project, "Under", orphan)
    lead!(c.project, under)
    tree = tree([c.pm])
    assert {up(tree, under), up(tree, orphan)} == {nil, {:thread, under.id}}
    assert up(tree, opened) == {:chat, c.pm.id}
  end

  @tag spec: "ontic.runtime.session.req.thread_tree"
  test "a loop ends", c do
    a = child!(c.project, "A", nil)
    b = child!(c.project, "B", a)
    below = child!(c.project, "Below", b)
    put!(a, parent_thread_id: b.id)
    {:ok, _} = Threads.settle(below)

    tree = tree([c.pm])
    assert up(tree, a) == {:chat, c.pm.id} and up(tree, b) == {:chat, c.pm.id}
    assert all(tree, {:thread, b.id}) == %{active: 0, day: [0, 0, 0, 0, 0, 0, 0, 1], week: 1}
  end

  @tag spec: "ontic.runtime.session.req.thread_tree"
  test "each thing below counts once, at every depth, and only in its domain", c do
    top = thread!(c.project, "Top")
    middle = child!(c.project, "Middle", top)
    in_top = ToolsHelpers.session!(c.pm, %{thread_id: top.id, status: :idle})
    in_middle = ToolsHelpers.session!(c.pm, %{thread_id: middle.id, status: :running})
    ended = %{status: :ended, end_reason: :finished}

    # Three workers: one runs, one merged today, one was dismissed after a crash.
    run = ToolsHelpers.session!(c.pm, %{kind: :worker, ticket_ref: "t-run"})

    crash = %{
      kind: :worker,
      ticket_ref: "t-crash",
      status: :ended,
      end_reason: :crashed,
      ended_at: ago(1)
    }

    crashed = ToolsHelpers.session!(c.pm, crash)
    worker!("t-run", session_id: run.id, started_by_session_id: in_middle.id)
    worker!("t-merged", started_by_session_id: in_middle.id, merged_at: ago(2))

    worker!("t-crash",
      session_id: crashed.id,
      started_by_session_id: in_middle.id,
      stopped_at: ago(1)
    )

    # A helper of the merged worker, and a personal one of the thread.
    asked =
      ToolsHelpers.session!(c.pm, Map.merge(ended, %{kind: :worker, ticket_ref: "t-merged"}))

    helper = Map.merge(ended, %{kind: :helper, ended_at: ago(30)})
    ToolsHelpers.session!(c.pm, Map.put(helper, :parent_session_id, asked.id))

    ToolsHelpers.session!(
      c.pm,
      Map.merge(helper, %{parent_session_id: in_top.id, domain: :personal})
    )

    # An archived child counts at the time it was settled.
    old = child!(c.project, "Old", middle)
    put!(old, settled_at: ago(48), archived_at: ago(1))
    put!(child!(c.project, "Older", middle), archived_at: ago(24 * 8))

    tree = tree([c.pm])
    day = [0, 0, 0, 0, 0, 0, 0, 1]
    # Middle itself and the worker that runs.
    assert all(tree, {:thread, top.id}) == %{active: 2, day: day, week: 4}
    assert all(tree, {:thread, middle.id}) == %{active: 1, day: day, week: 3}
    assert Tree.counts(tree[{:thread, top.id}], &(&1 == :work)) == %{active: 2, day: day, week: 3}
    assert tree[{:worker, "t-run"}].parent == {:thread, middle.id}
  end

  @tag spec: "ontic.runtime.session.req.thread_tree"
  test "the last day stands in eight parts of three hours, the oldest first", c do
    top = thread!(c.project, "Top")
    asks = ToolsHelpers.session!(c.pm, %{thread_id: top.id, status: :idle})

    for hours <- [23, 4, 4, 1, 25] do
      ToolsHelpers.session!(c.pm, %{
        kind: :helper,
        parent_session_id: asks.id,
        status: :ended,
        end_reason: :finished,
        ended_at: ago(hours)
      })
    end

    put!(child!(c.project, "Done", top), settled_at: ago(10), archived_at: ago(1))

    assert all(tree([c.pm]), {:thread, top.id}) ==
             %{active: 0, day: [1, 0, 0, 0, 1, 0, 2, 1], week: 6}
  end

  @tag spec: "ontic.runtime.session.req.thread_starter"
  test "a reply is for the owner where they started or wrote, or a routine did", c do
    agents = child!(c.project, "Agents", nil)
    wrote = put!(child!(c.project, "Wrote", nil), owner_last_wrote_at: ago(1))
    routine = put!(thread!(c.project, "Routine"), started_by: :routine)
    mine = thread!(c.project, "Mine")
    pm = ToolsHelpers.session!(c.pm, %{status: :idle})
    said = fn -> tree([c.pm]) |> Map.new(fn {key, info} -> {key, Tree.theirs?(info)} end) end

    before = said.()
    assert before[{:chat, c.pm.id}] == false
    refute before[{:thread, agents.id}]
    assert Enum.all?([wrote, routine, mine], &before[{:thread, &1.id}])

    {:ok, _} = Inbox.put(pm.id, %{message_id: "m", text: "Hello", by: :owner})
    assert said.()[{:chat, c.pm.id}]
  end

  @tag spec: "ontic.runtime.session.req.thread_starter"
  test "only the owner's own words move the time they last wrote", c do
    thread = child!(c.project, "Child", nil)
    assert thread.owner_last_wrote_at == nil
    session = ToolsHelpers.session!(c.pm, %{thread_id: thread.id})
    chat = ToolsHelpers.session!(c.pm)
    peer = %{session_id: chat.id, via: "messages.send"}
    put = &Inbox.put(session.id, Map.put(&1, :text, "Hello"))

    {:ok, _} = put.(%{message_id: "a", by: :peer, from: peer})
    {:ok, _} = put.(%{message_id: "b", by: :system, from: %{via: "recovery"}})
    {:ok, _} = put.(%{message_id: "c", by: :owner, starter: "script"})
    assert Threads.get(thread.id).owner_last_wrote_at == nil
    {:ok, row} = put.(%{message_id: "d", by: :owner})
    assert Threads.get(thread.id).owner_last_wrote_at == row.inserted_at

    # An agent's own chat has its time from the messages themselves.
    assert tree([c.pm])[{:chat, c.pm.id}].thread.owner_last_wrote_at == nil
    {:ok, _} = Inbox.put(chat.id, %{message_id: "e", by: :owner, text: "x", starter: "script"})
    {:ok, row} = Inbox.put(chat.id, %{message_id: "f", by: :owner, text: "x"})
    assert tree([c.pm])[{:chat, c.pm.id}].thread.owner_last_wrote_at == row.inserted_at
  end

  @tag spec: "ontic.runtime.session.req.thread_starter"
  test "old threads get what their first message says", c do
    [mine, silent, from_thread, from_chat, from_worker, from_helper, routine] =
      threads = for n <- 1..7, do: thread!(c.project, "Old #{n}")

    source = ToolsHelpers.session!(c.pm, %{thread_id: mine.id})
    chat = ToolsHelpers.session!(c.pm)
    worker = ToolsHelpers.session!(c.pm, %{kind: :worker, ticket_ref: "t-old"})
    helper = ToolsHelpers.session!(c.pm, %{kind: :helper, parent_session_id: source.id})

    say = fn thread, message ->
      id = ToolsHelpers.session!(c.pm, %{thread_id: thread.id}).id
      {:ok, row} = Inbox.put(id, Map.merge(%{message_id: "m", text: "Hello"}, message))
      row
    end

    wrote = say.(mine, %{by: :owner})

    for {thread, by} <- [
          {from_thread, source},
          {from_chat, chat},
          {from_worker, worker},
          {from_helper, helper}
        ],
        do: say.(thread, %{by: :peer, from: %{session_id: by.id, via: "thread.open"}})

    answered = say.(from_chat, %{message_id: "n", by: :owner})
    say.(routine, %{by: :peer, from: %{via: "schedules", name: "Daily"}})

    # As an older release left them.
    ids = Enum.map(threads, & &1.id)

    Repo.update_all(from(t in Threads.Thread, where: t.id in ^ids),
      set: [started_by: :owner, owner_last_wrote_at: nil, parent_thread_id: nil, opener: nil]
    )

    before = Map.new(threads, &{&1.id, Threads.get(&1.id).updated_at})
    migrate!()

    got = fn thread ->
      t = Threads.get(thread.id)
      assert t.updated_at == before[t.id]
      {t.started_by, t.parent_thread_id, t.opener, t.owner_last_wrote_at}
    end

    assert got.(mine) == {:owner, nil, nil, wrote.inserted_at}
    assert got.(silent) == {:owner, nil, nil, silent.inserted_at}
    assert got.(routine) == {:owner, nil, nil, routine.inserted_at}
    assert got.(from_thread) == {:agent, mine.id, nil, nil}
    assert got.(from_chat) == {:agent, nil, "chat:" <> c.pm.id, answered.inserted_at}
    assert got.(from_worker) == {:agent, nil, "worker:t-old", nil}
    assert got.(from_helper) == {:agent, mine.id, nil, nil}
    assert Threads.get(from_thread.id).starter_name != nil
  end

  # The statements of this build's own migration.
  defp migrate! do
    dir = if inspect(Repo.__adapter__()) =~ "Postgres", do: "repo", else: "sqlite"
    [path] = Path.wildcard("priv/#{dir}/migrations/*_fill_starter_of_threads.exs")

    for [_, sql] <- Regex.scan(~r/execute\("""\n(.*?)"""\)/s, File.read!(path)) do
      old = Ontic.Compat.LegacyOwner.old("owner")
      Repo.query!(String.replace(sql, ~S|#{old("owner")}|, old), [], write: true)
    end
  end
end
