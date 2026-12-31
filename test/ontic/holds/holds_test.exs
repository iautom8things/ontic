defmodule Ontic.Holds.HoldsTest do
  # Tool holds and their decision path on fake-harness sessions: the one-time
  # allowance, the decision message through the inbox at the turn boundary,
  # a decision that starts a fresh session, the lifecycle (never expires,
  # decided once, only by the owner), and field_change holds from B1.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds

  alias Ontic.{Domains, FakeHarness, Holds, Ledger, Pending, Projects, Repo, Runtime}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Holds.Hold
  alias Ontic.Jobs.HoldDecided
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.Node
  alias Ontic.Runtime.{Gate, Inbox, Records, Recovery}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session

  @tmp "/Users/example/dev/home/other/tmp"

  defp worker!(s, ticket \\ "bw-9k1") do
    worktree = Ontic.TestTmp.dir!("wt-" <> ticket)

    {start!(s.worker, kind: :worker, ticket_ref: ticket, worktree: worktree, permission: :ask),
     worktree}
  end

  defp gate(id, command, cwd, tool_use_id \\ nil) do
    Gate.check(Rows.get(id), %{tool: "Bash", command: command, cwd: cwd, tool_use_id: tool_use_id})
  end

  defp held!(id, command, cwd) do
    assert {:hold, text} = gate(id, command, cwd)
    [_, ref] = Regex.run(~r/hold (h-\d+)\./, text)
    Holds.get(ref)
  end

  defp prompts(log, id),
    do: for(%{"session" => ^id} = p <- FakeHarness.prompts(log), do: p["text"])

  @tag spec: "ontic.domains.req.cross_domain_notice"
  test "ending either session withdraws only its pending messages", %{seeded: s} do
    sender = start!(s.chief)
    await_event(sender, {:session_started, _})

    worker =
      start!(s.worker,
        kind: :worker,
        project: s.triage,
        profile: "work",
        ticket_ref: "bw-held",
        worktree: Ontic.TestTmp.dir!("bw-held")
      )

    await_event(worker, {:session_started, _})
    from = Repo.get!(Session, sender)
    target = Repo.get!(Session, worker)
    %{ref: first} = Ontic.ToolsHelpers.held_message!(from, worker, "Review", target: target)
    %{ref: second} = Ontic.ToolsHelpers.held_message!(from, s.pm.name, "Wait")

    for {session, ref} <- [{worker, first}, {sender, second}] do
      hold = Holds.get(ref)
      assert [%{offers: [_ | _]} = item] = Pending.open_for(:hold, "hold_id", hold.id)
      {_, monitor} = monitor!(session)
      :ok = Runtime.end_session(session)
      assert_receive {:DOWN, ^monitor, :process, _, _}
      assert %{status: :withdrawn} = Holds.get(ref)
      assert Repo.reload!(item).offers == []
      assert Pending.open_for(:hold, "hold_id", hold.id) == []
      assert {:error, :decided} = Holds.approve(:owner, ref)
    end
  end

  @tag spec: "ontic.domains.req.cross_domain_notice"
  @tag fake_opts: [extra_profiles: ["alternate"]]
  test "cross-domain approval after restart wakes the saved profile and the original session can spend it",
       %{seeded: s, log: log} do
    session =
      Ontic.ToolsHelpers.session!(s.pm,
        turn: 0,
        status: :idle,
        profile: "alternate",
        harness_session_id: "saved",
        pointer: %{"id" => "saved"}
      )

    target = %{
      sender: s.pm.name,
      sender_domain: :work,
      to: s.chief.name,
      target: s.chief.name,
      target_domain: :personal,
      target_agent_id: s.chief.id,
      target_session_id: nil
    }

    [hold, sibling] =
      for text <- ["Review", "Wait"] do
        {:ok, hold} =
          Holds.open_cross_domain(
            session,
            Map.put(target, :digest, "d-" <> text),
            text,
            "thread.open"
          )

        hold
      end

    id = session.id
    assert [{^id, :live}] = Recovery.run([session], fn _ -> flunk("idle session woke") end)
    refute Runtime.whereis(id)

    assert {:ok, _} = Holds.approve(:owner, hold)
    assert Repo.reload!(session).status != :ended
    assert Repo.reload!(sibling).status == :pending
    assert eventually(fn -> prompts(log, session.id) != [] end)
    assert [notice] = prompts(log, session.id)
    assert notice =~ "Approved thread.open (#{hold.ref})"
    assert Ontic.Domains.Crossing.allowed?(session, :personal)

    assert Repo.all(from r in Inbox.Row, where: r.via == "hold decision", select: r.session_id) ==
             [session.id]
  end

  @tag spec: "ontic.runtime.floor.one_time_allowance"
  @tag spec: "ontic.runtime.floor.scenario.allowance_used_once"
  @tag spec: "ontic.runtime.floor.scenario.allowance_needs_same_cwd"
  test "an approved hold allows the same call once (whitespace aside) only from the same cwd", %{
    seeded: s
  } do
    {id, w} = worker!(s)
    Rows.update(id, &%{&1 | roots: [Gate.Normalize.resolve(w, "/")]})
    hold = held!(id, "rm -rf ../tmp", w)
    {:ok, _} = Holds.approve(:owner, hold)

    # Another cwd never consumes the allowance
    assert {:hold, _} = gate(id, "rm -rf ../tmp", Path.dirname(w) |> Path.dirname())
    assert Holds.get(hold.id).used_at == nil

    # Same cwd consumes it once, whitespace aside
    assert gate(id, "rm  -rf   ../tmp", w) == {:allow, nil}
    assert %Hold{status: :approved, used_at: %DateTime{}} = Holds.get(hold.id)

    assert {:hold, text} = gate(id, "rm -rf ../tmp", w)
    assert text =~ "hold h-#{hold.n + 2}."
  end

  @tag spec: "ontic.runtime.floor.hold_denies_at_once"
  @tag :capture_log
  test "a held call whose screen is cut short twice is denied, with no hold and its check recorded",
       %{seeded: s} do
    {id, w} = worker!(s)
    Ontic.ToolsHelpers.unfinished_secrets()

    assert {:deny, text} = gate(id, "rm -rf #{@tmp}", w, "toolu_unheld")
    assert text =~ "the secret screen did not finish, twice"
    assert text =~ "It did not run."
    assert count(Hold) == 0
    assert Rows.checked?(id, "toolu_unheld")
  end

  describe "the decision through the inbox" do
    @tag spec: "ontic.runtime.floor.decision_via_inbox"
    @tag spec: "ontic.runtime.floor.scenario.approval_at_turn_boundary"
    test "an approval arrives at the turn boundary and a denial carries the owner's note", %{
      seeded: s,
      log: log
    } do
      {id, w} = worker!(s)
      hold = held!(id, "rm -rf #{@tmp}", w)

      say!(id, "m-1", "!approval Bash\n!reply ok")
      await_event(id, {:approval_requested, _})

      {:ok, _} = Holds.approve(:owner, hold)

      assert [%{by: :system, text: text, delivered_at: nil}] = Inbox.waiting(id)
      assert text =~ "Hold #{hold.ref} approved. Run it now."
      assert text =~ "rm -rf #{@tmp}"
      assert length(prompts(log, id)) == 1

      :ok = Runtime.answer(id, "req-1", :allow)
      assert eventually(fn -> length(prompts(log, id)) == 2 end)

      [_first, second] = prompts(log, id)
      assert String.starts_with?(second, "[Ontic: hold decision]\n\n")
      assert second =~ "Hold #{hold.ref} approved. Run it now."
      assert gate(id, "rm -rf #{@tmp}", w) == {:allow, nil}
      assert {:hold, _} = gate(id, "rm -rf #{@tmp}", w)
      assert Inbox.waiting(id) == []
      assert [%{status: :settled}] = settled(hold)

      denied_hold = held!(id, "rm -rf #{@tmp}/deny", w)
      {:ok, denied} = Holds.deny(:owner, denied_hold, "Run the load test locally.")
      assert denied.status == :denied
      assert eventually(fn -> length(prompts(log, id)) == 3 end)

      assert List.last(prompts(log, id)) =~
               "Hold #{denied_hold.ref} denied: Run the load test locally."
    end

    @tag spec: "ontic.runtime.floor.decision_notice_kept"
    test "a stop right after the decision loses nothing, and the agent hears it once", %{
      seeded: s,
      log: log
    } do
      {id, w} = worker!(s)
      hold = held!(id, "rm -rf #{@tmp}", w)

      # The decision is saved, and Ontic stops while the notice waits for the session.
      :ok = :sys.suspend(Runtime.whereis(id))
      approval = Task.async(fn -> Holds.approve(:owner, hold) end)
      assert eventually(fn -> Repo.reload!(hold).status == :approved end)
      assert [job] = all_enqueued(worker: HoldDecided)
      Task.shutdown(approval, :brutal_kill)
      :ok = :sys.resume(Runtime.whereis(id))

      for _twice <- 1..2, do: assert(:ok = perform_job(HoldDecided, job.args))
      assert eventually(fn -> prompts(log, id) != [] end)
      assert eventually(fn -> Inbox.waiting(id) == [] end)
      assert [text] = prompts(log, id)
      assert text =~ "Hold #{hold.ref} approved. Run it now."

      # Without a stop, no job is left.
      Repo.delete_all(Oban.Job)
      {:ok, _} = Holds.deny(:owner, held!(id, "rm -rf #{@tmp}/b", w))
      assert all_enqueued(worker: HoldDecided) == []
    end

    @tag spec: "ontic.runtime.floor.decision_via_inbox"
    @tag spec: "ontic.runtime.floor.scenario.decision_starts_fresh_session"
    @tag fake_opts: [fake: [resumable: false]]
    test "a decision for an ended session starts one through start_session with the handoff",
         %{seeded: s, log: log} do
      {id, w} = worker!(s)
      hold = held!(id, "rm -rf #{@tmp}", w)

      {pid, ref} = monitor!(id)
      :ok = DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      Records.end_row!(Repo.get!(Session, id), :host_restarted, DateTime.utc_now())

      {:ok, _} = Holds.approve(:owner, hold)

      fresh = Runtime.lookup({:worker, "bw-9k1"})
      assert fresh && fresh != id
      assert %Session{ticket_ref: "bw-9k1", worktree: ^w} = Repo.get!(Session, fresh)
      assert eventually(fn -> prompts(log, fresh) != [] end)
      assert [text] = prompts(log, fresh)
      assert text =~ "<ontic-context"
      assert text =~ "Hold #{hold.ref} approved. Run it now."
      assert text =~ "rm -rf #{@tmp}"
    end
  end

  describe "the lifecycle" do
    @tag spec: "ontic.runtime.floor.hold_lifecycle"
    @tag spec: "ontic.runtime.floor.scenario.hold_outlives_card"
    test "a hold stays pending past an expired card, its session's end and a restart",
         %{seeded: s} do
      {id, w} = worker!(s)
      hold = held!(id, "rm -rf #{@tmp}", w)

      {:ok, _} =
        Ledger.transact({:system, :mcpd}, "The relay card expired", fn _change ->
          {:ok, hold |> Ecto.Changeset.change(card_state: :expired) |> Repo.update!()}
        end)

      :ok = Runtime.end_session(id)
      await_status(id, :ended)

      assert Repo.reload!(hold).status == :pending
      Recovery.boot(launcher: fn _ -> flunk("relaunched ended session") end)

      assert %Hold{status: :pending, used_at: nil, card_state: :expired} = Holds.get(hold.id)
      assert [%{status: :open}] = Pending.open_for(:hold, "hold_id", hold.id)
    end

    @tag spec: "ontic.runtime.floor.hold_lifecycle"
    @tag spec: "ontic.runtime.floor.scenario.decided_once_by_owner"
    test "a hold is decided once, and only by the owner", %{seeded: s} do
      {id, w} = worker!(s)
      h31 = held!(id, "rm -rf #{@tmp}", w)
      h32 = held!(id, "rm -rf #{@tmp}/b", w)
      {:ok, _} = Holds.approve(:owner, h31)
      changes = count(Change)

      assert {:error, :decided} = Holds.deny(:owner, h31, nil, via: :mcpd_inbox)
      assert {:error, :owner_only} = Holds.approve({:agent, s.chief.id, id, 4}, h32)

      assert Holds.get(h31.id).status == :approved
      assert Holds.get(h32.id).status == :pending
      assert count(Change) == changes
    end
  end

  @tag spec: "ontic.tools.owner_fields_held"
  test "field_change holds apply profile and project changes as the owner on approval and leave values on denial",
       %{seeded: s} do
    session = Ontic.ToolsHelpers.session!(s.chief)
    actor = {:agent, s.chief.id, session.id, 1}

    {:ok, {_, %{hold: hold}}} =
      Ledger.transact(actor, "Test profile field_change hold", fn _ ->
        {:ok,
         Domains.hold!(actor, %{
           target: "claude/scratch",
           payload: %{
             "table" => "profile_domains",
             "harness" => "claude",
             "profile" => "scratch",
             "to" => "personal"
           },
           summary: "Map claude/scratch to personal."
         })}
      end)

    assert Repo.get_by(ProfileDomain, harness: :claude, profile: "scratch") == nil

    {:ok, approved} = Holds.approve(:owner, hold)
    assert approved.status == :approved

    assert %ProfileDomain{domain: :personal} =
             Repo.get_by(ProfileDomain, harness: :claude, profile: "scratch")

    assert Pending.open_for(:hold, "hold_id", hold.id) == []
    change = Repo.one!(from c in Change, where: c.reason == ^"Approved #{hold.ref}")
    assert change.actor_kind == :owner

    {:ok, home} =
      Projects.create(:owner, %{name: "Home lab", slug: "home-lab", domain: :personal})

    {:ok, garden} =
      Projects.create(:owner, %{name: "Garden", slug: "garden", domain: :personal})

    {:ok, {_, %{hold: deny}}} =
      Ledger.transact(actor, "Test project field_change deny hold", fn _ ->
        {:ok,
         Domains.hold!(actor, %{
           project_id: home.id,
           target: home.slug,
           payload: %{"table" => "projects", "id" => home.id, "field" => "domain", "to" => "work"},
           summary: "Move Home lab to work."
         })}
      end)

    {:ok, _} = Holds.deny(:owner, deny, "Stays personal.")
    assert Repo.reload!(home).domain == :personal

    {:ok, {_, %{hold: approve}}} =
      Ledger.transact(actor, "Test project field_change approve hold", fn _ ->
        {:ok,
         Domains.hold!(actor, %{
           project_id: garden.id,
           target: garden.slug,
           payload: %{
             "table" => "projects",
             "id" => garden.id,
             "field" => "domain",
             "to" => "work"
           },
           summary: "Move Garden to work."
         })}
      end)

    {:ok, _} = Holds.approve(:owner, approve)
    garden = Repo.reload!(garden)
    assert garden.domain == :work
    assert Repo.get!(Node, garden.node_id).domain == :work
  end

  @tag spec: "ontic.runtime.floor.decision_via_inbox"
  test "ended-session hold delivery enqueues Holds.Notify on drain refusal and Notify relaunches preserving harness, profile, and model",
       %{seeded: s} do
    worktree = Ontic.TestTmp.dir!("codex-hold-notify")

    {:ok, worker_id} =
      Runtime.start_session(s.worker,
        kind: :worker,
        ticket_ref: "bw-codex-hold",
        worktree: worktree,
        harness: :codex,
        profile: "team",
        model: "gpt-6.3-astra",
        permission: :ask
      )

    assert eventually(fn -> Repo.get!(Session, worker_id).harness_session_id != nil end, 5_000)
    hold = held!(worker_id, "rm -rf #{@tmp}", worktree)
    :ok = Runtime.end_session(worker_id, :idle)
    assert eventually(fn -> Repo.get!(Session, worker_id).status == :ended end, 5_000)

    drain_file = Ontic.Ops.Quiet.drain_file()
    File.mkdir_p!(Path.dirname(drain_file))
    File.write!(drain_file, "draining")
    on_exit(fn -> File.rm(drain_file) end)

    assert {:ok, _} = Holds.approve(:owner, hold)
    assert Inbox.waiting(worker_id) == []

    assert [%{worker: "Ontic.Holds.Notify", args: %{"session_id" => ^worker_id}}] =
             Repo.all(from j in Oban.Job, where: j.worker == "Ontic.Holds.Notify")

    File.rm!(drain_file)

    assert :ok =
             Ontic.Holds.Notify.attempt(
               worker_id,
               "Hold #{hold.ref} approved.",
               "hold decision",
               "hold-decision:codex-99"
             )

    assert replacement_id = Runtime.lookup({:worker, "bw-codex-hold"})
    replacement = Repo.get!(Session, replacement_id)
    assert replacement.harness == :codex
    assert replacement.profile == "team"
    assert replacement.model == "gpt-6.3-astra"
  end

  defp settled(hold) do
    Repo.all(
      from i in Pending.Item,
        where: i.kind == :hold and fragment("?->>'hold_id' = ?", i.refs, ^hold.id)
    )
  end
end
