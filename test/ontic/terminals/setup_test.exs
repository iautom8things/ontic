defmodule Ontic.Terminals.SetupTest do
  use ExUnit.Case, async: true

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.Terminals.Setup

  @moduletag :runtime
  @moduletag spec: "ontic.terminals.setup"

  setup do: Ontic.TestEnv.mark_async()

  defp card(facts),
    do: Setup.card("harbor", Map.merge(%{tmux: nil, os: {:unix, :linux}, release: ""}, facts))

  test "each system gets the command of its own package manager" do
    for {release, command} <- [
          {"NAME=\"Ubuntu\"\nID=ubuntu\nID_LIKE=debian\n", "sudo apt install tmux"},
          {"ID=linuxmint\nID_LIKE=\"ubuntu debian\"\n", "sudo apt install tmux"},
          {"ID=\"rocky\"\nID_LIKE=\"rhel centos fedora\"\n", "sudo dnf install tmux"},
          {"ID=manjaro\nID_LIKE=arch\n", "sudo pacman -S tmux"},
          {"ID=\"opensuse-leap\"\nID_LIKE=\"suse opensuse\"\n", "sudo zypper install tmux"},
          {"ID=alpine\n", "sudo apk add tmux"}
        ] do
      assert %{title: "Terminals need tmux", command: ^command} = card(%{release: release})
    end

    assert %{command: "brew install tmux", body: body} = card(%{os: {:unix, :darwin}})
    assert body =~ "Install it on harbor, then check again."
  end

  @tag :tmp_dir
  test "on a Mac with Homebrew it runs that and nothing else, and its error is told", %{
    tmp_dir: dir
  } do
    brew = Path.join(dir, "brew")
    facts = %{tmux: nil, os: {:unix, :darwin}, release: "", brew: brew}
    assert %{install?: true, body: body} = card(facts)
    assert body =~ "Install runs brew install tmux on harbor"
    refute card(%{facts | brew: nil}).install?
    refute card(%{release: "ID=debian\n"}).install?

    script = fn lines ->
      File.write!(brew, "#!/bin/sh\n" <> lines)
      File.chmod!(brew, 0o755)
    end

    Ontic.TestEnv.put(Setup, facts: facts)
    script.("echo \"$* $NONINTERACTIVE\" >> '#{dir}/ran'\n")
    assert Setup.install() == :ok
    assert File.read!(Path.join(dir, "ran")) == "install tmux 1\n"

    script.("echo Warning: old\necho 'Error: The disk is full' >&2\nexit 1\n")

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, words} = Setup.install()
      assert words =~ "It says: The disk is full"
    end)

    # With tmux there by now it runs nothing.
    Ontic.TestEnv.put(Setup, facts: %{facts | tmux: "3.5a"})
    assert Setup.install() == :ok
  end

  @tag :tmp_dir
  test "it goes on when the page that asked is closed", %{tmp_dir: dir} do
    brew = Path.join(dir, "brew")
    File.write!(brew, "#!/bin/sh\ntouch '#{dir}/began'\nsleep 0.5\ntouch '#{dir}/done'\n")
    File.chmod!(brew, 0o755)
    Ontic.TestEnv.put(Setup, facts: %{tmux: nil, os: {:unix, :darwin}, release: "", brew: brew})

    page = Task.Supervisor.async_nolink(Ontic.Terminals.Tasks, &Setup.install/0)
    assert eventually(fn -> File.exists?(Path.join(dir, "began")) end)
    Process.exit(page.pid, :kill)
    assert eventually(fn -> File.exists?(Path.join(dir, "done")) end)
  end

  test "a Rex that did not start has its command, and the app alone has none" do
    assert %{title: "Rex is not running", command: "rex server start", install?: false} =
             Setup.stopped("harbor", "")

    assert %{command: nil, body: "Open Rex on harbor" <> _} = Setup.stopped("harbor", :app)
    words = Setup.stopped_words("harbor", "error: the disk is full")
    assert words == "Rex did not start on harbor. It says: the disk is full"
    assert Setup.stopped_words("harbor", :app) =~ "only its app"
  end

  test "a system it does not know gets no command" do
    assert %{command: nil, body: body} = card(%{release: "VERSION_ID=debian\nID=nixos\n"})
    assert body =~ "3.2 or newer with the package manager of harbor"
  end

  test "an old tmux is named, and a good one is no reason for a card" do
    assert card(%{tmux: "3.1c", release: "ID=debian\n"}) == %{
             title: "tmux is too old",
             body: "harbor has tmux 3.1c. Terminals need 3.2 or newer.",
             command: "sudo apt install --only-upgrade tmux",
             install?: false
           }

    assert %{command: nil} = card(%{tmux: "3.0a", release: "ID=alpine\n"})
    assert card(%{tmux: "3.2a"}) == nil
  end
end
