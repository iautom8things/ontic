defmodule Ontic.Updates.NightliesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Ontic.Updates.Nightlies

  @moduletag :ops
  @moduletag spec: "ontic.web.shell.req.nightly_changes"

  setup do
    Ontic.TestEnv.mark_async()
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

  # One page of a feed as github.com writes it. A title is cut short there.
  defp page(entries),
    do: "<feed><id>tag:github.com,2008:x</id>\n" <> Enum.join(entries) <> "</feed>"

  defp release(tag, sha, notes \\ "Built from") do
    """
    <entry><id>tag:github.com,2008:Repository/15/#{tag}</id><updated>2026-12-21T09:00:00Z</updated>
    <content type="html">&lt;p&gt;#{notes} &lt;a href=&quot;https://github.com/o/r/commit/#{sha}&quot;&gt;x&lt;/a&gt;</content></entry>
    """
  end

  defp commit(sha, message) do
    """
    <entry><id>tag:github.com,2008:Grit::Commit/#{sha}</id><title>#{String.slice(message, 0, 9)}…</title>
    <content type="html">
      &lt;pre style=&#39;width:81ex&#39;&gt;#{message}&lt;/pre&gt;
    </content></entry>
    """
  end

  defp sha(char), do: String.duplicate(char, 40)

  # The list up to 0.2.52 is kept. Then these pages are what github.com has, by path.
  defp feeds!(pages) do
    Ontic.NightliesStub.github!()
    {:ok, kept} = Nightlies.know(["0.2.52"])
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      query = if conn.query_string == "", do: "", else: "?" <> conn.query_string
      # The path without the owner and the name of the repository.
      asked =
        (conn.path_info |> Enum.reject(&(&1 == "repos")) |> Enum.drop(2) |> Enum.join("/")) <>
          query

      send(test, {:asked, conn.host, asked})

      cond do
        conn.host == "api.github.com" -> Plug.Conn.send_resp(conn, 500, "no")
        page = pages[asked] -> Plug.Conn.send_resp(conn, 200, page)
        true -> Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    kept
  end

  defp pages do
    %{
      "releases.atom" =>
        page([
          release("v0.2.55", sha("a")),
          release("v0.2.55-darwin-x86_64", sha("a")),
          release("stable-0.2.40", sha("e"), "A candidate, built from")
        ]),
      "releases.atom?after=stable-0.2.40" =>
        page([release("v0.2.53", sha("c")), release("v0.2.52", sha("d"))]),
      "commits/#{sha("a")}.atom" =>
        page([
          commit(
            sha("a"),
            "fix: a &amp;lt;b&amp;gt; &amp;amp;amp; it&amp;#39;s kept (#55)\n\nbody"
          ),
          commit(sha("b"), "chore: tidy")
        ]),
      "commits/#{sha("b")}.atom" =>
        page([
          commit(sha("b"), "chore: tidy"),
          commit(sha("c"), "feat: more (#53)"),
          commit(sha("d"), "feat: old (#52)")
        ])
    }
  end

  test "a new build comes from the feeds of github.com, and the API is not asked" do
    kept = feeds!(pages())
    assert {:ok, [newest, before | ^kept] = builds} = Nightlies.know(["0.2.55"])
    assert %{version: "0.2.55", at: ~U[2026-12-21 09:00:00Z]} = newest
    assert ["A <b> &amp; it's kept", "Tidy"] = Enum.map(newest.changes, & &1.text)
    assert %{version: "0.2.53", changes: [%{group: "New", text: "More"}]} = before
    assert Nightlies.known() == builds
    refute_received {:asked, "api.github.com", _}
  end

  test "the API answers when the feeds lack something" do
    all = pages()

    lacking = [
      %{},
      # No page reaches back to the kept build.
      Map.delete(all, "releases.atom?after=stable-0.2.40"),
      Map.delete(all, "commits/#{sha("b")}.atom"),
      # Written in another way than today.
      Map.new(all, fn {path, _page} -> {path, "<html></html>"} end),
      Map.new(all, fn {path, page} -> {path, String.replace(page, "Built from", "From")} end),
      Map.new(all, fn {path, page} -> {path, String.replace(page, "&lt;pre", "&lt;p")} end)
    ]

    for pages <- lacking do
      kept = feeds!(pages)
      capture_log(fn -> assert Nightlies.know(["0.2.55"]) == {:error, {:status, 500}} end)
      assert_received {:asked, "api.github.com", "releases" <> _}
      assert Nightlies.known() == kept
    end

    # They are read, and the build asked for is not in them.
    feeds!(all)
    capture_log(fn -> assert {:error, _} = Nightlies.know(["0.2.56"]) end)
    assert_received {:asked, "api.github.com", _}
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
