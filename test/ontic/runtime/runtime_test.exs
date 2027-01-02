defmodule Ontic.Runtime.RuntimeTest do
  # start_session/2 and live sessions on the fake harness under erlexec:
  # launch order, registry keys, messages, Stop and Send now, records,
  # end cleanup, crash isolation and the context block on the first prompt.
  use Ontic.RuntimeCase, async: true, group: :logins

  @moduletag :runtime

  import ExUnit.CaptureLog

  alias Ontic.{Agents, FakeHarness, Repo, Runtime}
  alias Ontic.Runtime.{Asks, Inbox, Recovery, Records}
  alias Ontic.Sessions.{McpToken, Session, Turn}

  @off "Claude work is disabled. Enable it in Settings → Profiles and models."

  defp counts, do: {count(Session), count(McpToken)}

  defp statuses(id, acc \\ []) do
    receive do
      {:session, ^id, {:status, :ended}} -> Enum.reverse([:ended | acc])
      {:session, ^id, {:status, status}} -> statuses(id, [status | acc])
    after
      5_000 -> Enum.reverse(acc)
    end
  end

  describe "launch_order" do
    @tag spec: "ontic.runtime.session.req.launch_order"
    @tag spec: "ontic.runtime.session.scenario.start_writes_one_of_each"
    @tag spec: "ontic.domains.req.launch_refuses"
    @tag spec: "ontic.domains.scn.launch_allowed"
    test "a start writes one session row, one bearer row and one harness start", %{
      seeded: s,
      log: log
    } do
      before = counts()
      {:ok, id} = Runtime.start_session(s.pm)

      assert counts() == {elem(before, 0) + 1, elem(before, 1) + 1}
      row = Repo.get!(Session, id)
      assert row.agent_version_id == Agents.current_version(s.pm).id
      assert Repo.get_by!(McpToken, session_id: id)
      assert eventually(fn -> FakeHarness.starts(log) != [] end)
      assert [%{"env" => %{"ONTIC_SESSION" => ^id}}] = FakeHarness.starts(log)
    end

    @tag spec: "ontic.domains.req.autonomy_grants"
    test "start_session merges Mcpd.Sync.extra_claims/2 into the signed ONTIC_MCPD_SESSION_TOKEN",
         %{log: log} do
      mcpd_dir = Ontic.TestTmp.dir!("runtime-mcpd")
      File.write!(Path.join(mcpd_dir, "token"), "client-tok")
      File.write!(Path.join(mcpd_dir, "ontic.key"), Ecto.UUID.generate())
      put_env(Ontic.Mcpd, dir: mcpd_dir)

      slug = "auto-rt-#{System.unique_integer([:positive])}"

      {:ok, project} =
        Ontic.Projects.create(:owner, %{
          name: "Auto RT #{slug}",
          slug: slug,
          domain: :work,
          autonomy: %{"slack_reply" => true, "slack_channels" => ["C1"]}
        })

      {:ok, %{agent: agent}} =
        Agents.create(:owner, %{
          name: "Auto Agent #{slug}",
          slug: "agent-#{slug}",
          kind: :chat,
          project_id: project.id,
          harness: :claude,
          profile: "work",
          permission: :ask,
          model: "sonnet",
          prompt: "Help.",
          mcpd_mounts: ["slack"],
          autonomy: %{"jira_comment" => true}
        })

      {:ok, id} = Runtime.start_session(agent)
      assert eventually(fn -> FakeHarness.starts(log) != [] end)

      env = Map.new(:sys.get_state(Runtime.whereis(id)).launch.env)
      token = Map.fetch!(env, "ONTIC_MCPD_SESSION_TOKEN")

      ["v1", encoded, _mac] = String.split(token, ".")
      claims = encoded |> Base.url_decode64!(padding: false) |> Jason.decode!()

      assert claims["sid"] == id
      assert claims["ag"] == agent.slug
      assert claims["pr"] == project.slug

      assert claims["auto"] == %{
               "scopes" => ["slack:reply", "jira:comment"],
               "slack_channels" => ["C1"],
               "jira_projects" => []
             }
    end

    @tag spec: "ontic.runtime.session.req.launch_order"
    @tag spec: "ontic.runtime.session.scenario.domain_refusal_writes_nothing"
    @tag spec: "ontic.domains.req.launch_refuses"
    test "a login the owner turned off is refused before anything is written", %{log: log} do
      %{agent: env_pm} = env_pm!()
      {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, "work"}, true)
      before = counts()

      assert {:error, {:refused, @off}} = Runtime.start_session(env_pm, profile: "work")
      assert counts() == before
      assert FakeHarness.starts(log) == []
      assert Registry.lookup(Ontic.Runtime.Registry, {:chat, env_pm.id}) == []
    end

    @tag spec: "ontic.runtime.session.req.launch_order"
    @tag spec: "ontic.runtime.session.scenario.failed_start_cleans_up"
    test "a start that fails after the bearer revokes it and ends the row as error", %{
      seeded: s,
      log: log
    } do
      put_env(Ontic.Runtime.Launch, shim_dir: Ontic.TestTmp.dir!("empty-shims"))

      assert {:error, {:enoent, _path}} = Runtime.start_session(s.pm)
      row = Repo.one!(from x in Session, where: x.agent_id == ^s.pm.id)
      assert {:ended, :error} == {row.status, row.end_reason}
      assert Repo.get_by!(McpToken, session_id: row.id).revoked_at
      assert Runtime.lookup({:chat, s.pm.id}) == nil
      assert FakeHarness.starts(log) == []
      refute File.exists?(Ontic.Runtime.Launch.mcp_config_path(row.id))
    end
  end

  describe "registry_keys" do
    @tag spec: "ontic.runtime.session.req.registry_keys"
    @tag spec: "ontic.runtime.session.scenario.two_devices_one_chat"
    test "two racing starts for one chat return one session", %{seeded: s, log: log} do
      before = counts()

      [a, b] =
        [
          Task.async(fn -> Runtime.start_session(s.pm) end),
          Task.async(fn -> Runtime.start_session(s.pm) end)
        ]
        |> Task.await_many(15_000)

      assert {:ok, id} = a
      assert {:ok, ^id} = b
      assert counts() == {elem(before, 0) + 1, elem(before, 1) + 1}
      assert eventually(fn -> length(FakeHarness.starts(log)) == 1 end)
    end

    @tag spec: "ontic.runtime.session.req.registry_keys"
    @tag spec: "ontic.runtime.session.scenario.extractors_and_eval_beside_chat"
    test "extractors and an eval run beside a live chat under their own keys", %{
      seeded: s,
      log: log
    } do
      chat = start!(s.pm)

      [{chat_pid, {^chat, _jti}}] =
        Registry.lookup(Ontic.Runtime.Registry, Runtime.registry_key({:chat, s.pm.id}))

      others =
        for kind <- [:extractor, :extractor, :eval] do
          {:ok, id} =
            Runtime.start_session(if(kind == :eval, do: s.pm, else: s.extractor), kind: kind)

          id
        end

      assert [{^chat_pid, {^chat, _jti}}] =
               Registry.lookup(Ontic.Runtime.Registry, Runtime.registry_key({:chat, s.pm.id}))

      for id <- others do
        assert [{pid, {^id, _jti}}] = Registry.lookup(Ontic.Runtime.Registry, {:session, id})
        assert pid != chat_pid
      end

      assert length(Enum.uniq(others)) == 3
      assert eventually(fn -> length(FakeHarness.starts(log)) == 4 end)
      assert Enum.all?(FakeHarness.starts(log), &os_alive?(&1["pid"]))
    end

    @tag spec: "ontic.runtime.session.req.registry_keys"
    @tag spec: "ontic.runtime.session.scenario.one_worker_per_ticket"
    test "a ticket has one live worker; its key frees when it ends", %{seeded: s, log: log} do
      # Each ticket has its own worktree: one runs one session at a time
      # (ontic.worktrees.one_live_session).
      opts = [kind: :worker, worktree: Ontic.TestTmp.dir!("wt")]
      w42 = start!(s.worker, [ticket_ref: "TRI-42"] ++ opts)

      _w43 =
        start!(s.worker, ticket_ref: "TRI-43", kind: :worker, worktree: Ontic.TestTmp.dir!("wt"))

      assert eventually(fn -> length(FakeHarness.starts(log)) == 2 end)

      assert {:ok, ^w42} = Runtime.start_session(s.worker, [ticket_ref: "TRI-42"] ++ opts)
      assert length(FakeHarness.starts(log)) == 2

      :ok = Runtime.close(w42)
      await_status(w42, :ended)
      assert Repo.get!(Session, w42).end_reason == :finished

      {:ok, again} = Runtime.start_session(s.worker, [ticket_ref: "TRI-42"] ++ opts)
      assert again != w42
      assert Runtime.lookup({:worker, "TRI-42"}) == again
    end
  end

  describe "messages" do
    @tag spec: "ontic.runtime.session.req.message_ids"
    @tag spec: "ontic.runtime.session.scenario.duplicate_id_dropped"
    test "a repeated message id adds nothing", %{seeded: s, log: log} do
      id = start!(s.pm)
      assert :ok = Runtime.send_message(id, "m-7", "hello")
      await_status(id, :idle)
      assert :duplicate = Runtime.send_message(id, "m-7", "hello")
      _ = Runtime.info(id)

      assert count(Inbox.Row) == 1
      assert [%Turn{seq: 1}] = Repo.all(from t in Turn, where: t.session_id == ^id)
      assert [%{"id" => "m-7"}] = FakeHarness.prompts(log)
    end

    @tag spec: "ontic.runtime.session.req.next_step"
    test "a running turn reads each message once, in order, and one it did not read starts the next",
         %{seeded: s, log: log} do
      FakeHarness.put_env(FakeHarness, steers: :turn)
      id = start!(s.pm)
      say!(id, "first", "!hang")
      await_event(id, {:turn_started, _})
      say!(id, "a", "redirect")
      assert_receive {:session, ^id, {:owner_delivered, "a"}}, 5000

      sender = %{session_id: Ecto.UUID.generate(), agent: "Env PM", via: "messages.send"}
      :ok = Runtime.send_peer(id, "Look at PR 79", sender)
      assert_receive {:session, ^id, {:inbox_delivered, %{by: :peer}}}, 5000

      say!(id, "held", "!hold_steer")
      say!(id, "b", "!refuse_steer")

      assert eventually(fn -> length(FakeHarness.entries(log, "steer")) == 4 end)

      assert ["redirect", "[Ontic: " <> peer, "!hold_steer", "!refuse_steer"] =
               Enum.map(FakeHarness.entries(log, "steer"), & &1["text"])

      assert peer =~ "Look at PR 79"

      # Handed over but not read yet: it still counts as waiting and can be taken back.
      assert Enum.map(Inbox.waiting(id), & &1.message_id) == ["held", "b"]
      assert {:ok, "!hold_steer"} = Runtime.cancel_queued(id, "held")
      assert :gone = Runtime.cancel_queued(id, "a")

      assert %{text: nil, delivered_at: %DateTime{}} =
               Repo.get_by!(Inbox.Row, session_id: id, message_id: "a")

      assert FakeHarness.entries(log, "cancel") == []
      :ok = Runtime.stop_turn(id)
      assert eventually(fn -> length(FakeHarness.prompts(log)) == 2 end)
      assert Enum.map(FakeHarness.prompts(log), & &1["id"]) == ["first", "b"]
    end

    @tag spec: "ontic.runtime.session.req.notices_together"
    test "notices that wait run as one turn, each with its own delivered mark",
         %{seeded: s, log: log} do
      id = start!(s.pm)
      say!(id, "first", "!hang")
      await_event(id, {:turn_started, _})

      for n <- 1..4 do
        from = %{session_id: Ecto.UUID.generate(), via: "workers.notify"}
        :ok = Runtime.send_peer(id, "Worker notice: #{n} is done.", from, message_id: "n-#{n}")
      end

      say!(id, "owner", "And now?")
      # Taken back while it waited: it falls out, and the others go on.
      Repo.update_all(from(r in Inbox.Row, where: r.message_id == "n-2"),
        set: [delivered_at: DateTime.utc_now(), text: nil]
      )

      :ok = Runtime.stop_turn(id)
      assert_receive {:session, ^id, {:notices_together, "n-1", 3}}, 5000

      for n <- ["n-1", "n-3", "n-4"],
          do: assert_receive({:session, ^id, {:inbox_delivered, %{message_id: ^n}}}, 5000)

      assert eventually(fn -> length(FakeHarness.prompts(log)) == 3 end)
      assert [_, %{"id" => "n-1", "text" => text}, %{"id" => "owner"}] = FakeHarness.prompts(log)
      assert text =~ "3 notices in one turn"
      refute text =~ "2 is done"
      assert Inbox.waiting(id) == []

      assert [_, %Turn{via: "workers.notify"} = turn, _] =
               Repo.all(from t in Turn, where: t.session_id == ^id, order_by: t.seq)

      assert ["n-1", "n-3", "n-4"] ==
               for(
                 d <- Inbox.deliveries([id]),
                 d.started_at == turn.started_at,
                 do: d.message_id
               )
    end
  end

  describe "records" do
    @tag spec: "ontic.runtime.session.req.session_records"
    @tag spec: "ontic.runtime.session.scenario.record_through_a_session"
    test "the row and its turn record the whole session", %{seeded: s} do
      triage = s.triage
      version = Agents.current_version(s.pm)
      id = start!(s.pm, limits: %{idle_ms: 3_600_000, idle_recheck_ms: 3_600_000})
      {pid, ref} = monitor!(id)
      say!(id, "m-1", "!approval Bash\n!usage 1200 300")
      await_event(id, {:approval_requested, _})
      :ok = Runtime.answer(id, "req-1", :allow)
      await_event(id, {:turn_done, _})
      state = :sys.get_state(pid)
      send(pid, {:timer, :idle, state.core.timers[:idle]})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 20_000

      assert statuses(id) == [:running, :waiting, :running, :idle, :ended]

      row = Repo.get!(Session, id)
      assert row.agent_version_id == version.id

      assert {row.kind, row.harness, row.model, row.profile} ==
               {:chat, :claude, version.model, "work"}

      assert {row.domain, row.project_id} == {:work, triage.id}
      assert row.cwd == Ontic.Paths.workdir("triage")
      assert row.binary_version == "fake-1.4.0"
      assert row.pointer["id"] == row.harness_session_id
      assert {row.end_reason, row.status} == {:idle, :ended}
      assert row.ended_at

      assert [turn] = Repo.all(from t in Turn, where: t.session_id == ^id)
      assert {turn.seq, turn.by, turn.stop_reason} == {1, :owner, "end_turn"}
      assert turn.usage == %{"input" => 1200, "output" => 300}
      assert row.usage == turn.usage
    end

    @tag spec: "ontic.runtime.session.req.records_hold_no_text"
    @tag spec: "ontic.runtime.session.scenario.markers_stay_out"
    @tag spec: "ontic.visibility.no_conversation_copies"
    @tag spec: "ontic.visibility.scn.turn_text_not_stored"
    test "no table keeps the turn's message, tool trace or reply", %{seeded: s} do
      id = start!(s.pm)

      say!(
        id,
        "m-31",
        "Where is CANARY-BODY-IN? ZEBRA-31\n!tool Read /tmp/notes/CANARY-TRACE.md /tmp/plan-QUOKKA.txt\n!tool_done CANARY-TRACE\n!reply CANARY-BODY-OUT OKAPI-77"
      )

      await_status(id, :idle)
      _ = Runtime.info(id)

      markers = ~w(CANARY-BODY-IN CANARY-TRACE CANARY-BODY-OUT ZEBRA-31 OKAPI-77 QUOKKA)

      found =
        for {table, rows} <- table_texts(), marker <- markers, rows =~ marker, do: {table, marker}

      assert found == []

      # The inbox keeps the address, and for another machine's agent its
      # machine and name, and clears the prompt after delivery.
      text_fields =
        for f <- Inbox.Row.__schema__(:fields), Inbox.Row.__schema__(:type, f) == :string, do: f

      assert text_fields == [:sender_instance, :sender_name, :via, :message_id, :text]
      assert Repo.all(from r in Inbox.Row, where: r.session_id == ^id, select: r.text) == [nil]

      assert [%Turn{stop_reason: "end_turn"}] =
               Repo.all(from t in Turn, where: t.session_id == ^id)

      assert Repo.get!(Session, id).pointer["id"]
    end
  end

  describe "end_cleanup" do
    @tag spec: "ontic.runtime.session.req.end_cleanup"
    @tag spec: "ontic.runtime.session.scenario.end_revokes_and_settles"
    @tag spec: "ontic.runtime.floor.ask_settles_on_end"
    @tag spec: "ontic.runtime.floor.scenario.waiting_ask_not_hung"
    test "End session revokes the bearer, frees the key, settles asks and leaves no process",
         %{seeded: s, log: log} do
      id = start!(s.pm)
      say!(id, "m-1", "!approval Bash")
      await_status(id, :waiting)
      hold = ask_hold!(Repo.get!(Session, id), 40)
      [start] = FakeHarness.starts(log)
      bearer = start["env"]["ONTIC_MCP_TOKEN"]
      assert mcp(bearer, "tools/list").status == 200

      :ok = Runtime.end_session(id)
      await_status(id, :ended)

      assert mcp(bearer, "tools/list").status == 401
      hold = Repo.reload!(hold)
      assert {hold.status, hold.result} == {:withdrawn, Asks.receipt()}
      item = hold_item(hold)
      assert {item.status, item.receipt, item.offers} == {:settled, Asks.receipt(), []}
      assert Runtime.lookup({:chat, s.pm.id}) == nil
      assert Repo.get!(Session, id).end_reason == :ended_by_owner
      refute os_alive?(start["pid"])
    end
  end

  describe "crash_isolated" do
    @tag spec: "ontic.runtime.session.req.crash_isolated"
    @tag spec: "ontic.runtime.session.scenario.crash_then_resume_by_id"
    @tag spec: "ontic.runtime.session.req.context_block"
    @tag spec: "ontic.runtime.session.scenario.block_deterministic_and_first_prompt_only"
    test "a crash ends only its session; the next message resumes it by id", %{
      seeded: s,
      log: log
    } do
      worker =
        start!(s.worker, kind: :worker, ticket_ref: "TRI-42", worktree: Ontic.TestTmp.dir!("wt"))

      worker_pid = Runtime.whereis(worker)

      s1 = start!(s.pm)
      say!(s1, "m-19", "first")
      say!(s1, "m-19b", "second")
      assert eventually(fn -> length(FakeHarness.prompts(log)) == 2 end)
      await_status(s1, :idle)
      say!(s1, "m-x", "!exit 1")
      await_status(s1, :ended)
      ended = Repo.get!(Session, s1)
      assert ended.end_reason == :crashed

      kept = %{
        fill: %{"used" => 108_400, "window" => 200_000},
        compactions: [%{"id" => "c-1", "trigger" => "auto"}],
        compactions_total: 3,
        compactions_backfilled_at: ~U[2027-01-02 11:00:00.000000Z]
      }

      ended |> Ecto.Changeset.change(kept) |> Repo.update!()

      # A worker that it started names it as its parent and has a context of its own.
      started = [kind: :worker, ticket_ref: "TRI-43", parent_session_id: s1]
      child = start!(s.worker, [worktree: Ontic.TestTmp.dir!("wt")] ++ started)
      assert %{fill: nil, compactions: nil, parent_session_id: ^s1} = Repo.get!(Session, child)

      assert Runtime.whereis(worker) == worker_pid
      assert Runtime.lookup({:worker, "TRI-42"}) == worker
      assert Repo.get!(Session, worker).status != :ended

      s2 = start!(s.pm)
      assert s2 != s1
      assert Repo.get!(Session, s2) |> Map.take(Map.keys(kept)) == kept
      say!(s2, "m-20", "are you there")
      await_status(s2, :idle)

      assert Repo.get!(Session, s1).status == :ended
      starts = FakeHarness.starts(log)
      assert List.last(starts)["resume"] == ended.harness_session_id
      assert Repo.get!(Session, s2).parent_session_id == s1

      [first, second, _exit, resumed] =
        Enum.filter(FakeHarness.prompts(log), &(&1["session"] in [s1, s2]))

      assert first["text"] =~ ~r/\A<ontic-context>/
      refute second["text"] =~ "<ontic-context>"
      refute resumed["text"] =~ "<ontic-context>"
    end

    @tag spec: "ontic.runtime.session.req.crash_isolated"
    @tag spec: "ontic.runtime.session.scenario.crash_then_fresh_with_handoff"
    @tag spec: "ontic.runtime.session.req.handoff"
    @tag fake_opts: [fake: [resumable: false]]
    test "with no resume, the next session starts fresh with the handoff", %{seeded: s, log: log} do
      s1 = start!(s.pm)
      say!(s1, "m-1", "!tool Bash\n!exit 1")
      await_status(s1, :ended)

      s2 = start!(s.pm)
      say!(s2, "m-21", "what happened")
      await_status(s2, :idle)

      assert List.last(FakeHarness.starts(log))["resume"] == nil
      prompt = List.last(FakeHarness.prompts(log))["text"]
      assert prompt =~ ~r/\A<ontic-context>/
      assert prompt =~ "Your previous session ended as crashed in turn 1"
      assert prompt =~ "Bash in flight"
      assert Repo.get!(Session, s2).handoff_from_id == s1
    end
  end

  @tag spec: "ontic.runtime.session.req.handoff"
  @tag fake_opts: [fake: [resumable: false]]
  test "a session that ended with no turn takes nothing from the next one", %{seeded: s, log: log} do
    s1 = start!(s.pm)
    say!(s1, "m-1", "!tool Bash\n!exit 1")
    await_status(s1, :ended)

    unused = start!(s.pm)
    assert Runtime.end_unused(unused) == :ok
    await_status(unused, :ended)

    s3 = start!(s.pm)
    say!(s3, "m-2", "what happened")
    await_status(s3, :idle)
    assert List.last(FakeHarness.prompts(log))["text"] =~ "Your previous session ended as crashed"
    assert Repo.get!(Session, s3).handoff_from_id == s1

    # One that took a message stays.
    assert Runtime.end_unused(s3) == :ok
    assert Repo.get!(Session, s3).status == :idle
  end

  @idle_limits %{idle_ms: 3_600_000, idle_recheck_ms: 3_600_000}

  describe "idle_timer" do
    @tag spec: "ontic.runtime.session.req.idle_hibernate"
    test "the session hibernates after a turn and wakes for the next message", %{seeded: s} do
      id = start!(s.pm, limits: @idle_limits)
      pid = Runtime.whereis(id)
      say!(id, "m-first", "hello")
      await_status(id, :idle)
      assert :sys.get_state(pid).core.status == :idle

      assert eventually(fn ->
               Process.info(pid, :current_function) in [
                 {:current_function, {:gen_server, :loop_hibernate, 4}},
                 {:current_function, {:erlang, :hibernate, 3}}
               ]
             end)

      say!(id, "m-next", "back")
      await_status(id, :idle)
      assert :sys.get_state(pid).core.turn_seq == 2
    end

    @tag spec: "ontic.runtime.session.req.idle_timer"
    @tag spec: "ontic.runtime.session.scenario.idle_end_then_resume"
    @tag spec: "ontic.runtime.session.scenario.no_handoff_after_idle"
    test "after an idle end the next message resumes by id, or starts fresh with no handoff",
         %{seeded: s, log: log} do
      s1 = start!(s.pm, limits: %{idle_ms: 300})
      say!(s1, "m-29", "hi")
      await_status(s1, :ended)
      assert Repo.get!(Session, s1).end_reason == :idle

      s2 = start!(s.pm)
      say!(s2, "m-30", "back")
      await_status(s2, :idle)

      assert List.last(FakeHarness.starts(log))["resume"] ==
               Repo.get!(Session, s1).harness_session_id

      assert Repo.get!(Session, s1).status == :ended

      %{agent: env_pm} = env_pm!()
      e1 = start!(env_pm, limits: %{idle_ms: 300})
      say!(e1, "m-28", "hi")
      await_status(e1, :ended)
      put_env(Ontic.FakeHarness, resumable: false)

      e2 = start!(env_pm)
      say!(e2, "m-31", "back")
      await_status(e2, :idle)
      assert List.last(FakeHarness.starts(log))["resume"] == nil
      prompt = List.last(FakeHarness.prompts(log))["text"]
      assert prompt =~ "<ontic-context>"
      refute prompt =~ "## Handoff"
      assert prompt =~ "Your previous session is the Claude session started"
      assert Repo.get!(Session, e2).handoff_from_id == nil
    end
  end

  describe "one launch path" do
    @tag spec: "ontic.domains.req.one_launch_path"
    @tag spec: "ontic.domains.scn.disabled_profile_refused"
    test "every caller that exists gets the refusal, and only start_session/2 starts sessions",
         %{log: log} do
      %{agent: env_pm} = env_pm!()
      {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, "work"}, true)

      # A direct call, as a chat's first message makes it.
      assert {:error, {:refused, @off}} = Runtime.start_session(env_pm, profile: "work")

      # Recovery, relaunching a session of the same pair.
      row =
        Records.create!(%{
          agent_id: env_pm.id,
          agent_version_id: Agents.current_version(env_pm).id,
          kind: :chat,
          harness: :claude,
          profile: "work",
          domain: :work,
          project_id: env_pm.project_id,
          status: :running,
          harness_session_id: "h-1",
          pointer: %{"id" => "h-1"}
        })

      Repo.insert!(%Turn{session_id: row.id, seq: 1, by: :owner, started_at: DateTime.utc_now()})

      assert [{_, :host_restarted}] =
               Recovery.run([Repo.reload!(row)], &Runtime.start_session(&1.agent_id, resume: &1))

      # The session reader's Resume, on an ended session of the same pair.
      ended =
        Records.create!(%{
          agent_id: env_pm.id,
          agent_version_id: Agents.current_version(env_pm).id,
          kind: :chat,
          harness: :claude,
          profile: "work",
          domain: :work,
          project_id: env_pm.project_id,
          status: :ended,
          end_reason: :idle,
          harness_session_id: "h-2",
          pointer: %{"id" => "h-2"}
        })

      assert {:error, {:refused, @off}} = OnticWeb.SessionLive.resume(ended)

      assert Ontic.DataCase.owned_sessions(self()) == []
      assert FakeHarness.starts(log) == []

      starters =
        Ancora.SourceScan.scan(
          dirs_or_globs: ["lib"],
          tokens: ["SessionSupervisor"],
          allowlist: [
            "lib/ontic/runtime.ex",
            "lib/ontic/application.ex",
            "lib/ontic/runtime/session.ex"
          ]
        )

      assert starters == []
    end
  end

  describe "reopen" do
    @tag spec: "ontic.runtime.session.req.recovery"
    @tag spec: "ontic.runtime.session.req.handoff"
    test "a live idle row reopens in place only while its harness session resumes",
         %{seeded: s, log: log} do
      s1 = start!(s.pm)
      say!(s1, "m-1", "hi")
      await_status(s1, :idle)

      # The app stops: the record stays live and idle for the next message.
      DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, Runtime.whereis(s1))
      assert Repo.get!(Session, s1).status == :idle

      put_env(Ontic.FakeHarness, resumable: false)
      s2 = start!(s.pm)
      say!(s2, "m-2", "back")
      await_status(s2, :idle)

      assert s2 != s1
      assert {Repo.get!(Session, s1).status, Repo.get!(Session, s1).end_reason} == {:ended, :idle}
      assert List.last(FakeHarness.starts(log))["resume"] == nil
      assert List.last(FakeHarness.prompts(log))["text"] =~ ~r/\A<ontic-context>/
    end
  end

  describe "a conversation from before Diagnose became the Operator" do
    setup %{seeded: s} do
      seeded = Ontic.Operator.agent()

      {:ok, _} =
        Ontic.Ledger.transact({:system, :test}, "Make room", fn _change ->
          seeded |> Ecto.Changeset.change(slug: seeded.id) |> Repo.update()
        end)

      attrs =
        s.pm
        |> Agents.current_version()
        |> Map.take([:harness, :model, :profile, :permission])
        |> Map.merge(%{
          slug: "operator",
          name: "Diagnose",
          kind: :chat,
          instructions: "You find out why something in Ontic failed."
        })

      {:ok, %{agent: agent}} = Agents.create({:system, :seeds}, attrs)
      {:ok, agent: agent}
    end

    defp rename!(agent) do
      text = Ontic.Operator.opening() <> " Look and answer."
      attrs = %{name: "Ontic Operator", instructions: text}
      {:ok, %{agent: agent}} = Agents.update({:system, :seeds}, agent, attrs, 1)
      agent
    end

    # The app stops: the record stays live, as after a restart.
    defp stop_app!(id) do
      :ok =
        DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, Runtime.whereis(id))
    end

    @tag spec: "ontic.runtime.session.req.renamed_agent"
    test "is not resumed, once, and its sessions stay", %{agent: agent, log: log} do
      s1 = start!(agent)
      say!(s1, "m-1", "who are you")
      await_status(s1, :idle)
      stop_app!(s1)
      agent = rename!(agent)

      old = Repo.get!(Session, s1)
      assert {:ok, s2} = Runtime.wake_for_message(old)
      assert s2 != s1
      Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(s2))
      say!(s2, "m-2", "and now")
      await_status(s2, :idle)
      assert List.last(FakeHarness.starts(log))["resume"] == nil
      assert List.last(FakeHarness.prompts(log))["text"] =~ ~r/\A<ontic-context>/

      # The chat shows the older messages through this link.
      assert Repo.get!(Session, s2).handoff_from_id == s1
      shown = Session |> Repo.get!(s2) |> OnticWeb.ThreadLive.Thread.resume_sessions()
      assert Enum.map(shown, & &1.id) == [s2, s1]

      ended = Repo.get!(Session, s1)
      assert {ended.status, ended.end_reason} == {:ended, :idle}
      assert ended.harness_session_id == old.harness_session_id
      assert Repo.get!(Session, s2).agent_version_id == Agents.current_version(agent).id
      # A message that names the old session starts none in it either.
      stop_app!(s2)
      Records.end_row!(Repo.get!(Session, s2), :idle, DateTime.utc_now())
      assert {:error, :not_resumable} = Runtime.resume_for_message(ended)

      # The new conversation goes on as any other.
      s3 = start!(agent)
      say!(s3, "m-3", "back")
      await_status(s3, :idle)

      assert List.last(FakeHarness.starts(log))["resume"] ==
               Repo.get!(Session, s2).harness_session_id
    end

    @tag spec: "ontic.runtime.session.req.renamed_agent"
    test "goes on while a turn of it runs", %{agent: agent, log: log} do
      s1 = start!(agent)
      say!(s1, "m-1", "!hang")
      await_status(s1, :running)
      agent = rename!(agent)
      assert Runtime.lookup({:chat, agent.id}) == s1

      # A restart cut the turn, and Recovery picks it up where it was.
      assert eventually(fn -> Repo.get!(Session, s1).harness_session_id end)
      stop_app!(s1)
      row = Repo.get!(Session, s1)
      assert {:ok, ^s1} = Runtime.start_session(agent, resume: row, require_same_row: true)

      assert eventually(fn ->
               List.last(FakeHarness.starts(log))["resume"] == row.harness_session_id
             end)
    end
  end

  describe "crash logs" do
    @tag spec: "ontic.visibility.launch_secrets_unlogged"
    @tag spec: "ontic.runtime.session.req.crash_isolated"
    test "a crash report never prints a queued prompt or the session's state", %{seeded: s} do
      id = start!(s.pm)
      say!(id, "m-1", "!hang")
      await_status(id, :running)
      say!(id, "m-2", "QUEUED-PROMPT-145 waits for the turn")
      {pid, ref} = monitor!(id)

      log =
        capture_log(fn ->
          catch_exit(GenServer.call(pid, :not_a_call))
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
        end)

      assert log =~ "FunctionClauseError"
      refute log =~ "QUEUED-PROMPT-145"
      refute inspect(:sys.get_state(spawn_core())) =~ "CONTEXT-145"
    end
  end

  # A process holding a core with a context block and a queued prompt, for
  # inspect.
  defp spawn_core do
    core =
      Ontic.Runtime.Session.Core.new(
        context: "CONTEXT-145",
        queue: [%{id: "i", message_id: "m", by: :owner, text: "CONTEXT-145"}]
      )

    {:ok, pid} = Agent.start_link(fn -> core end)
    pid
  end

  @tag spec: "ontic.domains.req.launch_refuses"
  test "disabled profiles refuse a launch before any side effects", %{seeded: s, log: log} do
    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:codex, "trial"}, true)
    before = counts()

    assert {:error, {:refused, message}} =
             Runtime.start_session(s.pm, harness: :codex, profile: "trial")

    assert message =~ "Codex trial is disabled"
    assert message =~ "Settings → Profiles and models"
    assert counts() == before
    assert FakeHarness.starts(log) == []
  end

  @tag spec: "ontic.domains.req.owner_any_login"
  test "any agent starts on any login, on a host that serves work only too", %{
    seeded: s,
    log: log
  } do
    %{agent: env_pm} = env_pm!()

    # The chief of staff reads both domains wherever the owner puts it. An
    # agent with a project reads that project and work on a work login.
    for {agent, reads} <- [{s.chief, :personal}, {env_pm, :work}] do
      assert {:ok, id} = Runtime.start_session(agent, profile: "work")
      assert %{profile: "work", domain: ^reads} = Repo.get!(Session, id)
    end

    Ontic.TestEnv.put(Ontic.Instances.Config,
      id: Ecto.UUID.generate(),
      domains: [:work],
      seed_set: :work
    )

    assert {:ok, id} = Runtime.start_session(s.pm, profile: "personal")
    assert eventually(fn -> Enum.any?(FakeHarness.starts(log), &(&1["session"] == id)) end)
  end
end
