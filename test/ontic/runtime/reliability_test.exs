defmodule Ontic.Runtime.ReliabilityTest do
  # Regression coverage for runtime, session, inbox, recovery, asks and F2 model
  # preservation fixes.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Agents, FakeHarness, Holds, Repo, Runtime, TestEnv}
  alias Ontic.Runtime.{Inbox, Launch, Recovery, Records}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Tools.Tokens

  # Harness stub callbacks implemented on __MODULE__ for transport failure tests.
  def command({:prompt, _}, %{fail_prompt: reason}), do: {:error, reason}
  def command(_, hstate), do: {:write, "", hstate}
  def handle_line(_line, hstate), do: {[], [], hstate}
  def classify_exit(_status, _stderr, _hstate), do: :crashed

  defp fresh_row!(agent, attrs) do
    version = Agents.current_version(agent)

    Records.create!(
      Map.merge(
        %{
          agent_id: agent.id,
          agent_version_id: version.id,
          kind: :chat,
          harness: :claude,
          model: version.model,
          profile: version.profile,
          domain: :work,
          project_id: agent.project_id,
          started_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  describe "F2 model preservation across resume and recovery" do
    test "resuming a Codex worker spawned on a Claude template preserves its explicit model", %{
      seeded: s,
      log: log
    } do
      worktree = Ontic.TestTmp.dir!("f2-codex-worker")

      worker_row =
        fresh_row!(s.worker, %{
          kind: :worker,
          ticket_ref: "F2-101",
          worktree: worktree,
          cwd: worktree,
          harness: :codex,
          profile: "team",
          model: "gpt-6.3-astra",
          status: :idle,
          harness_session_id: "thr-codex-1",
          pointer: %{"harness" => "codex", "id" => "thr-codex-1"}
        })

      {:ok, id} =
        Runtime.start_session(s.worker,
          resume: worker_row,
          ticket_ref: "F2-101",
          worktree: worktree,
          require_same_row: true
        )

      assert id == worker_row.id
      assert eventually(fn -> FakeHarness.starts(log) != [] end)
      [start] = Enum.filter(FakeHarness.starts(log), &(&1["session"] == id))
      assert Enum.any?(start["argv"], &(&1 =~ "gpt-6.3-astra"))
      refute Enum.any?(start["argv"], &(&1 =~ "opus"))
      assert Repo.get!(Session, id).model == "gpt-6.3-astra"
    end
  end

  describe "#7.1 prompt and approval transport failures preserve inbox text" do
    test "command/2 {:error, _} on prompt keeps session_inbox.text intact and ends as crashed",
         %{seeded: s, log: log} do
      id = start!(s.pm)
      pid = Runtime.whereis(id)
      ref = Process.monitor(pid)

      :sys.replace_state(pid, fn state ->
        %{state | module: __MODULE__, hstate: %{fail_prompt: :not_ready}}
      end)

      assert {:error, :not_live} =
               Runtime.send_message(id, "preserve-me", "Important prompt text")

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      assert %{status: :ended, end_reason: :crashed} = Repo.get!(Session, id)
      assert [%{message_id: "preserve-me", text: "Important prompt text"}] = Inbox.waiting(id)
      assert Repo.all(from t in Turn, where: t.session_id == ^id) == []

      # A replacement session carries and delivers the preserved prompt.
      replacement = start!(s.pm)
      assert replacement != id

      assert eventually(fn ->
               Enum.any?(
                 FakeHarness.prompts(log),
                 &(&1["session"] == replacement and &1["id"] == "preserve-me" and
                     &1["text"] =~ "Important prompt text")
               )
             end)
    end
  end

  describe "#7.3 / #8.30 / #9.2 deliver_during_recovery gating" do
    test "when Recovery is ready, send_peer reaps a process-less running zombie instead of black-holing",
         %{seeded: s} do
      TestEnv.put(Recovery, ready: true)

      zombie =
        fresh_row!(s.pm, %{
          status: :running,
          harness_session_id: "zombie-hsid",
          pointer: %{"id" => "zombie-hsid"}
        })

      sender = fresh_row!(s.chief, %{profile: "personal", domain: :personal, project_id: nil})

      assert {:error, :not_live} =
               Runtime.send_peer(
                 zombie.id,
                 "Should not black-hole",
                 %{session_id: sender.id, via: "messages.send"},
                 report_delivery: true
               )

      assert %{status: :ended, end_reason: :crashed} = Repo.reload!(zombie)
      assert Inbox.waiting(zombie.id) == []
    end
  end

  describe "#7.4 reap_crashed_session and Gate.Rows :DOWN reconciliation" do
    test "reap_crashed_session/2 idempotently revokes tokens, settles asks, deletes config, and ends row",
         %{seeded: s} do
      row = fresh_row!(s.pm, %{status: :running})
      {:ok, token} = Tokens.issue(row.id)
      config_path = Launch.mcp_config_path(row.id)
      File.mkdir_p!(Path.dirname(config_path))
      File.write!(config_path, "{}")
      Rows.open(row.id, %{kind: :chat, pid: nil})

      {:ok, ask} =
        Holds.open_ask(
          %{agent_id: row.agent_id, session_id: row.id, project_id: row.project_id},
          %{
            tool: "Bash",
            command: "rm -rf /tmp/x",
            input: %{"command" => "rm -rf /tmp/x"},
            tool_use_id: "tu-reap",
            cwd: "/tmp"
          },
          "r-reap",
          ~w(allow_once deny),
          nil
        )

      Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(row.id))
      assert :ok = Runtime.reap_crashed_session(row.id, :crashed)
      assert :ok = Runtime.reap_crashed_session(row.id, :crashed)

      assert %{status: :ended, end_reason: :crashed} = Repo.reload!(row)
      assert :error = Tokens.session_for(token)
      assert Rows.get(row.id) == nil
      assert Repo.reload!(ask).status == :withdrawn
      refute File.exists?(config_path)
      id = row.id
      assert_receive {:session, ^id, {:status, :ended}}, 1_000
    end

    test "abnormally killed chat process is reaped and relaunched when inbox rows are waiting",
         %{seeded: s, log: log} do
      id = start!(s.pm)
      say!(id, "m-1", "!hang")
      await_status(id, :running)
      say!(id, "m-2", "Deliver after kill")
      assert [%{message_id: "m-2"}] = Inbox.waiting(id)

      pid = Runtime.whereis(id)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000

      assert eventually(fn ->
               match?(%{status: :ended, end_reason: :crashed}, Repo.get(Session, id))
             end)

      assert eventually(fn ->
               Enum.any?(
                 FakeHarness.prompts(log),
                 &(&1["session"] != id and &1["id"] == "m-2" and
                     &1["text"] =~ "Deliver after kill")
               )
             end)
    end
  end

  describe "#7.12a and #7.18 durability" do
    test "#7.12a drains pending stdout and partial buffer before exit classification", %{
      seeded: s
    } do
      id = start!(s.pm)
      say!(id, "m-1", "!hang")
      await_status(id, :running)

      pid = Runtime.whereis(id)
      ref = Process.monitor(pid)
      %{os_pid: os_pid, exec_pid: exec_pid} = :sys.get_state(pid)

      :sys.suspend(pid)

      try do
        # Queue a partial JSON line (no trailing newline) followed immediately by :EXIT.
        quota_event =
          Jason.encode!(%{
            event: "turn_failed",
            reason: "quota",
            reset_at: "2026-12-04T15:00:00Z",
            detail: "Quota reached"
          })

        send(pid, {:stdout, os_pid, quota_event})
        send(pid, {:EXIT, exec_pid, {:exit_status, 256}})
      after
        :sys.resume(pid)
      end

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
      row = Repo.get!(Session, id)
      assert row.end_reason == :quota
      assert row.reset_at == ~U[2026-12-04 15:00:00.000000Z]
    end

    test "#7.18 waiting inbox rows carry across non-owner-cancelled replacements for chat and worker, but not ended_by_owner",
         %{seeded: s, log: log} do
      for reason <- [:crashed, :idle] do
        {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Carry #{reason}"})

        old =
          fresh_row!(s.pm, %{
            thread_id: thread.id,
            status: :ended,
            end_reason: reason
          })

        {:ok, _} =
          Inbox.put(old.id, %{by: :owner, message_id: "carry-#{reason}", text: "Carry #{reason}"})

        next = start!(s.pm, thread_id: thread.id)
        assert next != old.id

        assert eventually(fn ->
                 Enum.any?(
                   FakeHarness.prompts(log),
                   &(&1["session"] == next and &1["id"] == "carry-#{reason}")
                 )
               end)

        assert Inbox.waiting(old.id) == []
      end

      # Worker carry across :crashed replacement.
      worktree = Ontic.TestTmp.dir!("carry-worker")
      worker_version = Agents.current_version(s.worker)

      old_worker =
        fresh_row!(s.worker, %{
          kind: :worker,
          ticket_ref: "CARRY-W1",
          worktree: worktree,
          cwd: worktree,
          harness: worker_version.harness,
          profile: worker_version.profile,
          model: worker_version.model,
          domain: Ontic.Domains.domain_of({worker_version.harness, worker_version.profile}),
          status: :ended,
          end_reason: :crashed
        })

      {:ok, _} =
        Inbox.put(old_worker.id, %{
          by: :system,
          from: %{via: "kickoff"},
          message_id: "w-carry",
          text: "Worker task"
        })

      next_worker = start!(s.worker, kind: :worker, ticket_ref: "CARRY-W1", worktree: worktree)

      assert eventually(fn ->
               Enum.any?(
                 FakeHarness.prompts(log),
                 &(&1["session"] == next_worker and &1["text"] =~ "Worker task")
               )
             end)

      # Owner-cancelled (:ended_by_owner) does NOT carry waiting rows.
      {:ok, cancelled_thread} = Ontic.Threads.create(s.triage, %{title: "No carry"})

      cancelled =
        fresh_row!(s.pm, %{
          thread_id: cancelled_thread.id,
          status: :ended,
          end_reason: :ended_by_owner
        })

      {:ok, _} = Inbox.put(cancelled.id, %{by: :owner, message_id: "no-carry", text: "Dropped"})
      fresh = start!(s.pm, thread_id: cancelled_thread.id)
      _ = Runtime.info(fresh)
      assert [%{message_id: "no-carry"}] = Inbox.waiting(cancelled.id)
      assert Inbox.waiting(fresh) == []
    end
  end
end
