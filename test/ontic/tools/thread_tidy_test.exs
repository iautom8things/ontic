defmodule Ontic.Tools.ThreadTidyTest do
  # A chat with no project settles and unsettles what its domain sees on this machine, one
  # or many at once, and leaves alone what is pinned, works or waits.
  use Ontic.DataCase, async: true

  import Ontic.ToolsHelpers

  alias Ontic.{Agents, Ledger, Projects, Repo, Threads, Tools, Watches}
  alias Ontic.Holds.Hold
  alias Ontic.Ledger.Change
  alias Ontic.Sessions.Turn
  alias Ontic.Workers.Worker

  @moduletag :tools
  @moduletag spec: "ontic.tools.thread_tidy"
  @missing {:error, "No thread in your project has that id."}

  setup :clean_secrets

  setup do
    s = seed!()
    {:ok, filed} = Threads.create(s.triage, %{title: "Fix login"}, by: :owner)
    {:ok, loose} = Threads.create_standalone(%{title: "Loose", profile: "work"}, by: :owner)
    %{s: s, filed: filed, loose: loose, chief: ctx(session!(s.chief)), pm: agent!()}
  end

  defp agent!(attrs \\ %{}) do
    n = System.unique_integer([:positive])

    attrs =
      Map.merge(
        %{
          slug: "tidy-#{n}",
          name: "Tidy #{n}",
          kind: :chat,
          harness: :claude,
          model: "opus",
          profile: "work",
          permission: :ask,
          tools: ["thread.*"]
        },
        attrs
      )

    {:ok, %{agent: agent}} = Agents.create(:owner, attrs)
    agent
  end

  # A chat in a standalone thread on `profile`, which reads what that login's domain does.
  defp plain(profile) do
    {:ok, thread} = Threads.create_standalone(%{title: "Tidying", profile: profile}, by: :owner)
    domain = Ontic.Domains.domain_of({thread.harness, profile})
    attrs = %{thread_id: thread.id, harness: thread.harness, profile: profile, domain: domain}
    ctx(session!(Agents.get("plain"), attrs))
  end

  defp settle(ctx, args), do: Tools.call(ctx, "thread.settle", args)
  defp unsettle(ctx, args), do: Tools.call(ctx, "thread.unsettle", args)

  defp hold!(session, kind, until \\ nil) do
    n = System.unique_integer([:positive]) + 800_000

    {:ok, _} =
      Ledger.transact({:system, :test}, "A hold", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: kind,
           target: "Which branch?",
           status: :pending,
           snoozed_until: until,
           agent_id: session.agent_id,
           session_id: session.id
         })}
      end)
  end

  # A worker that `starter` started, with no session when `session` is nil. It asked for no
  # word from it, so nothing but the worker's own row tells of it.
  defp worker!(s, starter, session, attrs \\ %{}) do
    ref = "tidy-w#{System.unique_integer([:positive])}"

    session =
      session &&
        session!(
          s.worker,
          Map.merge(%{kind: :worker, ticket_ref: ref, project_id: s.triage.id}, session)
        )

    row = %Worker{
      ticket_ref: ref,
      title: "Work",
      repo: "/tmp/triage",
      project_id: s.triage.id,
      domain: :work,
      status: :started,
      session_id: session && session.id,
      session_ids: if(session, do: [session.id], else: []),
      started_by_agent_id: starter.agent_id,
      started_by_session_id: starter.id
    }

    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker", fn _change ->
        {:ok, Repo.insert!(struct!(row, attrs))}
      end)

    session
  end

  defp why(%{left_alone: left}, key), do: Enum.find_value(left, &(&1.thread == key && &1.why))

  defp by(reason) do
    change = Repo.get_by!(Change, reason: reason)
    {change.actor_kind, change.actor_id, change.session_id, change.turn_seq}
  end

  test "any chat with no project settles and brings back threads and agents' chats", ctx do
    custom = ctx(session!(agent!()))
    operator = ctx(session!(Agents.get("operator")))

    for caller <- [ctx.chief, plain("work"), operator, custom] do
      for %{id: id} <- [ctx.filed, ctx.loose], key <- [id, "thread:" <> id] do
        assert {:ok, %{settled: true}} = settle(caller, %{"thread" => key})
        assert Threads.get(id).settled_at
        assert {:ok, %{settled: false}} = unsettle(caller, %{"thread" => key})
        refute Threads.get(id).settled_at
      end

      for key <- [ctx.pm.slug, ctx.pm.id, "chat:" <> ctx.pm.id] do
        key_back = "chat:" <> ctx.pm.id
        assert {:ok, %{settled: true, key: ^key_back}} = settle(caller, %{"thread" => key})
        assert Repo.reload!(ctx.pm).settled_at
        assert {:ok, %{settled: false}} = unsettle(caller, %{"thread" => key})
        refute Repo.reload!(ctx.pm).settled_at
      end
    end
  end

  test "one call settles many, and says why it left the others", ctx do
    {:ok, _} = Threads.pin(ctx.loose)
    unknown = Ecto.UUID.generate()
    keys = [ctx.filed.id, ctx.loose.id, ctx.pm.slug, unknown, ctx.filed.id]

    assert {:ok, answer} = settle(ctx.chief, %{"threads" => keys})

    assert answer.settled == [
             %{thread: ctx.filed.id, title: "Fix login"},
             %{thread: ctx.pm.slug, title: ctx.pm.name}
           ]

    assert answer.left_alone == [
             %{thread: ctx.loose.id, why: "Left alone. It is pinned."},
             %{thread: unknown, why: elem(@missing, 1)}
           ]

    refute Threads.get(ctx.loose.id).settled_at

    assert {:ok, %{unsettled: [_, _], left_alone: []}} =
             unsettle(ctx.chief, %{"thread" => ctx.filed.id, "threads" => [ctx.pm.slug]})

    refute Threads.get(ctx.filed.id).settled_at
    refute Repo.reload!(ctx.pm).settled_at
    assert {:error, "Name a thread" <> _} = settle(ctx.chief, %{})
    assert {:error, "Name a thread" <> _} = settle(ctx.chief, %{"threads" => []})
  end

  test "what works, waits, is stuck or is pinned stays, a thread and a chat alike", ctx do
    owner = Ontic.Identity.display_name()

    cases = [
      {"It is working.", &session!(&1, Map.put(&2, :status, :running))},
      {"It stopped before it was done.",
       &session!(&1, Map.merge(&2, %{status: :ended, end_reason: :crashed}))},
      {"A worker it started is stuck.",
       fn agent, at ->
         starter = session!(agent, Map.put(at, :status, :idle))
         worker!(ctx.s, starter, %{status: :ended, end_reason: :crashed})
       end},
      {"A worker it started waits for #{owner}.",
       fn agent, at ->
         starter = session!(agent, Map.put(at, :status, :idle))
         ctx.s |> worker!(starter, %{status: :idle}) |> hold!(:ask)
       end}
      | for kind <- [:question, :ask, :tool, :draft] do
          {"It waits for #{owner}.",
           fn agent, at -> agent |> session!(Map.put(at, :status, :idle)) |> hold!(kind) end}
        end
    ]

    for {why, busy!} <- cases do
      chat = agent!()
      {:ok, thread} = Threads.create_standalone(%{agent: chat, profile: "work"}, by: :owner)
      busy!.(chat, %{})
      busy!.(chat, %{thread_id: thread.id})

      assert {:ok, %{settled: []} = answer} =
               settle(ctx.chief, %{"threads" => [chat.slug, thread.id]})

      assert why(answer, chat.slug) == "Left alone. " <> why
      assert why(answer, thread.id) == "Left alone. " <> why
      assert settle(ctx.chief, %{"thread" => thread.id}) == {:error, "Left alone. " <> why}
      refute Repo.reload!(chat).settled_at
      refute Threads.get(thread.id).settled_at
    end

    {:ok, _} = Agents.pin(ctx.pm)
    pinned = {:error, "Left alone. It is pinned."}
    assert settle(ctx.chief, %{"thread" => ctx.pm.slug}) == pinned
  end

  test "whatever started a worker that is not done stays, though the sidebar shows it idle",
       ctx do
    owner = Ontic.Identity.display_name()
    later = DateTime.add(DateTime.utc_now(), 3600)

    cases = [
      {"A worker it started did not start.", &worker!(ctx.s, &1, nil, %{status: :failed})},
      {"A worker it started is not done.", &worker!(ctx.s, &1, nil, %{status: :queued})},
      {"A worker it started waits for #{owner}.",
       &(ctx.s |> worker!(&1, %{status: :waiting}) |> hold!(:question, later))},
      {"A worker it started is not done.", &worker!(ctx.s, &1, %{status: :running})}
    ]

    for {why, start!} <- cases do
      chat = agent!()
      {:ok, thread} = Threads.create_standalone(%{agent: chat, profile: "work"}, by: :owner)
      start!.(session!(chat, %{status: :idle}))
      start!.(session!(chat, %{thread_id: thread.id, status: :idle}))

      {:ok, answer} = settle(ctx.chief, %{"threads" => [chat.id, thread.id]})
      assert answer.settled == []
      assert why(answer, chat.id) == "Left alone. " <> why
      assert why(answer, thread.id) == "Left alone. " <> why
    end

    # One that was stopped, or merged and rests, is done.
    now = DateTime.utc_now()
    starter = session!(ctx.pm, %{status: :idle})
    worker!(ctx.s, starter, nil, %{status: :failed, stopped_at: now})
    worker!(ctx.s, starter, %{status: :idle}, %{stage: :merged, merged_at: now})
    worker!(ctx.s, starter, %{status: :ended, end_reason: :finished})
    assert {:ok, %{settled: true}} = settle(ctx.chief, %{"thread" => ctx.pm.slug})
  end

  test "the summary says which one had a reply the owner has not read", ctx do
    session = session!(ctx.pm, %{status: :idle})
    now = DateTime.utc_now()
    Repo.update_all(from(t in Turn, where: t.session_id == ^session.id), set: [ended_at: now])

    {:ok, %{settled: settled}} =
      settle(ctx.chief, %{"threads" => [ctx.pm.slug, ctx.filed.id]})

    assert settled == [
             %{thread: ctx.pm.slug, title: ctx.pm.name, note: "had an unread reply"},
             %{thread: ctx.filed.id, title: "Fix login"}
           ]
  end

  test "a question the owner snoozed still holds its thread", ctx do
    session = session!(ctx.s.pm, %{thread_id: ctx.filed.id, status: :idle})
    hold!(session, :question, DateTime.add(DateTime.utc_now(), 3600))

    assert {:error, "Left alone. It waits" <> _} =
             settle(ctx.chief, %{"thread" => ctx.filed.id})
  end

  test "a settle ends no session or watch, and the ledger names the caller", ctx do
    session = session!(ctx.s.pm, %{thread_id: ctx.filed.id, status: :idle})
    chat = session!(ctx.pm, %{status: :idle})
    {:ok, watch} = Watches.create(session, %{"label" => "Review", "delay_seconds" => 3600})

    args = %{"threads" => [ctx.filed.id, ctx.pm.id]}
    assert {:ok, %{settled: [_, _]}} = settle(ctx.chief, args)
    assert {:ok, %{unsettled: [_, _]}} = unsettle(ctx.chief, args)

    assert Repo.reload!(session).status == :idle
    assert Repo.reload!(chat).status == :idle
    assert Repo.reload!(watch).status == :active

    for reason <- [
          "thread.settle " <> ctx.filed.id,
          "thread.unsettle " <> ctx.filed.id,
          "Settled #{ctx.pm.name}'s chat",
          "Brought back #{ctx.pm.name}'s chat"
        ],
        do: assert(by(reason) == ctx.chief.actor)
  end

  test "a work caller hears of nothing personal", ctx do
    {:ok, home} =
      Projects.create(:owner, %{name: "Garden", slug: "tidy-garden", domain: :personal})

    {:ok, filed} = Threads.create(home, %{title: "Beds", agent: ctx.pm}, by: :owner)
    {:ok, loose} = Threads.create_standalone(%{title: "Diary", profile: "personal"}, by: :owner)
    chat = agent!(%{profile: "personal"})
    keys = [filed.id, loose.id, chat.slug, chat.id, "chat:" <> chat.id]

    work = plain("work")

    for key <- keys,
        call <- [&settle/2, &unsettle/2],
        do: assert(call.(work, %{"thread" => key}) == @missing)

    assert {:ok, %{settled: [], left_alone: left}} = settle(work, %{"threads" => keys})
    assert Enum.all?(left, &(&1.why == elem(@missing, 1)))

    assert {:ok, %{settled: settled, left_alone: []}} = settle(ctx.chief, %{"threads" => keys})
    assert length(settled) == length(keys)
  end

  test "archived threads and agents with no chat of their own read as unknown", ctx do
    {:ok, _} = Threads.archive(ctx.filed)
    {:ok, _} = Agents.archive(:owner, ctx.pm)

    for key <- [ctx.filed.id, ctx.pm.slug, "plain", "worker", "nobody", "chat:nobody", "me"],
        do: assert(settle(ctx.chief, %{"thread" => key}) == @missing)
  end

  test "a project's agent, a worker and a helper reach no further than before", ctx do
    pm = ctx(session!(ctx.s.pm))
    worker = session!(agent!(), %{kind: :worker, ticket_ref: "tidy-w", project_id: nil})
    chief_in_project = ctx(session!(ctx.s.chief, %{project_id: ctx.s.triage.id}))

    for caller <- [pm, ctx(worker), chief_in_project], key <- [ctx.loose.id, ctx.pm.slug] do
      assert settle(caller, %{"thread" => key}) == @missing
      assert {:ok, %{settled: [], left_alone: [_]}} = settle(caller, %{"threads" => [key]})
    end

    helper = session!(agent!(), %{kind: :helper, parent_session_id: ctx.chief.session.id})

    assert settle(ctx(helper), %{"thread" => ctx.loose.id}) ==
             {:error, "A helper cannot manage threads."}

    # One of its own project it names alone goes as before, even mid-turn.
    session!(ctx.s.pm, %{thread_id: ctx.filed.id, status: :running})
    assert {:ok, %{left_alone: [_]}} = settle(pm, %{"threads" => [ctx.filed.id]})
    assert {:ok, %{settled: true}} = settle(pm, %{"thread" => ctx.filed.id})
  end

  test "archive and rename reach no further, even for the chief of staff", ctx do
    for caller <- [ctx.chief, plain("work")], id <- [ctx.filed.id, ctx.loose.id] do
      for name <- ["thread.archive", "thread.unarchive"],
          do: assert(Tools.call(caller, name, %{"thread" => id}) == @missing)

      args = %{"thread" => id, "title" => "Taken"}
      assert Tools.call(caller, "thread.rename", args) == @missing
    end
  end
end
