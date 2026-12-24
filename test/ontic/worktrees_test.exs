defmodule Ontic.WorktreesTest do
  use ExUnit.Case, async: true

  @moduletag :ops

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Worktrees

  setup do: Ontic.TestEnv.mark_async()

  @tag spec: "ontic.workers.worktree_made_by_wt_or_git"
  test "worktree commands use the repo tools and leave the release behind" do
    root = Ontic.TestTmp.dir!("release")
    erts = Path.join(root, "erts-16.2/bin")
    bin = Path.join(root, "bin")

    for dir <- [erts, bin] do
      File.mkdir_p!(dir)
      fake = Path.join(dir, "sh")
      File.write!(fake, "#!/bin/sh\nexit 42\n")
      File.chmod!(fake, 0o755)
    end

    put_env(Worktrees,
      env: [
        {"HOME", root},
        {"ONTIC_LANE", "scratch"},
        {"GIT_AUTHOR_NAME", "Tester"},
        {"RELEASE_ROOT", root},
        {"RELEASE_VSN", "1"},
        {"ROOTDIR", root},
        {"BINDIR", erts},
        {"PROGNAME", "erl"},
        {"EMU", "beam"},
        {"ERL_FLAGS", "-bad"},
        {"MIX_ENV", "prod"}
      ]
    )

    check = ~S"""
    if env | grep -Eq '^(ROOTDIR=|BINDIR=|EMU=|PROGNAME=|RELEASE_|ERL_|MIX_)'; then exit 1; fi
    printf '%s' "$HOME $ONTIC_LANE $GIT_AUTHOR_NAME $PATH"
    """

    put_env(:service_path, "#{erts}:#{bin}:/usr/bin:/bin")

    expected =
      "#{root} scratch Tester " <> Ontic.Runtime.Launch.augmented_path("/usr/bin:/bin", root)

    assert {:ok, ^expected} = Worktrees.run("probe", "sh", ["-c", check], root)
  end
end
