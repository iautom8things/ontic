defmodule Ontic.Agents.PresenceThreadsTest do
  # A project thread is a thread of its own in Presence: its row, its
  # holds, its helpers and its children, apart from its PM's canonical chat
  # and from its sibling threads.
  use Ontic.DataCase, async: true

  @moduletag :agents

  alias Ontic.{Agents, Repo, Threads, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.Holds.Hold

  setup do
    s = ToolsHelpers.seed!()
    {:ok, a} = Threads.create(s.triage, %{title: "Pricing review"}, by: :owner)
    {:ok, b} = Threads.create(s.triage, %{harness: :codex}, by: :owner)
    {:ok, s: s, a: a, b: b}
  end

  defp rows, do: Presence.threads(Agents.list())

  defp hold!(session, n, kind \\ :tool) do
    {:ok, {_change, hold}} =
      Ontic.Ledger.transact({:system, :test}, "A hold", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: 9100 + n,
           ref: "h-#{9100 + n}",
           kind: kind,
           tool: "Bash",
           target: "mix test",
           payload: %{},
           agent_id: session.agent_id,
           session_id: session.id
         })}
      end)

    hold
  end

  @tag spec: "ontic.web.threads.req.activity_runs_on"
  test "a PM, its rail row and Home count only active workers, and idle ones leave the PM at rest",
       %{s: s} do
    starter = ToolsHelpers.session!(s.pm, %{status: :idle})
    home = fn -> OnticWeb.ThreadGuard.home_guard_summary(:all).workers end
    base = home.()

    worker! = fn ref, status, attrs ->
      session = ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: ref, status: status})

      {:ok, _} =
        Ontic.Ledger.transact({:system, :test}, "A delegated worker", fn _change ->
          {:ok,
           Repo.insert!(
             struct!(
               Ontic.Workers.Worker,
               Map.merge(
                 %{
                   ticket_ref: ref,
                   title: ref,
                   board: "presence",
                   repo: "/tmp/presence",
                   domain: :work,
                   harness: :claude,
                   status: :started,
                   stage: :working,
                   notify_starter: true,
                   started_by_agent_id: s.pm.id,
                   started_by_session_id: starter.id,
                   session_id: session.id,
                   session_ids: [session.id]
                 },
                 attrs
               )
             )
           )}
        end)

      session
    end

    running = worker!.("bw-dl1", :running, %{})
    idle = worker!.("bw-dl2", :idle, %{})

    # A worker someone else started in the PM's project.
    worker!.("bw-dl3", :running, %{
      project_id: s.triage.id,
      started_by_agent_id: nil,
      started_by_session_id: nil
    })

    pm = fn -> Enum.find(rows(), &(&1.slug == s.pm.slug and is_nil(&1.thread_id))) end

    rail_count = fn ->
      for(
        {_group, rows} <- OnticWeb.Live.Shell.threads(),
        row <- rows,
        row.slug == s.pm.slug,
        do: row
      )
      |> hd()
      |> Map.get(:delegated_count)
    end

    assert %{delegated_count: 1, presence: :working, delegated_workers: [_, _]} = pm.()
    assert home.() == base + 2
    assert OnticWeb.ThreadGuard.delegated_worker_counts().by_agent[s.pm.id] == 1

    Repo.update!(Ecto.Changeset.change(running, status: :idle))

    # Both finished their turns: still listed, counted nowhere, and the PM
    # reads its own session again. Its rail row falls back to the project's
    # active worker instead of hiding the count.
    assert %{delegated_count: 0, presence: :idle, delegated_workers: [_, _]} = pm.()
    assert rail_count.() == 1
    assert home.() == base + 1
    assert OnticWeb.ThreadGuard.delegated_worker_counts().by_agent[s.pm.id] == nil

    # An idle worker holding a pending tool call waits on the owner, so Home
    # counts it again.
    hold!(idle, 40)
    assert home.() == base + 2
  end

  @tag spec: "ontic.web.shell.req.thread_rows"
  @tag spec: "ontic.web.shell.req.presence_words"
  @tag spec: "ontic.web.shell.req.helper_rows"
  test "open project threads get own rows with isolated holds, helpers, children, and announcements",
       %{s: s, a: a, b: b} do
    canonical = ToolsHelpers.session!(s.pm, %{status: :idle})
    in_a = ToolsHelpers.session!(s.pm, %{thread_id: a.id, status: :idle})
    in_b = ToolsHelpers.session!(s.pm, %{thread_id: b.id, status: :idle})

    {:ok, archived} = Threads.create(s.triage, %{}, by: :owner)
    {:ok, _} = Threads.archive(archived)

    helper =
      ToolsHelpers.session!(Agents.get("helper"), %{
        kind: :helper,
        parent_session_id: in_a.id,
        status: :running
      })

    hold!(canonical, 1)
    hold!(in_a, 2, :ask)

    # The helper asked another agent, whose hold shows in the same thread.
    below =
      ToolsHelpers.session!(Agents.get("helper"), %{
        kind: :helper,
        parent_session_id: helper.id,
        root_session_id: in_a.id,
        status: :running
      })

    hold!(below, 3, :draft)

    ToolsHelpers.session!(s.worker, %{
      kind: :worker,
      ticket_ref: "bw-7q2",
      parent_session_id: in_b.id,
      status: :running
    })

    # A resumed thread chat carries on its thread's line: no child.
    ToolsHelpers.session!(s.pm, %{thread_id: b.id, status: :idle, parent_session_id: in_b.id})

    assert Presence.waiting({:chat, s.pm.id}) == 1
    assert Presence.waiting({:thread, a.id}) == 2
    assert Presence.waiting({:thread, b.id}) == 0
    assert Presence.children() == %{{:thread, a.id} => 2, {:thread, b.id} => 1}
    helper_id = helper.id
    below_id = below.id

    assert [{{:thread, a_id}, [%{id: ^helper_id}, %{id: ^below_id}]}] =
             Map.to_list(Presence.helpers())

    assert a_id == a.id

    all_rows = rows()
    slugs = Enum.map(all_rows, & &1.slug)
    pm_at = Enum.find_index(slugs, &(&1 == "triage-pm"))
    assert Enum.slice(slugs, pm_at, 3) == ["triage-pm", a.id, b.id]
    refute archived.id in slugs

    by_slug = Map.new(all_rows, &{&1.slug, &1})
    assert %{waiting: 1, helpers: [], children: 0} = by_slug["triage-pm"]

    assert %{
             name: "Pricing review",
             waiting: 2,
             presence: :waiting,
             helpers: [%{id: ^helper_id}, _]
           } =
             by_slug[a.id]

    assert %{waiting: 0, children: 1} = by_slug[b.id]

    Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())
    session = %{kind: :chat, agent_id: s.pm.id, ticket_ref: nil, thread_id: a.id}
    assert Presence.key(session) == {:thread, a.id}
    Presence.announce(Map.put(session, :parent_session_id, nil))
    assert_received {:thread_changed, {:thread, ^a_id}}
  end
end
