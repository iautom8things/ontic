defmodule Ontic.Terminals.SetupTest do
  use ExUnit.Case, async: true

  alias Ontic.Terminals.Setup

  @moduletag :runtime
  @moduletag spec: "ontic.terminals.setup"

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

  test "a system it does not know gets no command" do
    assert %{command: nil, body: body} = card(%{release: "VERSION_ID=debian\nID=nixos\n"})
    assert body =~ "3.2 or newer with the package manager of harbor"
  end

  test "an old tmux is named, and a good one is no reason for a card" do
    assert card(%{tmux: "3.1c", release: "ID=debian\n"}) == %{
             title: "tmux is too old",
             body: "harbor has tmux 3.1c. Terminals need 3.2 or newer.",
             command: "sudo apt install --only-upgrade tmux"
           }

    assert %{command: nil} = card(%{tmux: "3.0a", release: "ID=alpine\n"})
    assert card(%{tmux: "3.2a"}) == nil
  end
end
