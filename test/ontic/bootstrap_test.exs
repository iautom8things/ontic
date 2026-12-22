defmodule Ontic.BootstrapTest do
  # Outside-Phoenix preflight state reconciliation, crash-restart idempotency,
  # atomic mode-0600 files under a mode-0700 config directory, race-safe
  # atomic directory locks, fail-closed secret & DB checks, and OTP -extra CLI
  # execution.
  use Ontic.DataCase, async: true

  @moduletag :ops

  import Bitwise

  alias Ontic.{Bootstrap, TestTmp}
  alias Ontic.Instances.Config

  defp mode(path), do: File.stat!(path).mode &&& 0o777

  @tag spec: "ontic.deploy.req.bootstrap_preflight"
  test "empty install creates mode-0700 dir and mode-0600 starter files, and survives interruption at every step" do
    root = TestTmp.dir!("bootstrap-empty")
    config_dir = Path.join(root, "ontic")

    assert {:ok, first} = Bootstrap.preflight(config_dir: config_dir, db_self_id: nil)
    assert first.state == :empty
    assert first.needs_migrate? == true
    assert {:ok, _} = Ecto.UUID.cast(first.id)

    assert mode(config_dir) == 0o700

    for name <- ~w(instance secret_key_base ops.key .bootstrap-journal.json) do
      path = Path.join(config_dir, name)
      assert File.regular?(path), "expected #{name} to exist"
      assert mode(path) == 0o600
    end

    assert {:ok, parsed} = Config.read(Path.join(config_dir, "instance"), "/nonexistent")
    assert parsed.id == first.id
    assert parsed.seed_set == :starter
    assert parsed.enabled_harnesses == [:claude, :codex, :antigravity, :grok]
    assert parsed.domains == [:personal]
    assert parsed.tailnet_opt_in == false
    assert parsed.default_domain_focus == :personal

    secret_before = File.read!(Path.join(config_dir, "secret_key_base"))
    ops_before = File.read!(Path.join(config_dir, "ops.key"))

    # Interrupted BEFORE migrate (instance written, DB still has no self row): resumes with same id and secrets
    assert {:ok, resumed} = Bootstrap.preflight(config_dir: config_dir, db_self_id: nil)
    assert resumed.state == :resumed_pending_migrate
    assert resumed.id == first.id
    assert resumed.needs_migrate? == true
    assert File.read!(Path.join(config_dir, "secret_key_base")) == secret_before
    assert File.read!(Path.join(config_dir, "ops.key")) == ops_before

    # Interrupted AFTER journal written, BEFORE instance written: reuses exact journal UUID
    File.rm!(Path.join(config_dir, "instance"))
    assert {:ok, reused} = Bootstrap.preflight(config_dir: config_dir, db_self_id: nil)
    assert reused.state == :empty
    assert reused.id == first.id
    assert File.read!(Path.join(config_dir, "secret_key_base")) == secret_before
    assert File.read!(Path.join(config_dir, "ops.key")) == ops_before

    # After migration completes, mark_migrated! seals the journal and matched preflight tightens permissive instance mode
    assert :ok = Bootstrap.mark_migrated!(config_dir, first.id)
    File.chmod!(Path.join(config_dir, "instance"), 0o644)

    assert {:ok, matched} = Bootstrap.preflight(config_dir: config_dir, db_self_id: first.id)
    assert matched.state == :matched
    assert matched.id == first.id
    assert matched.needs_migrate? == false
    assert matched.files_written == []
    assert mode(Path.join(config_dir, "instance")) == 0o600
    assert File.read!(Path.join(config_dir, "secret_key_base")) == secret_before
    assert File.read!(Path.join(config_dir, "ops.key")) == ops_before

    # Matched state repairs a deleted ops.key without touching secret_key_base or instance id
    File.rm!(Path.join(config_dir, "ops.key"))
    assert {:ok, repaired} = Bootstrap.preflight(config_dir: config_dir, db_self_id: first.id)
    assert repaired.state == :matched
    assert repaired.files_written == ["ops.key"]
    assert mode(Path.join(config_dir, "ops.key")) == 0o600
    assert File.read!(Path.join(config_dir, "secret_key_base")) == secret_before

    # Distinguishes lost_config, lost_db, and identity_mismatch without silently minting a second identity
    db_id = Ecto.UUID.generate(version: 7)
    other_id = Ecto.UUID.generate(version: 7)
    lost_cfg_dir = Path.join(root, "lost-config")

    assert {:error, {:lost_config, %{db_id: ^db_id}}} =
             Bootstrap.preflight(config_dir: lost_cfg_dir, db_self_id: db_id)

    assert {:ok, %{state: :recovered_config, id: ^db_id}} =
             Bootstrap.preflight(
               config_dir: lost_cfg_dir,
               db_self_id: db_id,
               recover_config: true
             )

    assert {:error, {:lost_db, %{config_id: ^db_id}}} =
             Bootstrap.preflight(config_dir: lost_cfg_dir, db_self_id: nil)

    assert {:error, {:identity_mismatch, %{config_id: ^db_id, db_id: ^other_id}}} =
             Bootstrap.preflight(
               config_dir: lost_cfg_dir,
               db_self_id: other_id,
               recover_config: true
             )
  end

  @tag spec: "ontic.deploy.req.bootstrap_preflight"
  test "enforces live-PID lock immunity, race-safe stale reclamation, secret read protection, and option validation" do
    root = TestTmp.dir!("bootstrap-lock")
    config_dir = Path.join(root, "ontic")
    File.mkdir_p!(config_dir)

    lock_dir = Path.join(config_dir, ".bootstrap.lock.d")
    File.mkdir_p!(lock_dir)
    old_time = DateTime.add(DateTime.utc_now(), -36_000, :second)

    # Even 10 hours old, a live PID lock is NEVER reclaimed
    File.write!(
      Path.join(lock_dir, "owner.deadbeef00000001.json"),
      Jason.encode!(%{
        "pid" => 999_999,
        "token" => "deadbeef00000001",
        "started_at" => DateTime.to_iso8601(old_time)
      })
    )

    assert {:error, :locked} =
             Bootstrap.preflight(
               config_dir: config_dir,
               db_self_id: nil,
               now: DateTime.utc_now(),
               stale_lock_seconds: 1,
               pid_alive?: fn 999_999 -> true end
             )

    refute File.exists?(Path.join(config_dir, "instance"))

    # Deterministic TOCTOU interleaving: contender B reads the dead PID and pauses
    # BEFORE unlinking; contender A reclaims the dead lock and acquires a live lock;
    # B resumes and MUST fail with :locked without disturbing A's live lock.
    parent = self()

    contender_b =
      Task.async(fn ->
        Bootstrap.acquire_external_lock(config_dir,
          owner_pid: 200_002,
          pid_alive?: fn
            999_999 ->
              send(parent, :b_inspected_dead_pid)

              receive do
                :resume_b -> false
              after
                5_000 -> false
              end

            200_001 ->
              true

            _ ->
              true
          end
        )
      end)

    assert_receive :b_inspected_dead_pid, 2_000

    assert {:ok, winner_token} =
             Bootstrap.acquire_external_lock(config_dir,
               owner_pid: 200_001,
               pid_alive?: fn
                 999_999 -> false
                 _ -> true
               end
             )

    send(contender_b.pid, :resume_b)
    assert {:error, :locked} = Task.await(contender_b, 5_000)

    # A's live lock is still intact (and no leftover stage dirs remain)
    assert File.regular?(Path.join(lock_dir, "owner.#{winner_token}.json"))
    assert Path.wildcard(Path.join(config_dir, ".bootstrap.stage.*")) == []

    # Preflight runs under matching lock_token and rejects wrong lock_token
    assert {:error, :lock_token_mismatch} =
             Bootstrap.preflight(config_dir: config_dir, db_self_id: nil, lock_token: "wrong")

    assert {:ok, %{state: :empty}} =
             Bootstrap.preflight(
               config_dir: config_dir,
               db_self_id: nil,
               lock_token: winner_token
             )

    assert :ok = Bootstrap.release_external_lock(config_dir, winner_token)
    refute File.exists?(lock_dir)

    # Parallel contenders racing on a fresh dead lock also yield exactly one winner
    File.mkdir_p!(lock_dir)

    File.write!(
      Path.join(lock_dir, "owner.deadbeef00000002.json"),
      Jason.encode!(%{
        "pid" => 999_999,
        "token" => "deadbeef00000002",
        "started_at" => DateTime.to_iso8601(old_time)
      })
    )

    results =
      1..4
      |> Task.async_stream(
        fn idx ->
          Bootstrap.acquire_external_lock(config_dir,
            owner_pid: 100_000 + idx,
            pid_alive?: fn
              999_999 -> false
              _ -> true
            end
          )
        end,
        max_concurrency: 4
      )
      |> Enum.map(fn {:ok, res} -> res end)

    winners = Enum.filter(results, &match?({:ok, _}, &1))
    losers = Enum.filter(results, &(&1 == {:error, :locked}))
    assert length(winners) == 1
    assert length(losers) == 3

    [{:ok, race_token}] = winners
    assert :ok = Bootstrap.release_external_lock(config_dir, race_token)
    refute File.exists?(lock_dir)

    # Non-:enoent secret read error (chmod 0000) and symlink secrets fail closed without rotating!
    unreadable_dir = Path.join(root, "unreadable")
    File.mkdir_p!(unreadable_dir)
    secret_path = Path.join(unreadable_dir, "secret_key_base")
    File.write!(secret_path, "keep-this-exact-secret\n")
    File.chmod!(secret_path, 0o000)

    on_exit(fn ->
      _ = File.chmod(secret_path, 0o600)
    end)

    assert {:error, {:secret_read_error, ^secret_path, :eacces}} =
             Bootstrap.preflight(config_dir: unreadable_dir, db_self_id: nil)

    File.chmod!(secret_path, 0o600)
    assert File.read!(secret_path) == "keep-this-exact-secret\n"

    # Symlink secret file is refused without modifying link or target
    sym_secret_dir = Path.join(root, "sym-secret")
    File.mkdir_p!(sym_secret_dir)
    target_file = Path.join(root, "outside-secret")
    File.write!(target_file, "outside\n")
    File.ln_s!(target_file, Path.join(sym_secret_dir, "ops.key"))

    assert {:error, {:invalid_secret_file, _, :symlink}} =
             Bootstrap.preflight(config_dir: sym_secret_dir, db_self_id: nil)

    # Invalid options fail BEFORE writing any journal or secret file
    bad_opt_dir = Path.join(root, "bad-opts")

    assert {:error, {:invalid_option, :domains, _}} =
             Bootstrap.preflight(config_dir: bad_opt_dir, domains: [])

    refute File.exists?(bad_opt_dir)

    # Symlink config dir is refused
    real_target = Path.join(root, "real")
    link_dir = Path.join(root, "symlink-config")
    File.mkdir_p!(real_target)
    File.ln_s!(real_target, link_dir)

    assert {:error, {:symlink_config_dir, ^link_dir}} =
             Bootstrap.preflight(config_dir: link_dir, db_self_id: nil)

    # CLI dispatcher handles lock -> preflight -> mark-migrated -> unlock
    cfg = Path.join(root, "cli-cfg")
    assert {:ok, ["token=" <> token]} = Bootstrap.dispatch_cli(["lock", "--config-dir", cfg])

    assert {:ok, ["state=empty", "id=" <> id, "needs_migrate=true"]} =
             Bootstrap.dispatch_cli(["preflight", "--config-dir", cfg, "--lock-token", token])

    assert {:ok, []} =
             Bootstrap.dispatch_cli([
               "mark-migrated",
               "--config-dir",
               cfg,
               "--lock-token",
               token,
               "--id",
               id
             ])

    assert {:ok, []} = Bootstrap.dispatch_cli(["unlock", "--config-dir", cfg, "--token", token])
  end
end
