defmodule Ontic.Runtime.Gate.RunFreeSigningTest do
  # Verifies Ontic's signed ONTIC_GATE_MODE=run_free attestation and gate-ask
  # revocation markers match warden/internal/ontic/run_free.go byte-for-byte.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.Ops.Key
  alias Ontic.Projects.Project
  alias Ontic.Runtime
  alias Ontic.Runtime.Gate.RunFree
  alias Ontic.Runtime.Launch
  alias Ontic.Runtime.Session, as: SessionProcess

  setup %{fake: fake} do
    paths = Ontic.Env.fetch!(Ontic.Paths)
    config_dir = Path.join(fake.root, "config")
    File.mkdir_p!(config_dir)
    put_env(Ontic.Paths, Keyword.put(paths, :config, config_dir))
    %{config_dir: config_dir}
  end

  defp write_ops_key!(config_dir, contents) do
    path = Path.join(config_dir, "ops.key")
    File.write!(path, contents)
    File.chmod!(path, 0o600)
    path
  end

  defp fresh_run_free_agent! do
    suffix = System.unique_integer([:positive])

    {:ok, project} =
      Ontic.Projects.create(:owner, %{
        name: "Run free signing #{suffix}",
        slug: "rf-sign-#{suffix}",
        domain: :personal
      })

    {:ok, %{agent: agent}} =
      Ontic.Agents.create(:owner, %{
        slug: "rf-agent-#{suffix}",
        name: "RF Agent #{suffix}",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :run_free
      })

    %{project: project, agent: agent}
  end

  @tag spec: "ontic.runtime.session.req.launch_env"
  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  test "sign/4 and revocation_marker_name/1 match warden/internal/ontic/run_free.go byte-for-byte" do
    # Reference vectors verified against warden/internal/ontic/run_free.go:
    #   SignGateMode([]byte(opsKey), session, token, "run_free")
    #   RevocationMarkerName(session) -> hex.EncodeToString(sha256(session)[:16])
    vectors = [
      %{
        ops_key: "test-ontic-ops-key-material-64chars\n",
        session_id: "s-rf-1",
        token: "tok-7f3a9c",
        expected_sig: "CWAWYFWXUso8DKF7cy1mzG2Wb9BZurLO73YQzZ9ILsQ",
        expected_marker: "be3f620abc0e4210769ea624e92864f8"
      },
      %{
        ops_key: "  my-secret-key \t\n",
        session_id: "019b1234-5678-7abc-8def-0123456789ab",
        token: "mcp-bearer-token-xyz",
        expected_sig: "SZRBdXDkDjg-DQtxxX-VF-IDmw4ISa4kTkVovKS6cwg",
        expected_marker: "67e9cc9f9ef6f88ff625e8157f5bcbe1"
      }
    ]

    for v <- vectors do
      assert RunFree.sign(v.ops_key, v.session_id, v.token) == v.expected_sig
      assert RunFree.revocation_marker_name(v.session_id) == v.expected_marker
      assert byte_size(RunFree.revocation_marker_name(v.session_id)) == 32
    end

    # Empty / whitespace inputs return nil (fail closed).
    assert RunFree.sign("", "s-1", "tok-1") == nil
    assert RunFree.sign("   \n", "s-1", "tok-1") == nil
    assert RunFree.sign("key", "", "tok-1") == nil
    assert RunFree.sign("key", "s-1", "") == nil
    assert RunFree.sign("key", "s-1", "tok-1", "") == nil
  end

  @tag spec: "ontic.runtime.session.req.launch_env"
  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  test "Launch.build/3 emits signed ONTIC_GATE_MODE=run_free only for :run_free with valid ops.key",
       %{config_dir: config_dir, fake: fake} do
    ops_key = "test-ontic-ops-key-material-64chars\n"
    write_ops_key!(config_dir, ops_key)
    assert Key.path() == Path.join(config_dir, "ops.key")

    version = %{
      harness: :claude,
      model: "opus",
      profile: "personal",
      permission: :run_free,
      instructions: "Be brief."
    }

    session = %{id: "s-rf-1", kind: :chat, token: "tok-7f3a9c"}
    project = %Project{slug: "rf-proj"}

    {:ok, launch} = Launch.build(version, session, project)
    env = Map.new(launch.env)

    assert env["ONTIC_SESSION"] == "s-rf-1"
    assert env["ONTIC_MCP_TOKEN"] == "tok-7f3a9c"
    assert env["ONTIC_GATE_MODE"] == "run_free"
    assert env["ONTIC_GATE_MODE_SIG"] == "CWAWYFWXUso8DKF7cy1mzG2Wb9BZurLO73YQzZ9ILsQ"

    # The raw ops.key must never leak into env or inspect output.
    refute Enum.any?(launch.env, fn {_k, v} ->
             is_binary(v) and String.contains?(v, String.trim(ops_key))
           end)

    refute inspect(launch) =~ String.trim(ops_key)

    # Non-:run_free permissions emit neither env var.
    for perm <- [:ask, :gate_answered, nil] do
      {:ok, other} = Launch.build(%{version | permission: perm}, session, project)
      refute List.keymember?(other.env, "ONTIC_GATE_MODE", 0)
      refute List.keymember?(other.env, "ONTIC_GATE_MODE_SIG", 0)
    end

    # Empty or whitespace-only ops.key fails closed.
    write_ops_key!(config_dir, "   \n")
    {:ok, empty_key} = Launch.build(version, session, project)
    refute List.keymember?(empty_key.env, "ONTIC_GATE_MODE", 0)
    refute List.keymember?(empty_key.env, "ONTIC_GATE_MODE_SIG", 0)

    # Symlinked ops.key fails closed (matching warden's O_NOFOLLOW check).
    real_key = Path.join(fake.root, "real-ops.key")
    File.write!(real_key, ops_key)
    File.rm!(Key.path())
    File.ln_s!(real_key, Key.path())
    {:ok, sym_key} = Launch.build(version, session, project)
    refute List.keymember?(sym_key.env, "ONTIC_GATE_MODE", 0)
    refute List.keymember?(sym_key.env, "ONTIC_GATE_MODE_SIG", 0)

    # Missing ops.key fails closed.
    File.rm!(Key.path())
    {:ok, missing_key} = Launch.build(version, session, project)
    refute List.keymember?(missing_key.env, "ONTIC_GATE_MODE", 0)
    refute List.keymember?(missing_key.env, "ONTIC_GATE_MODE_SIG", 0)

    # strip_env removes both entries while preserving :clear and other vars.
    assert RunFree.strip_env([
             :clear,
             {"ONTIC_SESSION", "s-1"},
             {"ONTIC_GATE_MODE", "run_free"},
             {"ONTIC_GATE_MODE_SIG", "sig"}
           ]) == [:clear, {"ONTIC_SESSION", "s-1"}]
  end

  @tag spec: "ontic.runtime.floor.live_permission"
  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  test "live session creates gate-ask revocation marker on :ask downgrade and removes it on toggle-back or end",
       %{config_dir: config_dir} do
    ops_key = "live-session-ops-key-98765\n"
    write_ops_key!(config_dir, ops_key)

    %{agent: agent} = fresh_run_free_agent!()
    id = start!(agent)
    await_event(id, {:session_started, _})

    # Verify the live session launched with signed ONTIC_GATE_MODE=run_free.
    pid = Runtime.whereis(id)
    env = Map.new(:sys.get_state(pid).launch.env)
    assert env["ONTIC_GATE_MODE"] == "run_free"
    assert env["ONTIC_GATE_MODE_SIG"] == RunFree.sign(ops_key, id, env["ONTIC_MCP_TOKEN"])

    marker = RunFree.revocation_path(id)
    assert marker == Path.join([config_dir, "gate-ask", RunFree.revocation_marker_name(id)])
    refute File.exists?(marker)

    # Downgrade to :ask creates the revocation marker immediately.
    assert {:ok, :ask} = SessionProcess.set_permission(id, :ask)
    assert_receive {:session, ^id, {:mode, :ask}}
    assert File.regular?(marker)
    assert Bitwise.band(File.stat!(marker).mode, 0o777) == 0o600

    # Toggle back to Run free (gate_answered) removes the revocation marker.
    assert {:ok, :gate_answered} = SessionProcess.set_permission(id, :run_free)
    assert_receive {:session, ^id, {:mode, :gate_answered}}
    refute File.exists?(marker)

    # Downgrade again, then end the session: cleanup removes the marker.
    assert {:ok, :ask} = SessionProcess.set_permission(id, :ask)
    assert_receive {:session, ^id, {:mode, :ask}}
    assert File.regular?(marker)

    {_pid, ref} = monitor!(id)
    assert :ok = Runtime.end_session(id)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    refute File.exists?(marker)
  end

  @tag spec: "ontic.runtime.floor.live_permission"
  test "reap_crashed_session removes any leftover gate-ask revocation marker",
       %{config_dir: config_dir} do
    ops_key = "reap-ops-key-12345\n"
    write_ops_key!(config_dir, ops_key)

    %{agent: agent} = fresh_run_free_agent!()
    id = start!(agent)
    await_event(id, {:session_started, _})

    assert {:ok, :ask} = SessionProcess.set_permission(id, :ask)
    assert_receive {:session, ^id, {:mode, :ask}}
    marker = RunFree.revocation_path(id)
    assert File.regular?(marker)

    # An abrupt kill bypasses finish/1. Gate.Rows reaps the session in the
    # background and announces :ended once the marker is gone.
    {pid, ref} = monitor!(id)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    await_status(id, :ended)
    refute File.exists?(marker)

    # A second reap of the ended session still removes a leftover marker.
    assert :ok = RunFree.revoke(id)
    assert File.regular?(marker)
    assert :ok = Runtime.reap_crashed_session(id, :crashed)
    refute File.exists?(marker)
  end
end
