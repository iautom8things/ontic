defmodule Ontic.Runtime.RuntimeGlobalTest do
  # async: false -- drives the global Mcpd.Poller, suspends Registry PIDPartition0,
  # mutates global Logger level, and updates pre-committed seed rows.
  use Ontic.RuntimeCase, async: false

  @moduletag :runtime

  import ExUnit.CaptureLog
  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.{Agents, FakeHarness, Repo, Runtime}
  alias Ontic.Mcpd.Poller
  alias Ontic.Sessions.{McpToken, Session, Turn}

  describe "registry_keys_and_poller" do
    @tag spec: "ontic.runtime.session.req.registry_keys"
    @tag spec: "ontic.runtime.session.req.mcpd_registry_snapshot"
    test "a key whose session process died is free before Registry drops it", %{seeded: s} do
      client = Ontic.ScratchMcpd.stub!()
      signed_launch!(s.pm, client)
      id = start!(s.pm)
      pid = Runtime.whereis(id)
      assert [{^id, jti}] = Runtime.active_mcpd_sessions()
      poller = start_supervised!({Poller, client: client, schedule: fn _delay -> :manual end})
      :ok = Ontic.ScratchMcpd.allow(poller)
      assert :ok = Poller.poll()

      assert_receive {:mcpd, :ontic,
                      %{
                        path: "/ontic/sessions/reconcile",
                        body: %{"active" => [%{"sid" => ^id, "jti" => ^jti}]}
                      }}

      # Registry drops a key when its partition handles the process's exit;
      # holding the partition keeps the dead pid's key in place.
      partition = Process.whereis(Module.concat(Ontic.Runtime.Registry, "PIDPartition0"))
      assert is_pid(partition)
      :sys.suspend(partition)

      try do
        kill!(pid)

        assert [{^pid, {^id, ^jti}}] = Registry.lookup(Ontic.Runtime.Registry, {:chat, s.pm.id})
        assert Runtime.lookup({:chat, s.pm.id}) == nil
        assert Runtime.whereis(id) == nil
        assert Runtime.active_mcpd_sessions() == []
        assert :ok = Poller.mark_sessions_dirty()
        assert :ok = Poller.poll()

        assert_receive {:mcpd, :ontic,
                        %{path: "/ontic/sessions/reconcile", body: %{"active" => []}}}
      after
        :sys.resume(partition)
      end
    end

    @tag spec: "ontic.runtime.session.req.mcpd_async_close"
    @tag spec: "ontic.outbox.session_reconcile"
    test "a stalled close frees the Registry and a later poll reconciles the failed close", %{
      seeded: s
    } do
      Req.Test.set_req_test_to_shared()
      test = self()

      client =
        Ontic.ScratchMcpd.stub!(%{
          close_session: fn _sid, _body ->
            send(test, {:close_waiting, self()})

            receive do
              :release_close -> {200, %{"ok" => true}}
            end
          end
        })

      signed_launch!(s.pm, client)
      start_supervised!({Poller, client: client, schedule: fn _delay -> :manual end})
      :ok = Poller.poll()
      assert_receive {:mcpd, :ontic, %{path: "/ontic/sessions/reconcile"}}

      id = start!(s.pm)
      assert [{^id, jti}] = Runtime.active_mcpd_sessions()
      assert :ok = Runtime.close(id)
      assert_receive {:close_waiting, request_pid}
      # The close also deletes the session's temporary folder in a task of the same supervisor.
      {:dictionary, dict} = Process.info(request_pid, :dictionary)
      [watcher | _] = dict[:"$callers"]
      assert watcher in Task.Supervisor.children(Ontic.Mcpd.SessionTasks)
      watcher_ref = Process.monitor(watcher)
      request_ref = Process.monitor(request_pid)

      assert Runtime.lookup({:chat, s.pm.id}) == nil
      assert Runtime.active_mcpd_sessions() == []
      path = "/ontic/sessions/#{id}/close"
      assert_receive {:mcpd, :ontic, %{path: ^path, body: %{"jti" => ^jti, "boot_id" => boot}}}
      assert boot == Ontic.Application.boot_id()
      refute_received {:DOWN, ^request_ref, :process, ^request_pid, _}

      assert_receive {:DOWN, ^request_ref, :process, ^request_pid, :killed}, 3_000
      assert_receive {:DOWN, ^watcher_ref, :process, ^watcher, :normal}, 3_000
      assert :ok = Poller.poll()

      assert_receive {:mcpd, :ontic,
                      %{path: "/ontic/sessions/reconcile", body: %{"active" => []}}}
    end
  end

  defp signed_launch!(agent, client) do
    File.write!(Path.join(client[:dir], "token"), Ontic.ScratchMcpd.token())
    put_env(Ontic.Mcpd, client)

    {:ok, _} = Agents.update(:owner, agent, %{mcpd_mounts: ["slack"]}, agent.version)
  end

  describe "token_never_exposed" do
    @tag spec: "ontic.runtime.session.req.token_never_exposed"
    @tag spec: "ontic.runtime.session.scenario.bearer_stays_hidden"
    @tag spec: "ontic.visibility.claude_mcp_config_private"
    @tag spec: "ontic.visibility.scn.config_file_mode"
    test "the bearer lives only in the env and the 0600 config file", %{seeded: s, log: log} do
      Logger.put_module_level(Ontic.Runtime.Session, :info)
      on_exit(fn -> Logger.delete_module_level(Ontic.Runtime.Session) end)

      {id, captured} =
        with_log([level: :info], fn ->
          id = start!(s.pm)
          say!(id, "m-1", "hi")
          await_status(id, :idle)
          :ok = Runtime.end_session(id)
          await_status(id, :ended)
          id
        end)

      [start] = FakeHarness.starts(log)
      bearer = start["env"]["ONTIC_MCP_TOKEN"]
      home = start["env"]["CLAUDE_CONFIG_DIR"]
      assert start["mcp_mode"] == 0o600

      refute Enum.any?(start["argv"], &(&1 =~ bearer))
      assert Repo.get_by!(McpToken, session_id: id).token_hash == McpToken.hash(bearer)
      row = Repo.get!(Session, id)
      refute inspect(Map.from_struct(row)) =~ bearer
      refute inspect(Repo.all(from t in Turn, where: t.session_id == ^id)) =~ bearer
      refute captured =~ bearer
      refute captured =~ home
      refute File.exists?(Ontic.Runtime.Launch.mcp_config_path(id))
    end

    @tag spec: "ontic.visibility.launch_secrets_unlogged"
    @tag spec: "ontic.visibility.scn.session_logs_clean"
    @tag spec: "ontic.visibility.claude_mcp_config_private"
    @tag spec: "ontic.visibility.scn.inline_token_config_deleted"
    @tag fake_opts: [profile_env: [{"EXAMPLE_PROFILE_VAR", "env-secret-51d2"}]]
    test "at debug level no log line holds the env, the bearer or the argv; an inline config goes at the end",
         %{seeded: s, log: log} do
      put_env(
        Ontic.Runtime.Launch,
        Keyword.put(
          Ontic.Env.get(Ontic.Runtime.Launch),
          :claude_mcp_env_expansion,
          false
        )
      )

      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      {id, captured} =
        with_log([level: :debug], fn ->
          id = start!(s.pm)
          say!(id, "m-1", "hi")
          await_status(id, :idle)
          path = Ontic.Runtime.Launch.mcp_config_path(id)
          assert File.read!(path) =~ "Bearer ontic_"
          say!(id, "m-2", "!exit 1")
          await_status(id, :ended)
          id
        end)

      [start] = FakeHarness.starts(log)
      assert start["env"]["EXAMPLE_PROFILE_VAR"] == "env-secret-51d2"
      assert Repo.get!(Session, id).end_reason == :crashed
      refute captured =~ "env-secret-51d2"
      refute captured =~ start["env"]["ONTIC_MCP_TOKEN"]
      refute captured =~ "--strict-mcp-config"
      refute File.exists?(Ontic.Runtime.Launch.mcp_config_path(id))
    end
  end
end
