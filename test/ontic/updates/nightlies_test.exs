defmodule Ontic.Updates.NightliesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Ontic.Updates.Nightlies

  @moduletag :ops
  @moduletag spec: "ontic.web.shell.req.nightly_changes"

  setup do
    dir = Ontic.TestTmp.dir!("nightlies")
    Ontic.TestEnv.put(:nightlies_file, Path.join(dir, "nightlies.json"))
    :ok
  end

  defp status(runs, back, waiting) do
    build = &(&1 && %{version: &1, commit: "c"})
    %{runs: build.(runs), back: build.(back), waiting: build.(waiting)}
  end

  test "groups the changes since the build before, and keeps them for offline" do
    Ontic.NightliesStub.github!()
    status = status("0.2.51", "0.2.49", "0.2.52")
    assert {:ok, builds} = Nightlies.refresh(status)
    shown = Nightlies.shown(builds, status)

    assert [{:waiting, %{version: "0.2.52"}}, {:installed, %{version: "0.2.51"} = build}] = shown

    assert build.changes == [
             %{
               group: "New",
               text: "Open a preview",
               url: "https://github.com/iautom8things/ontic/pull/50"
             },
             %{
               group: "Other",
               text: "Tidy up",
               url: "https://github.com/iautom8things/ontic/commit/d4"
             }
           ]

    # GitHub is out of reach. A build the file knows needs no request.
    Req.Test.stub(Ontic.Req, &Req.Test.transport_error(&1, :econnrefused))
    assert Nightlies.refresh(status) == {:ok, builds}

    # One it does not know is an error, and the old list stands.
    later = status("0.2.53", "0.2.51", nil)

    assert capture_log(fn -> assert Nightlies.refresh(later) == {:error, :connection} end) =~
             "connection refused"

    assert Nightlies.known() == builds
  end

  test "says why the list could not be read, and logs it" do
    status = status("0.2.51", nil, nil)

    for {answer, error, logged} <- [
          {&limited/1, {:limit, ~U[2026-12-20 10:00:00Z]}, "status 403"},
          {&Plug.Conn.send_resp(&1, 500, "no"), {:status, 500}, "status 500"},
          {&Req.Test.json(&1, []), :empty, "names no release"},
          # As TLS does with a certificate it cannot read.
          {fn _conn -> raise MatchError, term: :asn1 end, :connection, "asn1"}
        ] do
      Req.Test.stub(Ontic.Req, answer)
      assert capture_log(fn -> assert Nightlies.refresh(status) == {:error, error} end) =~ logged
    end

    Ontic.NightliesStub.github!()
    Ontic.TestEnv.put(:nightlies_file, "/dev/null/nightlies.json")

    assert capture_log(fn -> assert Nightlies.refresh(status) == {:error, :file} end) =~
             "/dev/null"
  end

  defp limited(conn) do
    conn
    |> Plug.Conn.put_resp_header("x-ratelimit-remaining", "0")
    |> Plug.Conn.put_resp_header("x-ratelimit-reset", "1797760800")
    |> Plug.Conn.send_resp(403, "")
  end

  test "a type decides the group, and a title without one stays whole" do
    change = &Nightlies.change(%{"sha" => "a", "commit" => %{"message" => &1}})
    assert %{group: "Fixed", text: "Keep it"} = change.("fix(home)!: keep it (#7)\n\nbody")
    assert %{group: "Fixed"} = change.("perf: faster (#8)")
    assert %{group: "Other", text: "Settle chats: now"} = change.("Settle chats: now (#9)")
  end
end
