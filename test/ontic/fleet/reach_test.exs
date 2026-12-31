defmodule Ontic.Fleet.ReachTest do
  # The plain words for what ssh says when a tunnel fails.
  use ExUnit.Case, async: true

  @moduletag :projects

  alias Ontic.Fleet.{Reach, SshWords}

  setup do
    Ontic.TestEnv.mark_async()
    :ok
  end

  defp on(os), do: Ontic.TestEnv.put(Ontic.Fleet, os_type: {:unix, os})

  @tag spec: "ontic.platform.fleet_reason"
  test "on a Mac no route, or no address for a .local name, names macOS and where to allow it" do
    on(:darwin)

    for line <- [
          "ssh: connect to host 192.168.1.20 port 22: No route to host",
          "ssh: Could not resolve hostname annex.local: nodename nor servname provided, or not known"
        ] do
      words = SshWords.words(line, "annex")
      assert words =~ "annex may be off, or macOS does not let Ontic reach the local network."
      assert words =~ "System Settings, Privacy & Security, Local Network."
    end

    refute SshWords.words("ssh: connect to host annex port 22: Operation timed out", "annex") =~
             "macOS"

    refute SshWords.words("ssh: Could not resolve hostname annex: not known", "annex") =~ "macOS"
  end

  @tag spec: "ontic.platform.fleet_reason"
  test "elsewhere no route never names macOS, and a sentence of Ontic's own stays as it is" do
    on(:linux)

    assert SshWords.words("ssh: connect to host annex port 22: No route to host", "annex") ==
             "The network finds no way to annex."

    assert SshWords.words("ssh: connect to host annex port 22: Connection refused", "annex") ==
             "annex answers, but takes no SSH connection."

    assert SshWords.words("annex stopped answering.", "annex") == "annex stopped answering."
  end

  @tag spec: "ontic.platform.fleet_reason"
  test "no other line of ssh shows as it is, but for one about a key" do
    broke = "The connection to annex broke off."

    for {line, words} <- [
          {"channel 2: open failed: connect failed: Connection refused",
           "annex answers, but its Ontic does not."},
          {"kex_exchange_identification: Connection closed by remote host", broke},
          {"client_loop: send disconnect: Broken pipe", broke},
          {"Connection to 192.168.1.20 closed by remote host.", broke},
          {"Timeout, server annex not responding.", "annex did not answer in time."},
          {":econnrefused", "annex does not answer."},
          {"me@annex: Permission denied (publickey).",
           "me@annex: Permission denied (publickey)."},
          {"Load key \"/keys/annex\": bad permissions",
           "Load key \"/keys/annex\": bad permissions"}
        ],
        do: assert(SshWords.words(line, "annex") == words)
  end

  @tag spec: "ontic.platform.fleet_reason"
  test "a reason is only given for a machine that is switched on and offline" do
    peer = %{name: "annex", enabled: true, status: :offline, error: "annex stopped answering."}
    assert Reach.why(peer) == "annex stopped answering."
    refute Reach.why(%{peer | enabled: false})
    refute Reach.why(%{peer | status: :online})
    refute Reach.why(%{peer | error: nil})
    assert Reach.why("no-such-machine", "It is offline.") == "It is offline."
  end
end
