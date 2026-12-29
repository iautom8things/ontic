Code.require_file("workers/helpers.exs", __DIR__)

defmodule Ontic.MessagesTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{
    Agents,
    FakeHarness,
    Messages,
    Pending,
    Repo,
    Runtime,
    Threads,
    Tools,
    ToolsHelpers
  }

  alias Ontic.Runtime.{Inbox, Recovery}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Tools.Context

  @via "messages.send"

  defp caller(id), do: Session |> Repo.get!(id) |> Context.for_session()

  @tag spec: "ontic.domains.req.cross_domain_notice"
  test "PM and worker on different profiles exchange messages within their project", %{seeded: s} do
    %{project: project, agent: agent} = env_pm!()
    pm = start!(agent)
    await_event(pm, {:session_started, _})

    worker =
      start!(s.worker,
        kind: :worker,
        project: project,
        ticket_ref: "bw-local",
        worktree: Ontic.TestTmp.dir!("bw-local"),
        profile: "work"
      )

    await_event(worker, {:session_started, _})

    assert caller(pm).session.domain == :personal
    assert caller(worker).session.domain == :work
    assert caller(worker).session.project_id == project.id
    assert Messages.session_domain(caller(worker).session) == :work
    assert {:ok, %{to: %{session: ^worker}}} = send_to(caller(pm), worker, "!hang")
    await_event(worker, {:turn_started, _})
    assert {:ok, %{to: %{session: ^pm}}} = Messages.reply(caller(worker), "Reply")
    # Named in full it is the same one, and another name is none it read.
    assert {:ok, %{to: %{session: ^pm}}} = Messages.reply(caller(worker), "Reply", pm)
    # No test links a machine of this name. One left by another test would answer for itself.
    assert {:error, why} = Messages.reply(caller(worker), "Reply", "unlinked/" <> pm)
    assert why =~ "No visible agent, thread, or session goes by unlinked/#{pm}."
    refute Repo.exists?(from h in Ontic.Holds.Hold, where: h.kind == :cross_domain)

    assert {:ok, %{to: %{agent: "Triage PM"}}} =
             send_to(caller(worker), s.pm.name, "Other project")
  end

  @tag spec: "ontic.domains.req.cross_domain_notice"
  test "a personal session moved into either work project keeps its launch domain", %{seeded: s} do
    {:ok, other} = Ontic.Projects.create(:owner, %{name: "Other", slug: "other", domain: :work})
    {:ok, thread} = Threads.create_standalone(%{agent: s.chief, title: "Notes"}, by: :owner)
    target = ToolsHelpers.session!(s.chief, thread_id: thread.id)
    sender = ToolsHelpers.session!(s.pm) |> Context.for_session()

    separate =
      ToolsHelpers.session!(s.pm, project_id: other.id, domain: :personal, profile: "personal")

    assert {:ok, %{to: _}} = send_to(sender, separate.id, "Separate work projects")
    assert crossings(sender) == 1

    for {project, n} <- [{s.triage, 2}, {other, 3}] do
      {:ok, _} = Threads.attach_project(Threads.get(thread.id), project)
      assert {:ok, %{to: _}} = send_to(sender, target.id, "Check")
      assert crossings(sender) == n
    end
  end

  # A message into the other domain leaves a line in the ledger.
  defp crossings(caller) do
    id = caller.session.id

    Repo.aggregate(
      from(c in Ontic.Ledger.Change,
        where: c.session_id == ^id and like(c.reason, "Cross-domain%")
      ),
      :count
    )
  end

  defp start_chat(agent) do
    id = start!(agent)
    await_event(id, {:session_started, _})
    allow_cross_domain(id)
  end

  # The chief of staff runs personal and the PM work, so these delivery
  # tests pre-allow the cross-domain notice the way Allow for this session
  # does; Ontic.Messages.CrossDomainTest covers the notice itself.
  defp allow_cross_domain(id) do
    for domain <- [:work, :personal], do: Rows.allow_cross_domain!(id, domain)
    id
  end

  defp seed_caller(agent) do
    caller = agent |> ToolsHelpers.session!() |> Context.for_session()
    allow_cross_domain(caller.session.id)
    caller
  end

  defp send_to(caller, id, text), do: Messages.send(caller, id, text, @via)

  defp prompts(log, id), do: Enum.filter(FakeHarness.prompts(log), &(&1["session"] == id))

  defp end_session(id, reason \\ :idle) do
    {_pid, ref} = monitor!(id)
    :ok = Runtime.end_session(id, reason)
    assert_receive {:DOWN, ^ref, :process, _, _}
    Repo.get!(Session, id)
  end

  @tag spec: "ontic.web.threads.req.remember"
  @tag spec: "ontic.runtime.session.req.agent_message_sender"
  test "an agent's message that starts with /remember arrives whole with its sender and keeps nothing",
       %{seeded: s, log: log} do
    receiver = start_chat(s.pm)
    sender = seed_caller(s.chief)
    text = "/remember is in my brief, so I build it."

    assert {:ok, _} = Tools.call(sender, "messages_send", %{"to" => receiver, "text" => text})
    await_event(receiver, {:turn_done, _})

    assert [%{"text" => arrived}] = prompts(log, receiver)
    assert arrived =~ text
    assert arrived =~ s.chief.name
    refute Repo.get_by(Ontic.Ontology.Fact, value_text: "is in my brief, so I build it.")
  end

  @tag spec: "ontic.tools.agent_messages"
  @tag spec: "ontic.runtime.session.req.agent_message_delivery"
  @tag spec: "ontic.runtime.session.req.agent_message_sender"
  test "a granted send wakes an idle recipient and records the sender, even for a fresh command",
       %{seeded: s, log: log} do
    receiver = start_chat(s.pm)
    sender = seed_caller(s.chief)
    id = sender.session.id

    assert {:ok,
            %{delivery: "started a turn", message_id: "msg-" <> _, to: %{session: ^receiver}}} =
             Tools.call(sender, "messages_send", %{"to" => receiver, "text" => "/compact"})

    await_event(receiver, {:turn_done, _})
    assert [%{"text" => "/compact"}] = prompts(log, receiver)

    assert %{by: :peer, sender_session_id: ^id, via: @via} =
             Repo.get_by!(Turn, session_id: receiver, seq: 1)

    assert %{by: :peer, sender_session_id: ^id, via: @via} =
             Repo.get_by!(Inbox.Row, session_id: receiver, by: :peer)

    say!(receiver, "owner", "What happened?")
    await_event(receiver, {:turn_done, _})

    assert %{sender_session_id: nil, via: nil} =
             Repo.get_by!(Turn, session_id: receiver, seq: 2)

    assert %{sender_session_id: nil, via: nil} =
             Repo.get_by!(Inbox.Row, session_id: receiver, by: :owner)

    :ok = Runtime.send_system(receiver, "Continue.", "recovery")
    await_event(receiver, {:turn_done, _})

    assert %{sender_session_id: nil, via: "recovery"} =
             Repo.get_by!(Inbox.Row, session_id: receiver, by: :system)

    assert %{sender_session_id: nil, via: "recovery"} =
             Repo.get_by!(Turn, session_id: receiver, seq: 3)
  end

  @tag spec: "ontic.runtime.session.req.agent_message_delivery"
  test "a running recipient takes the message at the next turn boundary", %{seeded: s, log: log} do
    receiver = start_chat(s.pm)
    say!(receiver, "busy", "!hang")
    await_event(receiver, {:turn_started, _})

    assert {:ok, %{delivery: "queued"}} = send_to(seed_caller(s.chief), receiver, "Next turn")
    assert [_] = prompts(log, receiver)
    assert [%{text: text}] = Inbox.waiting(receiver)
    assert String.ends_with?(text, "Next turn")

    :ok = Runtime.stop_turn(receiver)
    await_event(receiver, {:turn_done, _})
    await_event(receiver, {:turn_done, _})
    assert [_, %{"text" => text}] = prompts(log, receiver)
    assert String.ends_with?(text, "Next turn")
  end

  @tag spec: "ontic.runtime.session.req.agent_message_delivery"
  test "a slept chat resumes by id and runs the message on the new row", %{seeded: s, log: log} do
    old = s.pm |> start_chat() |> end_session()
    sender = seed_caller(s.chief)

    assert {:ok, %{delivery: "resumed", to: %{session: id}}} = send_to(sender, old.id, "Wake up")
    assert id != old.id
    assert eventually(fn -> match?([%{"text" => _}], prompts(log, id)) end)
    assert [%{"resume" => resume}] = Enum.filter(FakeHarness.starts(log), &(&1["session"] == id))
    assert resume == old.harness_session_id
    assert Repo.get_by!(Turn, session_id: id, seq: 1).sender_session_id == sender.session.id
  end

  @tag spec: "ontic.runtime.session.req.agent_message_delivery"
  test "an ended worker resumes by ticket and keeps its worktree", %{seeded: s, log: log} do
    ticket = "bw-resume"
    worktree = Ontic.TestTmp.dir!(ticket)
    id = start!(s.worker, kind: :worker, ticket_ref: ticket, worktree: worktree)
    await_event(id, {:session_started, _})
    old = end_session(id)

    assert {:ok, %{delivery: "resumed", to: %{session: resumed}}} =
             send_to(seed_caller(s.chief), ticket, "Continue the work")

    assert resumed != old.id

    assert %Session{ticket_ref: ^ticket, worktree: ^worktree, parent_session_id: ^id} =
             Repo.get!(Session, resumed)

    assert eventually(fn ->
             match?([%{"text" => _}], prompts(log, resumed))
           end)
  end

  @tag spec: "ontic.runtime.session.req.agent_message_delivery"
  test "a durable send while a session is down reaches the adapter once on recovery",
       %{seeded: s, log: log} do
    old =
      ToolsHelpers.session!(s.pm,
        status: :running,
        harness_session_id: "recovery-1",
        pointer: %{"id" => "recovery-1"}
      )

    sender = seed_caller(s.chief)
    assert {:ok, %{delivery: "queued", message_id: id}} = send_to(sender, old.id, "After restart")
    assert [%{message_id: ^id}] = Inbox.waiting(old.id)

    assert [{_, :resumed}] =
             Recovery.run(
               [old],
               fn row -> Runtime.start_session(row.agent_id, resume: row) end,
               []
             )

    assert eventually(fn -> length(prompts(log, old.id)) == 2 end)
    assert [%{"id" => ^id, "text" => text}] = Enum.filter(prompts(log, old.id), &(&1["id"] == id))
    assert String.ends_with?(text, "After restart")
    assert eventually(fn -> Inbox.waiting(old.id) == [] end)
  end

  @tag spec: "ontic.runtime.session.req.agent_message_delivery"
  @tag spec: "ontic.helpers.first_class"
  test "an ended helper resumes in its own row for a message, and a racing send finds it live",
       %{seeded: s, log: log} do
    pm = start!(s.pm)
    ctx = ToolsHelpers.ctx(Repo.get!(Session, pm))
    args = %{"brief" => "!reply Done.", "harness" => "claude"}
    {:ok, %{session_id: id}} = Tools.call(ctx, "helpers.ask", args)
    assert eventually(fn -> Runtime.whereis(id) == nil end, 5_000)
    assert %Session{status: :ended, end_reason: :finished} = Repo.get!(Session, id)
    sender = seed_caller(s.chief)

    results =
      1..2
      |> Task.async_stream(&send_to(sender, id, "!reply Follow-up #{&1}"), timeout: :infinity)
      |> Enum.map(fn {:ok, result} -> result end)

    # One send reopens it; the other finds it live, under the lock or after.
    assert Enum.all?(results, &match?({:ok, %{to: %{session: ^id}}}, &1))
    deliveries = for {:ok, %{delivery: delivery}} <- results, do: delivery
    assert "resumed" in deliveries
    assert deliveries -- ["resumed", "started a turn", "queued"] == []
    assert Repo.get!(Session, id).status != :ended

    assert eventually(fn ->
             texts = for %{"text" => text} <- prompts(log, id), do: text
             Enum.any?(texts, &(&1 =~ "Follow-up 1")) and Enum.any?(texts, &(&1 =~ "Follow-up 2"))
           end)

    assert [%Session{id: ^id}] =
             Repo.all(from h in Session, where: h.kind == :helper and h.parent_session_id == ^pm)
  end

  @tag spec: "ontic.runtime.session.req.agent_message_delivery"
  test "unaddressable names, self, and blank text explain what to change", %{seeded: s} do
    {:ok, _} = Agents.update(:owner, Agents.get("operator"), %{name: s.pm.name}, 1)
    sender = seed_caller(s.chief)

    for {to, text, reason} <- [
          {"worker", "a", "Worker is a template. Name the worker's ticket."},
          {"helper", "b", "Helper runs only inside a task. Name its session id."},
          {"project-manager", "a", "PM is a template. Name a project's PM instead."},
          {"TRIAGE PM", "c",
           "Several agents go by TRIAGE PM: triage-pm, operator. Name one by its slug."},
          {"Other PM", "d",
           "No visible agent, thread, or session goes by Other PM. Call status.threads to search visible threads, or ask Owner for the thread id if it lives in the other domain."},
          {sender.session.id, "e", "That is this session."},
          {"Other PM", "  \n", "text is required."}
        ] do
      assert {:error, ^reason} = send_to(sender, to, text)
    end
  end

  @tag spec: "ontic.tools.agent_messages"
  test "a project's lead goes by the project and by its title, and never by a guess",
       %{seeded: s} do
    plain = Agents.get(Threads.plain_slug())
    {:ok, lead} = Threads.create(s.triage, %{title: "Triage lead"}, by: :owner)
    lead = lead |> Ecto.Changeset.change(agent_id: plain.id) |> Repo.update!()

    {:ok, triage} =
      Ontic.Projects.update(:owner, s.triage, %{
        lead_agent_id: plain.id,
        lead_thread_id: lead.id
      })

    {:ok, home} =
      Ontic.Projects.create(:owner, %{name: "Garden", slug: "garden", domain: :personal})

    {:ok, _} = Ontic.Projects.update(:owner, home, %{lead_agent_id: s.pm.id})
    work = s.pm |> ToolsHelpers.session!() |> Context.for_session()

    for to <- [triage.slug, "triage LEAD"] do
      assert {:ok, %{to: %{session: id}}} = send_to(work, to, "!reply ok")
      assert Repo.get!(Session, id).thread_id == lead.id
    end

    # Work hears nothing of a personal project, whoever leads it, also beside a thread of its own.
    assert send_to(work, "garden", "Hello") == {:error, no_one("garden")}
    {:ok, thread} = Threads.create(s.triage, %{title: "Garden"}, by: :owner)
    assert {:ok, %{to: %{session: id}}} = send_to(work, "garden", "!reply ok")
    assert Repo.get!(Session, id).thread_id == thread.id

    {:ok, twin} = Threads.create(s.triage, %{title: "Triage lead"}, by: :owner)
    assert {:error, "Several go by Triage lead: " <> ids} = send_to(work, "Triage lead", "Hello")
    assert ids =~ lead.id and ids =~ twin.id
  end

  @tag spec: "ontic.tools.agent_messages"
  test "an open thread's title resolves among the threads the sender's domain sees",
       %{seeded: s} do
    {:ok, fix} = Threads.create(s.triage, %{title: "Fix login"}, by: :owner)
    {:ok, hi} = Threads.create_standalone(%{title: "Hi", agent: s.chief}, by: :owner)

    {:ok, _env} =
      Threads.create(s.triage, %{title: "Env notes", profile: "personal"}, by: :owner)

    {:ok, gone} = Threads.create(s.triage, %{title: "Gone"}, by: :owner)
    {:ok, _gone} = Threads.archive(gone)
    {:ok, _untitled} = Threads.create_standalone(%{agent: s.chief}, by: :owner)
    {:ok, one} = Threads.create(s.triage, %{title: "Twin"}, by: :owner)
    {:ok, two} = Threads.create(s.triage, %{title: "twin "}, by: :owner)

    # A work PM with no cross-domain allowance yet.
    work = s.pm |> ToolsHelpers.session!() |> Context.for_session()

    assert {:ok, %{to: %{session: id, agent: "Fix login"}}} =
             send_to(work, "  fix LOGIN ", "!reply ok")

    assert [%{agent: "Fix login"}] = Messages.sent(work.session.id)
    assert Repo.get!(Session, id).thread_id == fix.id

    # A personal thread's title, an archived one's and "New thread" all
    # answer as a title nothing bears.
    for to <- ["Hi", "Gone", "New thread", "Nobody here"] do
      assert send_to(work, to, "Hello") == {:error, no_one(to)}
    end

    # Its id reaches it, and so does the title of a work project's thread on a
    # personal profile.
    assert {:ok, %{to: _}} = send_to(work, hi.id, "Hello")
    assert {:ok, %{to: _}} = send_to(work, "Env notes", "Hello")
    refute Repo.exists?(Ontic.Holds.Hold)

    assert {:error, "Several threads are titled TWIN: " <> rest} = send_to(work, "TWIN", "Hi")
    assert rest =~ one.id and rest =~ two.id
    assert rest =~ "Pass a thread id from status.threads."

    # The chief of staff reads both domains, so Hi resolves for it.
    chief = seed_caller(s.chief)
    assert {:ok, %{to: %{session: id}}} = send_to(chief, "hi", "!reply ok")
    assert Repo.get!(Session, id).thread_id == hi.id
  end

  @tag spec: "ontic.tools.near_names"
  test "a name that nearly fits goes when only one fits, else the nearest are listed",
       %{seeded: s} do
    {:ok, fix} = Threads.create(s.triage, %{title: "Fix login on phones"}, by: :owner)
    {:ok, _} = Threads.create(s.triage, %{title: "Nightly report"}, by: :owner)
    {:ok, _} = Threads.create(s.triage, %{title: "Nightly import"}, by: :owner)
    {:ok, _} = Threads.create_standalone(%{title: "Garden plans", agent: s.chief}, by: :owner)
    work = s.pm |> ToolsHelpers.session!() |> Context.for_session()

    for to <- ["login fix", String.slice(fix.id, 0, 30)] do
      assert {:ok, %{to: %{session: id}, note: note}} = send_to(work, to, "!reply ok")
      assert Repo.get!(Session, id).thread_id == fix.id
      assert note == "No one goes by #{to}, so this went to Fix login on phones (#{fix.id})."
    end

    assert {:error, said} = send_to(work, "nightly", "Hello")
    assert said =~ "Nearest: " and said =~ "Nightly report (" and said =~ "Nightly import ("

    # A typing error is listed, never sent, and the other domain's names are not told.
    assert {:error, said} = send_to(work, "Nightly raport", "Hello")
    assert said =~ "Nightly report ("
    assert send_to(work, "Garden", "Hello") == {:error, no_one("Garden")}
    assert send_to(work, "Garden plan", "Hello") == {:error, no_one("Garden plan")}
  end

  @tag spec: "ontic.tools.reply_to_asker"
  test "a reply that names nobody goes to the one that wrote last", %{seeded: s} do
    first = ToolsHelpers.session!(Agents.get("operator"))
    last = ToolsHelpers.session!(s.pm)
    b = start_chat(s.chief)
    say!(b, "owner", "!hang")
    await_event(b, {:turn_started, _})

    :sys.replace_state(Runtime.whereis(b), fn state ->
      senders =
        for row <- [first, last],
            do: %{instance: nil, session_id: row.id, name: "Someone", via: @via}

      put_in(state.core.turn[:senders], senders)
    end)

    assert {:ok, %{to: %{session: id}, note: note}} = Messages.reply(caller(b), "Done.")
    assert id == last.id
    assert note =~ "Several agents wrote in this turn, so this went to the last one"
    assert {:ok, %{to: %{session: id}}} = Messages.reply(caller(b), "Done.", first.id)
    assert id == first.id
  end

  defp no_one(to),
    do:
      "No visible agent, thread, or session goes by #{to}. Call status.threads to search visible threads, or ask Owner for the thread id if it lives in the other domain."

  @tag spec: "ontic.runtime.session.req.agent_message_sender"
  @tag spec: "ontic.tools.agent_messages"
  test "reply reaches the current turn's sender, including after that sender slept",
       %{seeded: s, log: log} do
    a = start_chat(s.chief)
    b = start_chat(s.pm)

    say!(b, "owner", "!hang")
    await_event(b, {:turn_started, _})

    assert {:error, "This turn did not come from an agent. Use messages_send with a name."} =
             Tools.call(caller(b), "messages_reply", %{"text" => "Reply"})

    :ok = Runtime.stop_turn(b)
    await_event(b, {:turn_done, _})
    assert {:ok, %{delivery: "started a turn"}} = send_to(caller(a), b, "!hang")
    await_event(b, {:turn_started, _})

    assert %{turn: 2, current_turn: %{seq: 2, sender_session_id: ^a, via: @via}} = Runtime.info(b)

    assert {:ok, %{delivery: "started a turn", to: %{session: ^a}}} =
             Tools.call(caller(b), "messages_reply", %{"text" => "First reply"})

    await_event(a, {:turn_done, _})
    end_session(a)

    assert {:ok, %{delivery: "resumed", to: %{session: resumed}}} =
             Messages.reply(caller(b), "Second reply")

    assert resumed != a
    assert eventually(fn -> length(prompts(log, resumed)) == 1 end)
    assert [%{"text" => text}] = prompts(log, resumed)
    assert String.ends_with?(text, "Second reply")
    assert Repo.get_by!(Inbox.Row, session_id: resumed).via == "messages.reply"
  end

  @tag spec: "ontic.runtime.session.req.agent_message_order"
  @tag timeout: 120_000
  test "concurrent sends serialize through a single resume and keep each sender's delivery order",
       %{seeded: s, log: log} do
    old = s.pm |> start_chat() |> end_session()
    senders = [seed_caller(s.chief), seed_caller(Agents.get("operator"))]
    supervisor = start_supervised!(Task.Supervisor)

    tasks =
      for n <- 1..5, sender <- senders do
        Task.Supervisor.async_nolink(supervisor, fn ->
          receive do
            :send ->
              {:ok, answer} = send_to(sender, old.id, "Concurrent message #{n}")
              {sender.session.id, answer}
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :send))
    answers = Task.await_many(tasks, 90_000)
    assert [id] = Enum.uniq(for {_, answer} <- answers, do: answer.to.session)

    assert Enum.frequencies(for {_, answer} <- answers, do: answer.delivery) ==
             %{"resumed" => 1, "another session" => 9}

    assert eventually(fn -> length(prompts(log, id)) == 10 end, 15_000)
    ids = Enum.map(prompts(log, id), & &1["id"])

    for sender <- senders do
      own_ids =
        for {owner, answer} <- answers, owner == sender.session.id, do: answer.message_id

      assert Enum.filter(ids, &(&1 in own_ids)) == Enum.sort(own_ids)
    end

    assert [%{"resume" => resume}] = Enum.filter(FakeHarness.starts(log), &(&1["session"] == id))
    assert resume == old.harness_session_id
  end

  @tag spec: "ontic.attention.message_loop"
  test "the twenty-fifth delivery raises one item and the next two still reach their adapters",
       %{seeded: s, log: log} do
    a = start_chat(s.chief)
    b = start_chat(s.pm)
    [left, right] = Enum.sort([a, b])
    key = left <> ":" <> right

    for n <- 1..27 do
      {from, to} = if rem(n, 2) == 0, do: {b, a}, else: {a, b}
      assert {:ok, %{to: %{session: ^to}}} = send_to(caller(from), to, "Wake #{n}")
      await_event(to, {:turn_done, _})

      if n < 25 do
        assert [] = Pending.open_for(:message_loop, "pair", key)
      else
        assert [%{summary: summary, refs: refs, offers: []}] =
                 Pending.open_for(:message_loop, "pair", key)

        assert summary =~ "25 messages in 10 minutes between "
        assert summary =~ s.chief.name
        assert summary =~ s.pm.name
        assert refs == %{"pair" => key, "session_a" => left, "session_b" => right}
      end
    end

    assert length(prompts(log, a)) == 13
    assert length(prompts(log, b)) == 14
  end
end
