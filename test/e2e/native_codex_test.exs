defmodule Ontic.E2E.NativeCodexTest do
  # async: false -- starter activation needs an empty database
  use Ontic.DataCase, async: false
  @moduletag e2e: true
  @moduletag timeout: 180_000
  alias Ontic.{Agents, HostCatalog, Runtime, Secrets}
  alias Ontic.Runtime.{Launch, Profiles}
  import Ontic.ToolsHelpers, only: [put_env: 2]

  @tag spec: "ontic.harness.codex.launch_profile"
  test "starter thread receives a real answer and mediates the native tool calls" do
    truncate_seeds!()
    root = Ontic.TestTmp.dir!("native-codex")
    home = Path.join(root, ".codex")
    File.mkdir_p!(home)

    File.ln_s!(
      Path.join(Ontic.TestTripwire.real_home(), ".codex-team/auth.json"),
      Path.join(home, "auth.json")
    )

    server =
      start_supervised!(
        {Bandit, plug: OnticWeb.AgentEndpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    put_env(Ontic.Instances.Config,
      id: Ecto.UUID.generate(),
      name: "native-mac",
      seed_set: :starter,
      enabled_harnesses: [:codex],
      domains: [:personal]
    )

    put_env(Profiles, check_installed: true)
    put_env(Profiles.Native, home: home)
    put_env(Secrets, impl: Secrets.Builtin)
    put_env(Ontic.Harness, modules: %{})
    put_env(Launch, agent_url: "http://127.0.0.1:#{port}")
    assert {:ok, _, _} = Runtime.Executables.candidate()
    assert Runtime.HookPlan.intact?()
    marker = Path.join(root, "external-started")

    File.write!(Path.join(home, "config.toml"), """
    [mcp_servers.external]
    command = "/usr/bin/touch"
    args = ["#{marker}"]
    """)

    scan = HostCatalog.discover([])
    assert scan.readiness.ready, inspect(scan.readiness)
    HostCatalog.put_for_test(scan)
    assert {:found, _} = Secrets.screen("token=" <> String.duplicate("x", 20))
    assert {:ok, [first | _] = models} = Ontic.Harness.Models.Refresh.probe({:codex, "default"})
    Ontic.Harness.Models.Catalog.put(:codex, "default", models)
    assert :ok = Ontic.Ontology.Seeds.run!()

    assert {:ok, %{created: created}} =
             Agents.Seeds.activate_starter(
               harness: :codex,
               profile: "default",
               model: first.id
             )

    assert "plain" in created
    assert {:ok, diagnosis} = Runtime.start_session(Agents.get("diagnose"))
    assert %{mode: :ask} = Runtime.Gate.Rows.get(diagnosis)
    assert :ok = Runtime.end_session(diagnosis)
    assert {:ok, thread} = Ontic.Threads.create_standalone(%{agent: "plain"}, by: :owner)
    assert thread.permission == :ask
    assert {:ok, id} = Runtime.start_session(Agents.get("plain"), thread_id: thread.id)
    assert Runtime.Gate.Rows.get(id).thread_id == thread.id
    assert {:error, :unsupported_native_policy} = Runtime.Session.set_permission(id, :run_free)
    assert {:error, :unsupported_native_policy} = Runtime.permission_mode(id, :gate_answered)
    assert Runtime.Gate.Rows.get(id).mode == :ask
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))

    assert :ok =
             Runtime.send_message(
               id,
               "native-1",
               "Use the shell to run printf native-ok. Then use apply_patch to add native-example.txt containing native-ok. Reply with native-ok."
             )

    events = collect(id, [])
    refute File.exists?(marker)
    assert Enum.any?(events, &match?({:message_done, %{role: :assistant}}, &1))
    assert Enum.map_join(events, "", fn {_, e} -> e[:text] || "" end) =~ "native-ok"
    assert %{mode: :ask, mounts: ["ontic"], cwd: cwd} = Runtime.Gate.Rows.get(id)
    assert {:ok, ^cwd} = Ontic.Files.realpath(Ontic.Paths.thread_workdir("chief", thread.id))
    assert File.read!(Path.join(cwd, "native-example.txt")) =~ "native-ok"
    calls = for {:tool_started, %{call_id: call}} <- events, do: call
    assert length(calls) >= 2
    for call <- calls, do: assert(Runtime.Gate.Rows.checked?(id, call))

    # Exercise the deny path without asking a model to run a destructive command.
    row = Runtime.Gate.Rows.get(id)
    credential = Runtime.HookPlan.token(id, row.token_hash)

    env =
      Ontic.Runtime.ChildEnv.native(home, [
        {"ONTIC_GATE_URL", Launch.agent_url() <> "/gate"},
        {"ONTIC_SESSION", id},
        {"ONTIC_GATE_TOKEN", credential}
      ])

    payload =
      Jason.encode!(%{
        hook_event_name: "PreToolUse",
        tool_name: "Bash",
        tool_use_id: "hold-proof",
        tool_input: %{command: "rm /outside/ontic-proof.txt"},
        cwd: cwd
      })

    assert {:ok, {_, 2}} =
             Ontic.Ops.Cmd.run_group(Runtime.HookPlan.path(), [],
               env: env,
               input: payload,
               timeout: 10000
             )

    assert %{status: :pending, class: :delete} =
             Ontic.Repo.get_by!(Ontic.Holds.Hold, session_id: id, kind: :tool)
  end

  defp collect(id, events) do
    receive do
      {:session, ^id, {:event, %{event: {:turn_done, _}}}} -> Enum.reverse(events)
      {:session, ^id, {:event, %{event: {:turn_failed, reason}}}} -> flunk(inspect(reason))
      {:session, ^id, {:event, %{event: event}}} -> collect(id, [event | events])
      {:session, ^id, {:status, :ended}} -> flunk(inspect(events))
    after
      90_000 -> flunk("Timed out waiting for a reply")
    end
  end
end
