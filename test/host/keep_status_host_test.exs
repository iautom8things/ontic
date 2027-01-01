defmodule Ontic.Host.KeepStatusHostTest do
  # bin/ontic keep status against an HTTP server that answers as /ops/keep does, since a teardown
  # script goes by the code it ends with.
  use ExUnit.Case, async: false

  @moduletag :host
  @moduletag spec: "ontic.platform.copy_keep_status"

  @cli Path.expand("../../bin/ontic", __DIR__)
  @base %{
    "state" => "copying",
    "to" => ["studio"],
    "left" => %{"files" => 3, "bytes" => 12_000_000, "records" => 1},
    "waits" => ["1 session still busy."],
    "lost" => [],
    "gone" => 0,
    "looking" => false
  }

  setup do
    home = Ontic.TestTmp.dir!("keep-status")
    config = Path.join(home, ".config/ontic")
    File.mkdir_p!(config)
    File.write!(Path.join(config, "ops.key"), "letmein\n")
    answers = start_supervised!({Agent, fn -> [] end})

    plug = fn conn, _opts ->
      ["Bearer letmein"] = Plug.Conn.get_req_header(conn, "authorization")
      "/ops/keep" = conn.request_path
      %{"since" => since} = Plug.Conn.fetch_query_params(conn).query_params
      {:ok, _time, 0} = DateTime.from_iso8601(since)

      answer =
        Agent.get_and_update(answers, fn
          [last] -> {last, [last]}
          [next | rest] -> {next, rest}
        end)

      case answer do
        :away -> Plug.Conn.send_resp(conn, 503, "")
        map -> Plug.Conn.send_resp(conn, 200, Jason.encode!(Map.merge(@base, map)))
      end
    end

    server = start_supervised!({Bandit, plug: plug, ip: :loopback, port: 0, startup_log: false})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    File.write!(Path.join(config, "instance"), Jason.encode!(%{agent_port: port}))
    {:ok, home: home, answers: answers}
  end

  defp keep(ctx, answers, args \\ []) do
    Agent.update(ctx.answers, fn _old -> answers end)
    env = [{"HOME", ctx.home}] ++ for name <- ~w(CONFIG STATE DATA), do: {"XDG_#{name}_HOME", nil}
    System.cmd(@cli, ["keep", "status" | args], env: env, stderr_to_stdout: true)
  end

  test "the code says whether the machine can be torn down", ctx do
    assert {"Safe to tear down. studio has all of it.\nFiles that Git ignores" <> _, 0} =
             keep(ctx, [%{"state" => "safe"}])

    lost = %{"state" => "would_lose", "lost" => ["1 stash in /srv/birch."], "gone" => 2}
    assert {text, 2} = keep(ctx, [lost])
    assert text =~ "Would lose:\n  1 stash in /srv/birch.\n2 files were already deleted"
    assert {text, 1} = keep(ctx, [%{}])
    assert text == "Copying. 3 files and 1 records left, 12 MB.\n  1 session still busy.\n"

    assert {"This machine is not being prepared" <> _, 1} =
             keep(ctx, [%{"state" => "off"}], ["--wait"])

    assert {"ontic: Ontic does not answer" <> _, 1} = keep(ctx, [:away])
  end

  test "an older look at Git is no answer, also without --wait", ctx do
    assert {text, 2} = keep(ctx, [%{"looking" => true}, %{"state" => "would_lose"}])
    assert text == "Would lose:\n"
  end

  @tag timeout: 60_000
  test "--wait goes on while it copies, also over a restart", ctx do
    assert {text, 0} = keep(ctx, [%{}, :away, %{"state" => "safe"}], ["--wait"])
    assert text =~ "1 session still busy.\nSafe to tear down."
  end
end
