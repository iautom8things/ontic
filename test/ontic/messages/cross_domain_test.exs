defmodule Ontic.Messages.CrossDomainTest do
  # The chief of staff runs on Claude personal and the Triage PM on Claude
  # work, so a message between them crosses domains; Diagnose runs
  # personal beside the chief.
  use Ontic.RuntimeCase, async: true

  @moduletag :domains

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, FakeHarness, Holds, Messages, Pending, Repo, ToolsHelpers}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context

  @via "messages.send"

  defp start_chat(agent) do
    id = start!(agent)
    await_event(id, {:session_started, _})
    id
  end

  defp seed_caller(agent), do: agent |> ToolsHelpers.session!() |> Context.for_session()
  defp caller(id), do: Session |> Repo.get!(id) |> Context.for_session()
  defp prompts(log, id), do: Enum.filter(FakeHarness.prompts(log), &(&1["session"] == id))

  defp peer_rows(id),
    do: Repo.aggregate(from(r in Inbox.Row, where: r.session_id == ^id and r.by == :peer), :count)

  defp holds_from(session_id),
    do: Repo.all(from h in Hold, where: h.session_id == ^session_id, order_by: [asc: h.n])

  defp received?(log, id, text),
    do: Enum.any?(prompts(log, id), &String.ends_with?(&1["text"], text))

  @tag spec: "ontic.domains.req.cross_domain_notice"
  test "delivery after approval resolves a rotated replacement session in the same agent and domain, while refusing domain changes",
       %{seeded: s, log: log} do
    target = ToolsHelpers.session!(s.pm)
    sender = seed_caller(s.chief)
    assert {:ok, %{hold: ref}} = Messages.send(sender, target.id, "Rotated delivery", @via)
    snapshot = Holds.get(ref)
    Ontic.Runtime.Records.end_row!(target, :finished, DateTime.utc_now())
    replacement = start_chat(s.pm)

    assert {:ok, %{to: %{session: ^replacement}}} = Messages.deliver_approved(snapshot)
    assert eventually(fn -> received?(log, replacement, "Rotated delivery") end)

    bad = put_in(snapshot.payload["target_domain"], "personal")
    assert {:error, "The recipient changed domains." <> _} = Messages.deliver_approved(bad)
  end

  @tag spec: "ontic.runtime.session.req.agent_message_delivery"
  @tag fake_opts: [extra_profiles: ["resume-remap"]]
  test "a personal sender waits before an ended chat resumes on a remapped work profile", %{
    seeded: s,
    log: log
  } do
    profile = {:claude, "resume-remap"}
    assert {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :personal)

    old =
      ToolsHelpers.session!(s.pm,
        domain: :personal,
        profile: "resume-remap",
        status: :ended,
        end_reason: :idle,
        turn: 0,
        harness_session_id: "prior",
        pointer: %{"id" => "prior"}
      )

    assert {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :work)
    sender = seed_caller(s.chief)

    assert {:ok, %{delivery: "waiting for Owner", hold: ref}} =
             Messages.send(sender, old.id, "Resume after approval", @via)

    assert FakeHarness.starts(log) == []
    assert is_nil(Ontic.Sessions.live_id(s.pm))
    assert Holds.get(ref).payload["target_domain"] == "work"
    assert {:ok, _} = Holds.approve(:owner, ref, scope: :once)

    assert eventually(fn ->
             received?(log, Ontic.Sessions.live_id(s.pm), "Resume after approval")
           end)

    assert [%{"resume" => "prior"}] = FakeHarness.starts(log)
    assert Repo.get!(Session, Ontic.Sessions.live_id(s.pm)).domain == :work
    assert Repo.get!(Session, old.id).domain == :personal
  end

  @tag spec: "ontic.runtime.session.req.agent_message_sender"
  test "approving a reply to a work session does not disclose the personal sender title", %{
    seeded: s,
    log: log
  } do
    pm = start_chat(s.pm)

    {:ok, home} =
      Ontic.Threads.create_standalone(%{agent: s.chief, title: "Home notes"}, by: :owner)

    chief = start!(s.chief, thread_id: home.id)
    await_event(chief, {:session_started, _})
    assert {:ok, %{hold: first}} = Messages.send(caller(pm), chief, "!hang", @via)
    assert {:ok, _} = Holds.approve(:owner, first, scope: :once)
    await_event(chief, {:turn_started, _})
    assert {:ok, %{hold: reply}} = Messages.reply(caller(chief), "Here it is")
    assert {:ok, _} = Holds.approve(:owner, reply, scope: :once)
    await_event(pm, {:turn_done, _})
    assert [%{"text" => text}] = prompts(log, pm)
    assert text =~ "[Ontic: Chief of staff, session "
    refute text =~ home.title
  end

  @tag spec: "ontic.runtime.session.req.agent_message_sender"
  test "holds name the sending thread and both unopened and live target threads", %{
    seeded: s,
    log: log
  } do
    {:ok, work} = Ontic.Threads.create(s.triage, %{title: "Work notes"}, by: :owner)

    {:ok, home} =
      Ontic.Threads.create_standalone(%{agent: s.chief, title: "Home notes"}, by: :owner)

    sid = start!(s.pm, thread_id: work.id)
    await_event(sid, {:session_started, _})
    sender = caller(sid)
    assert Context.work?(sender)
    assert Ontic.Threads.domain(home) == :personal

    assert {:ok, %{hold: ref, message: waiting}} =
             Ontic.Tools.call(sender, "messages_send", %{"to" => home.id, "text" => "First"})

    assert Holds.cross_domain_question(Holds.get(ref)) == "Work notes wants to message Home notes"
    assert waiting =~ "Work notes to Chief of staff"
    refute waiting =~ "Home notes"
    assert {:ok, _} = Holds.deny(:owner, ref, nil)

    assert eventually(fn ->
             received?(
               log,
               sid,
               "Owner denied your message to Chief of staff (hold #{ref}), so it was not delivered."
             )
           end)

    id = start!(s.chief, thread_id: home.id)
    await_event(id, {:session_started, _})
    assert {:ok, %{hold: ref, message: waiting}} = Messages.send(sender, id, "Second", @via)
    assert Holds.cross_domain_question(Holds.get(ref)) == "Work notes wants to message Home notes"
    refute waiting =~ "Home notes"
    assert {:ok, _} = Holds.approve(:owner, ref, scope: :session)
    assert {:ok, %{to: %{agent: "Chief of staff"}}} = Messages.send(sender, id, "Third", @via)
  end

  @tag spec: "ontic.runtime.session.req.agent_message_sender"
  test "a work handoff and pending summary omit the personal title that the owner card keeps", %{
    seeded: s
  } do
    {:ok, work} = Ontic.Threads.create(s.triage, %{title: "Work notes"}, by: :owner)

    {:ok, home} =
      Ontic.Threads.create_standalone(%{agent: s.chief, title: "Home notes"}, by: :owner)

    {hsid, pointer} =
      Ontic.ClaudeTranscript.write!([
        Ontic.ClaudeTranscript.prompt("Check queue", "2026-12-12T11:00:00Z")
      ])

    sender =
      ToolsHelpers.session!(s.pm, thread_id: work.id, pointer: pointer, harness_session_id: hsid)

    assert {:ok, %{hold: ref}} = Messages.send(caller(sender.id), home.id, "First", @via)
    hold = Holds.get(ref)
    assert hold.payload["target"] == "Chief of staff"
    assert hold.payload["owner_target"] == home.title
    assert Holds.cross_domain_question(hold) =~ home.title
    assert [%{summary: summary}] = Pending.open_for(:hold, "hold_id", hold.id)
    refute summary =~ home.title

    previous =
      Repo.update!(Ecto.Changeset.change(sender, status: :ended, end_reason: :harness_switched))

    block =
      Ontic.Context.block(s.pm, s.triage, DateTime.utc_now(), previous: previous, domain: :work)

    assert block =~ "cross_domain hold #{ref} on Work notes to Chief of staff"
    refute block =~ home.title
  end

  @tag spec: "ontic.domains.req.cross_domain_notice"
  test "same-domain messages (including across personal projects) deliver directly with no hold",
       %{seeded: s, log: log} do
    receiver = start_chat(Agents.get("diagnose"))
    sender = seed_caller(s.chief)

    assert {:ok, %{delivery: "started a turn", message_id: "msg-" <> _}} =
             Messages.send(sender, receiver, "Look at the poller.", @via)

    assert eventually(fn -> received?(log, receiver, "Look at the poller.") end)
    assert holds_from(sender.session.id) == []

    %{agent: env_agent} = env_pm!()
    env_receiver = start_chat(env_agent)

    assert {:ok, %{to: %{session: ^env_receiver}}} =
             Messages.send(sender, env_agent.slug, "Personal check-in", @via)

    assert holds_from(sender.session.id) == []
    assert eventually(fn -> received?(log, env_receiver, "Personal check-in") end)
  end

  @tag spec: "ontic.domains.req.cross_domain_notice"
  test "a cross-domain message waits for the owner without waking target, and Deny notifies sender",
       %{seeded: s, log: log} do
    ended = ToolsHelpers.session!(s.pm, status: :ended, end_reason: :idle, turn: 0)
    sender = start_chat(s.chief)

    assert {:ok, %{delivery: "waiting for Owner", hold: ref, message: message}} =
             Messages.send(caller(sender), ended.id, "Check the queue.", @via)

    assert message =~
             "Cross-domain message from Chief of staff to Triage PM is waiting for Owner's sign-off."

    assert %Hold{kind: :cross_domain, status: :pending, target: "Chief of staff to Triage PM"} =
             hold = Holds.get(ref)

    assert [%{summary: "Chief of staff wants to message Triage PM", offers: offers}] =
             Pending.open_for(:hold, "hold_id", hold.id)

    assert offers == ~w(allow_once allow_session deny)
    assert Repo.get!(Session, ended.id).status == :ended
    assert peer_rows(ended.id) == 0

    assert {:ok, %Hold{status: :denied}} = Holds.deny(:owner, ref, "Keep them apart")

    assert eventually(fn ->
             received?(
               log,
               sender,
               "Owner denied your message to Triage PM (hold #{ref}), so it was not delivered: Keep them apart."
             )
           end)

    assert peer_rows(ended.id) == 0
    assert Pending.open_for(:hold, "hold_id", hold.id) == []
    assert {:error, :decided} = Holds.approve(:owner, ref, scope: :once)
  end

  @tag spec: "ontic.domains.req.cross_domain_notice"
  @tag spec: "ontic.runtime.session.req.cross_domain_allowance"
  test "Allow once delivers now and the next message asks again; Allow for this session silences the rest",
       %{seeded: s, log: log} do
    receiver = start_chat(s.pm)
    sender = seed_caller(s.chief)
    send = &Messages.send(sender, receiver, &1, @via)

    assert {:ok, %{hold: first}} = send.("One")
    assert peer_rows(receiver) == 0
    assert prompts(log, receiver) == []

    assert {:ok, %Hold{status: :approved, result: "Allowed once."}} =
             Holds.approve(:owner, first, scope: :once)

    assert eventually(fn -> received?(log, receiver, "One") end)
    assert peer_rows(receiver) == 1
    refute Rows.cross_domain_allowed?(sender.session.id, :work)

    assert {:ok, %{delivery: "waiting for Owner", hold: second}} = send.("Two")
    assert second != first

    assert {:ok, %Hold{status: :approved, result: "Allowed for this session."}} =
             Holds.approve(:owner, second, scope: :session)

    assert eventually(fn -> received?(log, receiver, "Two") end)
    assert Rows.cross_domain_allowed?(sender.session.id, :work)

    assert {:ok, %{message_id: "msg-" <> _, to: %{session: ^receiver}}} = send.("Three")
    assert eventually(fn -> received?(log, receiver, "Three") end)
    assert length(holds_from(sender.session.id)) == 2

    refute Rows.cross_domain_allowed?(sender.session.id, :personal)
    :ok = Rows.close(sender.session.id)
    refute Rows.cross_domain_allowed?(sender.session.id, :work)
  end

  @tag spec: "ontic.domains.req.cross_domain_notice"
  test "shared work-profile sessions exchange messages without per-message digest walls, while cross-domain honors autonomy.cross_domain",
       %{seeded: s} do
    %{project: home, agent: agent} = env_pm!()
    {:ok, _} = Ontic.Projects.update(:owner, home, %{allow_work_profiles: true})

    receiver = start!(agent, profile: "work")
    await_event(receiver, {:session_started, _})
    work = seed_caller(s.pm)

    assert {:ok, %{to: %{session: ^receiver}}} = Messages.send(work, receiver, "Work peer", @via)
    assert peer_rows(receiver) == 1

    # Actual cross-domain (personal -> work) holds without autonomy.cross_domain
    personal = seed_caller(s.chief)
    assert {:ok, %{hold: ref}} = Messages.send(personal, receiver, "Cross domain", @via)
    assert {:ok, _} = Holds.approve(:owner, ref, scope: :session)
    assert peer_rows(receiver) == 2

    # Granting cross_domain autonomy delivers directly with no hold
    {:ok, %{agent: fresh_chief}} =
      Ontic.Agents.create(:owner, %{
        name: "Cross Chief #{System.unique_integer([:positive])}",
        slug: "cross-chief-#{System.unique_integer([:positive])}",
        kind: :chat,
        harness: :claude,
        model: "claude-sonnet-4-6",
        profile: "personal",
        permission: :ask,
        autonomy: %{"cross_domain" => true}
      })

    fresh_personal = seed_caller(fresh_chief)

    assert {:ok, %{to: %{session: ^receiver}}} =
             Messages.send(fresh_personal, receiver, "Autonomous cross", @via)

    assert peer_rows(receiver) == 3
  end
end
