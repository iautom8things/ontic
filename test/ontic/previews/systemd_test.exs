defmodule Ontic.Previews.SystemdTest do
  use ExUnit.Case, async: true

  @moduletag :ops

  alias Ontic.Previews.Systemd

  @tag spec: "ontic.worktrees.preview_apart"
  test "a preview gets its own network, an empty home and no other checkout" do
    argv = Systemd.argv(2, 4862, "/srv/dev/app-x", "/srv/dev/app/.git", "/srv/dev/app/.git/log")

    for flag <-
          ~w(PrivateNetwork=yes ProtectHome=tmpfs ProtectSystem=strict NoNewPrivileges=yes) ++
            ["TemporaryFileSystem=/run /srv"],
        do: assert(flag in argv)

    assert "--socket-property=ListenStream=127.0.0.1:4862" in argv

    # Nothing else of the home shows, and only the worktree takes writes.
    assert ["BindPaths=/srv/dev/app-x " <> notify] =
             Enum.filter(argv, &String.starts_with?(&1, "BindPaths="))

    assert notify =~ ~r{\A\S*/systemd/notify\z}
    [shown] = Enum.filter(argv, &String.starts_with?(&1, "BindReadOnlyPaths="))
    assert "BindReadOnlyPaths=/srv/dev/app/.git /srv/dev/app-x/.git " <> _tools = shown
    refute shown =~ ~r{\.(ssh|aws|config|claude|codex|hex)}
  end

  test "a unit's state is the preview's, and one that is stopping is none" do
    block = "Id=ontic-preview-3.service\nDescription=/w/app-x\nActiveState="

    assert [%{slot: 3, path: "/w/app-x", state: :starting}] = Systemd.parse(block <> "activating")
    assert [%{state: :ready}] = Systemd.parse(block <> "active")
    assert [%{state: :failed}] = Systemd.parse(block <> "failed")
    assert [] = Systemd.parse(block <> "deactivating")
  end
end
