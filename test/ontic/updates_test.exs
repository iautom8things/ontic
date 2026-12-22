defmodule Ontic.UpdatesTest do
  use ExUnit.Case, async: true
  alias Ontic.Updates
  alias Ontic.Updates.{Host, Starter}

  @moduletag :ops
  @moduletag spec: "ontic.deploy.req.in_app_update"

  setup do
    Ontic.TestEnv.mark_async()
  end

  def current,
    do: %{
      version: "0.1.0",
      mode: :source,
      sha: "ab123456",
      full_sha: String.duplicate("ab", 20),
      built_at: nil
    }

  def check(%{owner: owner}) do
    send(owner, {:checking, self()})

    receive do
      :fail -> {:error, :manifest}
    end
  end

  def check(%{mode: :starter}), do: {:error, :no_bundle}
  def check(_), do: %{id: "next", label: "Next", notes: ["A faster search"]}
  def quiet, do: %{quiet: true}
  def start(_, %{id: "next"}), do: {:ok, :job}
  def recover(%{mode: :starter}), do: :installed
  def progress(:installed), do: :updated
  def progress(:job), do: {:error, :rolled_back}

  test "a pinned request survives the page and reports a rollback" do
    topic = "updates:#{System.unique_integer()}"
    Phoenix.PubSub.subscribe(Ontic.PubSub, topic)
    server = start_supervised!({Updates, provider: __MODULE__, name: nil, topic: topic, poll: 20})
    Ontic.TestEnv.put(:updates_server, server)
    refute Application.get_env(:ontic, :updates_server) == server
    assert Updates.current() == current()
    Updates.check()
    assert_receive {:updates, %{phase: :checking}}

    assert_receive {:updates,
                    %{phase: :available, checked_at: %DateTime{}, quiet: %{quiet: true}} =
                      snapshot}

    assert [
             %{title: "In this update", groups: [%{items: ["A faster search"]}]},
             %{title: "Unreleased"} | _
           ] = Updates.changelog(snapshot)

    Updates.apply_update("stale")
    assert Updates.snapshot().phase == :available
    Updates.apply_update("next")
    Updates.apply_update("next")
    assert_receive {:updates, %{phase: :building}}
    assert_receive {:updates, %{phase: :failed, error: :rolled_back}}
    refute Updates.snapshot().target
  end

  test "empty starter checks stay healthy and preserve recovered success" do
    topic = "updates:#{System.unique_integer()}"
    Phoenix.PubSub.subscribe(Ontic.PubSub, topic)
    server = start_supervised!({Updates, provider: __MODULE__, name: nil, topic: topic})
    :sys.replace_state(server, &put_in(&1.snapshot.current.mode, :starter))
    send(server, :background)
    assert_receive {:updates, %{phase: :idle, error: nil, checked_at: checked}}
    send(server, :recover)
    assert_receive {:updates, %{phase: :updated}}
    send(server, :background)
    assert_receive {:updates, %{phase: :updated, checked_at: next}} when next != checked
    Updates.check(server)
    assert_receive {:updates, %{phase: :idle, error: nil}}
    refute_received {:updates, %{phase: :failed}}
  end

  test "starter candidate, receipt expiry, and recovery rules enforce target reader and platform" do
    installed = %{"platform" => "linux", "reader" => 3}
    manifest = Map.merge(installed, %{"reader" => 4, "sha256" => "digest", "notes" => ["New"]})
    assert %{id: "digest", notes: ["New"]} = Starter.candidate(manifest, installed)
    refute Starter.candidate(manifest, manifest)

    assert {:error, :manifest} =
             Starter.candidate(manifest, %{installed | "platform" => "darwin"})

    receipt = %{
      "status" => "restarting",
      "target_reader" => 4,
      "previous_reader" => 3,
      "target_sha256" => "digest"
    }

    now = System.os_time(:second)

    assert Starter.match_receipt(Map.put(receipt, "started_at", now), 4) ==
             {:ok, "digest", :restarting}

    assert Starter.match_receipt(Map.put(receipt, "started_at", now - 301), 3) ==
             {:ok, "digest", {:error, :interrupted}}

    assert Starter.match_receipt(%{receipt | "status" => "updated"}, 4) ==
             {:ok, "digest", :updated}

    refute Starter.match_receipt(%{receipt | "status" => "updated"}, 3)

    assert Starter.match_receipt(%{receipt | "status" => "failed"}, 3) ==
             {:ok, "digest", {:error, :rolled_back}}

    assert [%{title: "1.1", groups: [%{title: "Added", items: ["New tools"]}]}] =
             Updates.parse("# Changes\n## 1.1\n### Added\n- New\n  tools")
  end

  test "manual rollback cannot replay a verified source receipt" do
    sha = current().full_sha
    old = String.duplicate("cd", 20)

    dir = Ontic.TestTmp.dir!("receipt")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))
    id = Ecto.UUID.generate()
    attempt = Path.join([dir, "ship", "attempts", id])
    File.mkdir_p!(attempt)
    File.write!(Path.join(dir, "ship/ui-update"), id)

    receipt = %{
      version: 1,
      deploy_id: id,
      phase: "finished",
      outcome: "verified",
      code: 0,
      target_sha: sha,
      prev_sha: String.slice(old, 0, 8)
    }

    write = fn attrs ->
      File.write!(Path.join(attempt, "state.json"), Jason.encode!(Map.merge(receipt, attrs)))
    end

    previous = %{current() | full_sha: old}
    write.(%{phase: "verifying", outcome: nil, code: nil})
    job = Host.recover(previous)
    assert Host.progress(job) == :verifying
    write.(%{})
    assert Host.recover(current()) |> Host.progress() == :updated
    refute Host.recover(previous)
    refute Host.progress(job) == :updated
    write.(%{code: 1})
    refute Host.recover(current()) |> Host.progress() == :updated
    write.(%{outcome: "rolled_back", code: 3})
    assert Host.recover(previous) |> Host.progress() == {:error, :rolled_back}
  end

  test "missing and corrupt starter archives fail verification" do
    root = Ontic.TestTmp.dir!("bundle")
    update = Path.join(root, "update")
    File.mkdir_p!(update)
    File.mkdir_p!(Path.join(root, "share"))

    File.write!(
      Path.join(root, "share/reader.json"),
      Jason.encode!(%{reader: 1, platform: "linux"})
    )

    archive = Path.join(update, "release.tar.gz")
    digest = :crypto.hash(:sha256, "release") |> Base.encode16(case: :lower)

    File.write!(
      Path.join(update, "update.json"),
      Jason.encode!(%{reader: 2, platform: "linux", sha256: digest})
    )

    for args <- [
          ~w(genrsa -out signing.pem 2048),
          ~w(rsa -in signing.pem -pubout -out update.pem),
          ~w(dgst -sha256 -sign signing.pem -out update.sig update.json)
        ] do
      assert {_, 0} = System.cmd("openssl", args, cd: update, stderr_to_stdout: true)
    end

    key = Path.join(update, "update.pem")
    assert {:error, :manifest} = Starter.check(root, root, key)
    File.write!(archive, "corrupt")
    assert {:error, :manifest} = Starter.check(root, root, key)
    File.write!(archive, "release")
    assert %{id: ^digest, reader: 2} = Starter.check(root, root, key)
  end

  test "source updates need the controller, clean tracked main, and default ship concurrency" do
    dir = Ontic.TestTmp.dir!("checkout")
    assert {:error, :controller} = Host.prerequisites(dir, dir)
    controller = Path.join(dir, ".local/lib/ontic-deploy/current")
    File.mkdir_p!(controller)
    markers = ~w(ui-update-v1 deploy-hold-v1 overlay-v1)
    Enum.each(markers, &File.touch!(Path.join(controller, &1)))

    for marker <- markers do
      File.rm!(Path.join(controller, marker))
      assert {:error, :controller} = Host.prerequisites(dir, dir), marker
      File.touch!(Path.join(controller, marker))
    end

    git = fn args -> assert {_, 0} = System.cmd("git", args, cd: dir) end
    git.(~w(init -q -b topic))
    assert {:error, :branch} = Host.prerequisites(dir, dir)
    git.(~w(symbolic-ref HEAD refs/heads/main))
    git.(["config", "ontic.overlay", "/overlay"])
    assert {:error, :controller} = Host.prerequisites(dir, dir)
    File.touch!(Path.join(controller, "overlay-v2"))
    File.touch!(Path.join(dir, "screenshot.png"))
    assert :ok = Host.prerequisites(dir, dir)
    git.(~w(add screenshot.png))
    assert {:error, :dirty} = Host.prerequisites(dir, dir)

    vars = Map.new(~w(GOPATH GOMODCACHE GOCACHE GIT_EDITOR GIT_PAGER PHX_SERVER), &{&1, "value"})
    assert [:clear | env] = Host.build_env(vars)
    env_map = Map.new(env)
    assert Map.take(env_map, Map.keys(vars)) == Map.take(vars, ~w(GOPATH GOMODCACHE GOCACHE))
    refute Map.has_key?(env_map, "TEST_ARGS")
    refute Map.has_key?(env_map, "PARTITIONS")
    refute Map.has_key?(env_map, "MAX_CASES")
  end
end
