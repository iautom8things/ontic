defmodule Ontic.ThreadsTest do
  # Project threads (ontic.runtime.session.req.project_threads): more chats
  # with a project's PM beside its canonical one, each with its own key,
  # workdir, resume chain, picks, allowances, images and shared writes.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  import Ontic.ToolsHelpers, only: [count: 1, session!: 2, unfinished_secrets: 0]

  alias Ontic.{
    Agents,
    Attachments,
    Holds,
    Paths,
    Projects,
    Repo,
    Runtime,
    Threads
  }

  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  @command "rm -rf /Users/example/dev/home/other/tmp"

  defp thread!(project, attrs \\ %{}) do
    {:ok, thread} = Threads.create(project, attrs, by: :owner)
    thread
  end

  defp ended!(pm, thread, harness_session_id, attrs \\ %{}) do
    session!(
      pm,
      Map.merge(
        %{
          thread_id: thread && thread.id,
          status: :ended,
          end_reason: :idle,
          ended_at: DateTime.utc_now(),
          harness_session_id: harness_session_id,
          pointer: %{"id" => harness_session_id}
        },
        attrs
      )
    )
  end

  describe "keys, workdirs and images" do
    @tag spec: "ontic.runtime.session.req.project_threads"
    @tag spec: "ontic.runtime.session.req.registry_keys"
    @tag spec: "ontic.runtime.session.scenario.threads_side_by_side"
    @tag spec: "ontic.visibility.thread_scope"
    test "Claude, Codex, Antigravity and Grok threads run side by side with the canonical chat",
         %{seeded: s} do
      canonical = start!(s.pm)

      threads =
        for {harness, profile} <- [
              claude: "work",
              codex: "work",
              antigravity: "personal",
              grok: "work"
            ],
            do: thread!(s.triage, %{harness: harness, profile: profile})

      ids = for thread <- threads, do: start!(s.pm, thread_id: thread.id)
      assert length(Enum.uniq([canonical | ids])) == 5

      for {thread, id} <- Enum.zip(threads, ids) do
        row = Repo.get!(Session, id)
        assert {row.kind, row.thread_id, row.harness} == {:chat, thread.id, thread.harness}
        assert row.cwd == Paths.thread_workdir("triage", thread.id)
        assert File.dir?(row.cwd)
        assert Runtime.lookup({:thread, thread.id}) == id
        assert Runtime.start_session(s.pm, thread_id: thread.id) == {:ok, id}
        assert Attachments.scope(row) == {row.domain, thread.id}
      end

      row = Repo.get!(Session, canonical)
      assert row.cwd == Paths.workdir("triage")
      assert Attachments.scope(row) == {:work, s.pm.id}
      assert Runtime.lookup({:chat, s.pm.id}) == canonical

      await_down_after_end(canonical)
      refute Runtime.live?({:chat, s.pm.id})
      assert Runtime.live?({:thread, hd(threads).id})
    end
  end

  # Each argv flag joined with the value after it, for one session's starts.
  defp argv_pairs(log, id) do
    for %{"session" => ^id, "argv" => argv} <- Ontic.FakeHarness.starts(log),
        pair <- Enum.chunk_every(argv, 2, 1, :discard),
        do: Enum.join(pair, " ")
  end

  defp await_down_after_end(id) do
    {pid, ref} = monitor!(id)
    :ok = Runtime.end_session(id)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 10_000
  end

  describe "resume chains" do
    @tag spec: "ontic.runtime.session.req.project_threads"
    @tag spec: "ontic.runtime.session.scenario.thread_resume_chain"
    test "each thread resumes its own chain, never a sibling's or the canonical chat's", %{
      seeded: s
    } do
      a = thread!(s.triage)
      b = thread!(s.triage)
      canonical_earlier = ended!(s.pm, nil, "h-pm")
      a_earlier = ended!(s.pm, a, "h-a", %{cwd: Paths.thread_workdir("triage", a.id)})

      b_row = Repo.get!(Session, start!(s.pm, thread_id: b.id))
      assert b_row.parent_session_id == nil

      a_row = Repo.get!(Session, start!(s.pm, thread_id: a.id))
      assert a_row.parent_session_id == a_earlier.id
      assert Session.resumed?(a_earlier, a_row)
      refute Session.resumed?(a_earlier, %{a_row | thread_id: b.id})

      pm_row = Repo.get!(Session, start!(s.pm))
      assert pm_row.parent_session_id == canonical_earlier.id
      assert pm_row.thread_id == nil
    end
  end

  describe "picks" do
    @tag spec: "ontic.web.threads.req.switch_dividers"
    test "a thread keeps when its pick last changed, and nothing else moves that time", %{
      seeded: s
    } do
      thread = thread!(s.triage, %{model: "opus"})
      assert thread.picked_at == nil

      {:ok, named} = Threads.update(thread, %{title: "Late parcels", model: "opus"})
      assert named.picked_at == nil

      before = DateTime.utc_now()
      {:ok, picked} = Threads.update(named, %{model: "sonnet"})
      assert DateTime.compare(picked.picked_at, before) != :lt

      {:ok, renamed} = Threads.update(picked, %{title: "Parcels"})
      assert renamed.picked_at == picked.picked_at

      {:ok, higher} = Threads.update(renamed, %{effort: "high"})
      assert DateTime.after?(higher.picked_at, picked.picked_at)
    end

    @tag spec: "ontic.runtime.session.req.project_threads"
    @tag spec: "ontic.runtime.session.scenario.thread_picks_order"
    test "resume and Retry's picks beat the thread's, and the thread's beat the PM's", %{
      seeded: s
    } do
      thread = thread!(s.triage, %{harness: :codex, model: "gpt-6.2-astra", effort: "high"})
      first = start!(s.pm, thread_id: thread.id)
      row = Repo.get!(Session, first)
      assert {row.harness, row.model, row.effort} == {:codex, "gpt-6.2-astra", :high}

      {pid, ref} = monitor!(first)
      :ok = Runtime.end_session(first, :quota)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 10_000

      retry =
        start!(s.pm, thread_id: thread.id, harness: :claude, profile: "k3", model: "sonnet")

      row = Repo.get!(Session, retry)

      assert {row.harness, row.profile, row.model, row.thread_id} ==
               {:claude, "k3", "sonnet", thread.id}

      other = thread!(s.triage)

      grok =
        ended!(s.pm, other, "h-grok", %{harness: :grok, model: "grok-4.7", profile: "work"})

      resumed = Repo.get!(Session, start!(s.pm, resume: grok))
      assert {resumed.harness, resumed.thread_id} == {:grok, other.id}

      assert Agents.current_version(s.pm).harness == :claude
    end

    @tag spec: "ontic.runtime.session.req.project_threads"
    @tag spec: "ontic.runtime.session.scenario.thread_model_on_resume"
    test "a resumed, woken or recovered thread runs the thread's model, never its PM's", %{
      seeded: s,
      log: log
    } do
      assert Agents.current_version(s.pm).model == "opus"

      sonnet = thread!(s.triage, %{model: "sonnet"})
      ended = ended!(s.pm, sonnet, "h-sonnet", %{model: "sonnet"})
      assert {:ok, resumed} = Runtime.resume_for_message(ended)
      assert Repo.get!(Session, resumed).model == "sonnet"
      assert eventually(fn -> "--model sonnet" in argv_pairs(log, resumed) end)
      await_down_after_end(resumed)

      # A woken Codex row, and a recovered Retry row on Claude in a Codex thread.
      for {status, harness, model, flag} <- [
            {:idle, :codex, "gpt-6.2-astra", ~s(-c model="gpt-6.2-astra")},
            {:running, :claude, "sonnet", "--model sonnet"}
          ] do
        codex = thread!(s.triage, %{harness: :codex, model: "gpt-6.2-astra"})
        profile = if harness == :codex, do: codex.profile, else: "k3"

        row =
          session!(s.pm, %{
            thread_id: codex.id,
            status: status,
            harness: harness,
            model: model,
            profile: profile,
            domain: Ontic.Domains.domain_of({harness, profile}),
            harness_session_id: "h-#{status}",
            pointer: %{"id" => "h-#{status}"},
            turn: 0
          })

        id =
          case status do
            :idle ->
              {:ok, id} = Runtime.wake_for_message(row)
              id

            :running ->
              relaunch = &Runtime.start_session(&1.agent_id, resume: &1, thread_id: &1.thread_id)
              assert [{id, :resumed}] = Ontic.Runtime.Recovery.run([row], relaunch)
              id
          end

        assert id == row.id
        assert eventually(fn -> flag in argv_pairs(log, id) end)
        await_down_after_end(id)
      end
    end

    @tag spec: "ontic.runtime.session.req.project_threads"
    @tag spec: "ontic.visibility.agent_text_screened"
    test "a save checks the model, the login and secret screening, and writes nothing on a refusal",
         %{seeded: s} do
      %{project: env, agent: env_pm} = env_pm!()
      {:ok, env} = Projects.update(:owner, env, %{lead_agent_id: env_pm.id})
      before = count(Thread)

      assert {:error, "Claude has no model gpt-6.2-sol." <> _} =
               Threads.create(s.triage, %{model: "gpt-6.2-sol"})

      # An agent keeps to the default. The owner picks any login.
      assert {:error, {:refused, refusal}} =
               Threads.create(env, %{profile: "work"}, by: :agent)

      assert refusal =~ "#{env.name} is personal"

      assert count(Thread) == before
      assert {:ok, %{profile: "work"}} = Threads.create(env, %{profile: "work"}, by: :owner)
      prefix = String.duplicate("a", Thread.title_max())
      title = prefix <> "more"

      assert {:ok, %Thread{title: ^title} = thread} =
               Threads.create(s.triage, %{title: title}, by: :owner)

      assert Threads.get(thread.id).title == title
      assert Threads.label(thread, "PM") == prefix

      assert {:ok, %{harness: :grok, model: "grok-4.7", effort: nil}} =
               Threads.update(thread, %{harness: "grok"})

      unfinished_secrets()

      assert {:error, "Ontic could not check the title for secrets" <> _} =
               Threads.create(s.triage, %{title: "Fix login"})
    end
  end

  describe "archive" do
    @tag spec: "ontic.runtime.session.req.project_threads"
    @tag spec: "ontic.runtime.session.scenario.archived_thread_refused"
    test "archiving ends the thread's sessions and refuses a start until unarchived", %{
      seeded: s
    } do
      thread = thread!(s.triage)
      id = start!(s.pm, thread_id: thread.id)
      idle = thread!(s.triage)
      left = session!(s.pm, %{thread_id: idle.id, status: :idle})

      assert {:ok, %{archived_at: %DateTime{}} = archived} = Threads.archive(thread)
      assert {:ok, _} = Threads.archive(idle)

      for row <- [Repo.get!(Session, id), Repo.reload!(left)],
          do: assert({row.status, row.end_reason} == {:ended, :ended_by_owner})

      assert Runtime.start_session(s.pm, thread_id: thread.id) == {:error, :archived}
      refute Runtime.live?({:thread, thread.id})
      refute thread.id in Enum.map(Threads.list_for_project(s.triage), & &1.id)
      assert thread.id in Enum.map(Threads.list_for_project(s.triage, archived: true), & &1.id)

      {:ok, _} = Threads.unarchive(archived)
      assert {:ok, _} = Runtime.start_session(s.pm, thread_id: thread.id)
    end
  end

  describe "allowances" do
    # Run free holds nothing, so each call meets the ask-me floor.
    defp gate(id),
      do:
        Gate.check(%{Rows.get(id) | mode: :ask}, %{tool: "Bash", command: @command, cwd: "/tmp"})

    @tag spec: "ontic.runtime.floor.allowance_owner"
    @tag spec: "ontic.runtime.floor.scenario.allowance_stays_in_its_thread"
    test "Thread B and the canonical chat cannot spend Thread A's approval", %{seeded: s} do
      a = start!(s.pm, thread_id: thread!(s.triage).id)
      b = start!(s.pm, thread_id: thread!(s.triage).id)
      canonical = start!(s.pm)

      assert {:hold, text} = gate(a)
      [_, ref] = Regex.run(~r/hold (h-\d+)\./, text)
      {:ok, hold} = Holds.approve(:owner, Holds.get(ref))

      assert {:hold, _} = gate(b)
      assert {:hold, _} = gate(canonical)
      assert Holds.get(hold.id).used_at == nil

      later_on_a = %{Rows.get(a) | session_id: Ecto.UUID.generate(version: 7)}
      assert {:ok, %Hold{id: id}} = Holds.use_allowance(later_on_a, hold.digest)
      assert id == hold.id
    end
  end

  describe "any login" do
    @tag spec: "ontic.domains.req.owner_any_login"
    test "a project moves to personal with a thread open on a work login" do
      {:ok, project} =
        Projects.create(:owner, %{name: "Release desk", slug: "release-desk", domain: :work})

      {:ok, %{agent: pm}} =
        Agents.create(:owner, %{
          slug: "release-pm",
          name: "Release PM",
          kind: :chat,
          project_id: project.id,
          harness: :claude,
          model: "opus",
          profile: "personal",
          permission: :ask
        })

      {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
      thread = thread!(project, %{title: "Release notes", profile: "work"})

      assert {:ok, %{domain: :personal}} = Projects.update(:owner, project, %{domain: :personal})
      assert Threads.get(thread.id).profile == "work"
    end
  end
end
