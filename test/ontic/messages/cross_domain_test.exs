defmodule Ontic.Messages.CrossDomainTest do
  # The chief of staff runs on Claude personal and the Triage PM on Claude
  # work, so a message between them crosses domains; the Operator runs
  # personal beside the chief.
  use Ontic.RuntimeCase, async: true

  @moduletag :domains

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, FakeHarness, Holds, Messages, Pending, Repo, ToolsHelpers}
  alias Ontic.Holds.Hold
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

    snapshot =
      ToolsHelpers.held_message!(sender.session, target.id, "Rotated delivery", target: target)

    Ontic.Runtime.Records.end_row!(target, :finished, DateTime.utc_now())
    replacement = start_chat(s.pm)

    assert {:ok, %{to: %{session: ^replacement}}} = Messages.deliver_approved(snapshot)
    assert eventually(fn -> received?(log, replacement, "Rotated delivery") end)

    bad = put_in(snapshot.payload["target_domain"], "personal")
    assert {:error, "The recipient changed domains." <> _} = Messages.deliver_approved(bad)
  end

  @tag spec: "ontic.runtime.session.req.agent_message_delivery"
  @tag fake_opts: [extra_profiles: ["resume-remap"]]
  test "a personal sender's message resumes an ended chat on its remapped work profile", %{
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

    assert {:ok, %{delivery: "resumed"}} = Messages.send(sender, old.id, "Go on", @via)
    assert eventually(fn -> received?(log, Ontic.Sessions.live_id(s.pm), "Go on") end)
    assert holds_from(sender.session.id) == []

    assert [%{"resume" => "prior"}] = FakeHarness.starts(log)
    assert Repo.get!(Session, Ontic.Sessions.live_id(s.pm)).domain == :work
    assert Repo.get!(Session, old.id).domain == :personal
  end

  @tag spec: "ontic.runtime.session.req.agent_message_sender"
  test "a reply to a work session does not disclose the personal sender's title", %{
    seeded: s,
    log: log
  } do
    pm = start_chat(s.pm)

    {:ok, home} =
      Ontic.Threads.create_standalone(%{agent: s.chief, title: "Home notes"}, by: :owner)

    chief = start!(s.chief, thread_id: home.id)
    await_event(chief, {:session_started, _})
    assert {:ok, %{to: _}} = Messages.send(caller(pm), chief, "!hang", @via)
    await_event(chief, {:turn_started, _})
    assert {:ok, %{to: _}} = Messages.reply(caller(chief), "Here it is")
    await_event(pm, {:turn_done, _})
    assert [%{"text" => text}] = prompts(log, pm)
    assert text =~ "[Ontic: Chief of staff, session "
    refute text =~ home.title
  end

  @tag spec: "ontic.runtime.session.req.agent_message_sender"
  test "the answer to a work session names no personal thread, unopened or live", %{seeded: s} do
    {:ok, home} =
      Ontic.Threads.create_standalone(%{agent: s.chief, title: "Home notes"}, by: :owner)

    sender = seed_caller(s.pm)
    assert Context.work?(sender)
    assert Ontic.Threads.domain(home) == :personal

    for text <- ["First", "Second"] do
      assert {:ok, answer} =
               Ontic.Tools.call(sender, "messages_send", %{"to" => home.id, "text" => text})

      assert answer.to.agent == "Chief of staff"
      refute inspect(answer) =~ "Home notes"
    end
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

    hold =
      ToolsHelpers.held_message!(sender, home.id, "First",
        sender: "Work notes",
        name: "Chief of staff",
        owner_name: home.title
      )

    ref = hold.ref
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
    receiver = start_chat(Agents.get("operator"))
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
  test "a message an older build held stays with the owner, and Deny notifies the sender",
       %{seeded: s, log: log} do
    ended = ToolsHelpers.session!(s.pm, status: :ended, end_reason: :idle, turn: 0)
    sender = start_chat(s.chief)

    hold =
      ToolsHelpers.held_message!(Repo.get!(Session, sender), ended.id, "Check the queue.",
        name: "Triage PM"
      )

    ref = hold.ref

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
  test "a message into the other domain goes at once, both ways, and leaves a line in the ledger",
       %{seeded: s, log: log} do
    pm = start_chat(s.pm)
    chief = start_chat(s.chief)

    for {from, to} <- [{chief, pm}, {pm, chief}] do
      assert {:ok, %{message_id: "msg-" <> _, to: %{session: ^to}}} =
               Messages.send(caller(from), to, "To #{to}", @via)

      assert eventually(fn -> received?(log, to, "To #{to}") end)
      assert holds_from(from) == []

      assert Repo.exists?(
               from c in Ontic.Ledger.Change,
                 where: c.session_id == ^from and like(c.reason, "Cross-domain messages.send%")
             )
    end
  end
end
