defmodule Ontic.Ontology.ImpactTest do
  use Ontic.RuntimeCase, async: true
  @moduletag :ontology
  @moduletag :tmp_dir

  alias Ontic.{FakeHarness, Ontology, Repo, Runtime}
  alias Ontic.Ontology.{Impact, RuntimeBinding}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Watches.Deliver
  alias Ontic.Workers.Preflight

  defp decide(project, value) do
    {:ok, %{fact: fact}} =
      Ontology.capture_agreement(:owner, project, Ecto.UUID.generate(), value, %{})

    fact
  end

  defp worker(s, dir, profile) do
    ticket = "impact-#{System.unique_integer([:positive])}"

    start!(s.worker,
      kind: :worker,
      ticket_ref: ticket,
      project: s.triage,
      worktree: dir,
      harness: :claude,
      profile: profile,
      model: "sonnet"
    )
  end

  @tag spec: "ontic.ontology.req.runtime_impact"
  test "only a newly denied worker gets one correction after the current turn", %{
    seeded: s,
    tmp_dir: dir,
    log: log
  } do
    Ontic.TestEnv.put(:change_listener, self())
    id = worker(s, dir, "work")
    other_dir = Path.join(dir, "other")
    File.mkdir_p!(other_dir)
    other = worker(s, other_dir, "personal")
    chat = start!(s.pm)
    say!(id, "busy", "!hang")
    await_event(id, {:turn_started, _})
    old = decide(s.triage, "We discussed deny profile claude/work")
    assert [] == Inbox.waiting(id)

    assert {:ok, %{fact: rule}} =
             Ontology.revise_agreement(:owner, old, "deny profile claude/work")

    assert [row] = Inbox.waiting(id)
    assert row.text =~ "prohibits this profile"
    assert [] == Inbox.waiting(other)
    assert [] == Inbox.waiting(chat)
    binding = RuntimeBinding.get!(:worker, id)
    assert binding.blocked and Map.has_key?(binding.revisions, rule.ref)
    decide(s.triage, "deny model claude/sonnet")
    assert [^row] = Inbox.waiting(id)
    assert [_] = Inbox.waiting(other)
    row_id = row.id
    assert_received {:policy_correction, ^id, ^row_id} = notice
    Ontic.Ledger.Listener.handle_info(notice, %{})
    Ontic.Ledger.Listener.handle_info(notice, %{})
    assert [%{"id" => "busy"}] = FakeHarness.prompts(log)
    :ok = Runtime.stop_turn(id)
    assert eventually(fn -> length(FakeHarness.prompts(log)) == 2 end)
    assert Enum.map(FakeHarness.prompts(log), & &1["id"]) == ["busy", row.message_id]
    assert [] == Inbox.waiting(id)
  end

  @tag spec: "ontic.ontology.req.runtime_impact"
  test "restored access skips even an already queued stop", %{seeded: s, tmp_dir: dir, log: log} do
    id = worker(s, dir, "work")
    say!(id, "busy", "!hang")
    await_status(id, :running)
    rule = decide(s.triage, "deny profile claude/work")
    [row] = Inbox.waiting(id)
    Impact.dispatch()
    :sys.get_state(Runtime.whereis(id))
    assert {:ok, _} = Ontology.revise_agreement(:owner, rule, :retire)
    :ok = Runtime.stop_turn(id)

    assert eventually(fn ->
             Repo.get!(Inbox.Row, row.id).attachments["skipped"] == "access_restored"
           end)

    say!(id, "next", "!reply ok")
    assert eventually(fn -> length(FakeHarness.prompts(log)) == 2 end)
    assert Enum.map(FakeHarness.prompts(log), & &1["id"]) == ["busy", "next"]
  end

  @tag spec: "ontic.ontology.req.runtime_impact"
  test "revoking sharing stops only the Work worker and refuses a stale project", %{
    seeded: s,
    tmp_dir: dir
  } do
    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: Ecto.UUID.generate(), domain: :personal})

    {:ok, shared} = Ontic.Projects.update(:owner, project, %{allow_work_profiles: true})
    s = %{s | triage: shared}
    id = worker(s, dir, "work")
    other_dir = Path.join(dir, "personal")
    File.mkdir_p!(other_dir)
    other = worker(s, other_dir, "personal")
    {:ok, _} = Ontic.Projects.update(:owner, shared, %{allow_work_profiles: false})
    assert [_] = Inbox.waiting(id)
    assert [] == Inbox.waiting(other)
    assert RuntimeBinding.get!(:worker, id).blocked
    refute RuntimeBinding.get!(:worker, other).blocked

    assert {:error, {:refused, _}} =
             Runtime.start_session(s.worker,
               kind: :worker,
               ticket_ref: Ecto.UUID.generate(),
               worktree: dir,
               project: shared,
               harness: :claude,
               profile: "work"
             )
  end

  @tag spec: "ontic.ontology.req.runtime_impact"
  test "an agent path rule needs owner confirmation", %{seeded: s, tmp_dir: dir} do
    session = Repo.get!(Session, worker(s, dir, "work"))

    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: "decision",
        name: Ecto.UUID.generate(),
        project_id: s.triage.id
      })

    actor = {:agent, session.agent_id, session.id, 1}
    {before, []} = Preflight.check(session, ["lib/file"])

    assert {:ok, %{fact: note}} =
             Ontology.assert(actor, %{
               subject_id: node.id,
               predicate: "note",
               value: "Review",
               qualifiers: %{"applies_to" => "protect:lib"}
             })

    assert {^before, []} = Preflight.check(session, ["lib/file"])

    {:ok, %{fact: legacy}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "Legacy",
        qualifiers: %{"applies_to" => "protect:legacy"}
      })

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Restore legacy review state", fn _ ->
        Repo.update(Ecto.Changeset.change(legacy, review: :unreviewed))
      end)

    assert {_, [legacy_ref]} = Preflight.check(session, ["legacy/file", "lib/file"])
    assert legacy_ref == legacy.ref
    assert {:ok, _} = Ontology.confirm(:owner, note.id)
    assert {_, [ref]} = Preflight.check(session, ["lib/file"])
    assert ref == note.ref
  end

  @tag fake_opts: [extra_profiles: ["impact-remap"]]
  @tag spec: "ontic.domains.req.profile_domains"
  @tag spec: "ontic.ontology.req.runtime_impact"
  test "remapping an account corrects a worker that loses access", %{seeded: s, tmp_dir: dir} do
    name = "impact-remap"
    {:ok, project} = Ontic.Projects.create(:owner, %{name: name, domain: :personal})
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, name}, :personal)
    id = worker(%{s | triage: project}, dir, name)
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, name}, :work)
    assert [row] = Inbox.waiting(id)
    assert row.text =~ "account mapping"
    assert RuntimeBinding.get!(:worker, id).blocked
    assert {:error, {:refused, _}} = Impact.session(id)
  end

  @tag spec: "ontic.runtime.session.req.inbox_survives_restart"
  @tag spec: "ontic.ontology.req.runtime_impact"
  test "pending routines and watches recheck a live recipient when its turn starts", %{
    seeded: s,
    tmp_dir: dir,
    log: log
  } do
    id = worker(s, dir, "work")
    session = Repo.get!(Session, id)
    target = {:worker, session.ticket_ref}
    say!(id, "busy", "!hang")
    await_status(id, :running)
    schedule = %{via: "schedules", name: "check", trigger: :manual}
    watch = %{via: "watches", session_id: id, watch_domain: :work, watch_kind: :timer}

    deliveries = [schedule, watch, %{via: "pr.watch", session_id: id, watch_domain: :work}]

    for from <- deliveries do
      assert :ok = Deliver.to_target(target, "run", from, from.via)

      assert RuntimeBinding.get!(from.via, from.via).project_id ==
               s.triage.id
    end

    assert :ok = Deliver.to_session(id, "/clear", schedule, "slash")

    assert %RuntimeBinding{id: binding_id, blocked: false} =
             RuntimeBinding.get!("schedules", "command-system:slash")

    refute Repo.get_by(RuntimeBinding, operation: "schedules", operation_id: "slash")

    rule = decide(s.triage, "deny model claude/sonnet")

    for from <- deliveries do
      assert {:error, {:refused, _}} =
               Deliver.to_session(id, "again", from, "later-" <> from.via)
    end

    :ok = Runtime.stop_turn(id)

    assert eventually(fn ->
             Enum.all?(deliveries, fn from ->
               Repo.get_by!(Inbox.Row, session_id: id, message_id: from.via).attachments[
                 "skipped"
               ] == "agreement_changed"
             end)
           end)

    for from <- deliveries do
      binding = RuntimeBinding.get!(from.via, from.via)
      assert binding.blocked
      assert Map.has_key?(binding.revisions, rule.ref)
    end

    assert eventually(fn -> RuntimeBinding.get!("schedules", "command-system:slash").blocked end)
    assert RuntimeBinding.get!("schedules", "command-system:slash").id == binding_id
    assert [%{"id" => "busy"}] = FakeHarness.prompts(log)
  end
end
