defmodule Ontic.Host.BeadworkPathsTest do
  use ExUnit.Case, async: true
  @moduletag :host

  # Each probe is a bare VM that loads no config, so it names the Home defaults
  # itself. The public defaults are a starter host, which runs only the bundled bw.

  @tag spec: "ontic.tools.bw_links_from_bw_url"
  test "a running legacy VM keeps the original tools when PATH changes" do
    root = Ontic.TestTmp.dir!("legacy-tools")

    for version <- ~w(first second), name <- ~w(bw bw-stock bw-url) do
      file = Path.join([root, version, name])
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "")
      File.chmod!(file, 0o700)
    end

    probe = """
    alias Ontic.Bw.Distribution
    Application.put_env(:ontic, :host_defaults, Ontic.TestHostDefaults)
    [first, second] = System.argv()
    System.put_env("PATH", first)
    wrapper = Distribution.executable("bw", [])
    System.put_env("PATH", second)
    true = System.find_executable("bw") == Path.join(second, "bw")
    true = wrapper == Path.join(first, "bw")
    ^wrapper = Distribution.executable("bw", [])
    true = Distribution.provisioner([]) == Path.join(first, "bw-stock")
    true = Distribution.executable("bw-url", []) == Path.join(first, "bw-url")
    """

    args = [
      "-pa",
      Application.app_dir(:ontic, "ebin"),
      "-e",
      probe,
      "--",
      Path.join(root, "first"),
      Path.join(root, "second")
    ]

    assert {_, 0} =
             System.cmd("elixir", args, stderr_to_stdout: true, env: [{"ERL_FLAGS", "+S 2:2"}])
  end

  @tag spec: "ontic.workers.req.local_board"
  @tag spec: "ontic.tools.bw_links_from_bw_url"
  test "neither Git nor Beadwork inherits config redirection from the exec port" do
    root = Ontic.TestTmp.dir!("git-overrides")
    outside = Path.join(root, "outside")
    File.write!(outside, "[user]\n  name = Outside\n")
    fake = Path.join(root, "bw")

    File.write!(fake, """
    #!/bin/sh
    env | grep '^GIT_' | cut -d= -f1
    """)

    File.chmod!(fake, 0o700)

    probe = """
    Application.put_env(:ontic, :host_defaults, Ontic.TestHostDefaults)
    [root] = System.argv()
    System.put_env("PATH", root <> ":" <> System.get_env("PATH"))
    {:ok, _} = Application.ensure_all_started(:erlexec)
    System.delete_env("GIT_UNUSED")
    alias Ontic.Bw.{Provision, CLI}
    {:ok, _} = Provision.git(root, ~w(init -q))
    {:ok, _} = Provision.git(root, ~w(config user.name Inside))
    {:ok, "Inside"} = Provision.git(root, ~w(config --local user.name))
    {:ok, names} = CLI.run(["--help"])
    "GIT_TERMINAL_PROMPT" = String.trim(names)
    """

    args = [
      "-pa",
      Application.app_dir(:ontic, "ebin"),
      "-pa",
      Application.app_dir(:erlexec, "ebin"),
      "-e",
      probe,
      "--",
      root
    ]

    env = [
      {"ERL_FLAGS", "+S 2:2"},
      {"GIT_CONFIG", outside},
      {"GIT_CONFIG_GLOBAL", outside},
      {"GIT_CONFIG_SYSTEM", outside},
      {"GIT_CONFIG_COUNT", "1"},
      {"GIT_CONFIG_KEY_0", "user.name"},
      {"GIT_CONFIG_VALUE_0", "Injected"},
      {"GIT_UNUSED", "stale"}
    ]

    assert {_, 0} = System.cmd("elixir", args, stderr_to_stdout: true, env: env)
    assert File.read!(outside) == "[user]\n  name = Outside\n"
  end
end
