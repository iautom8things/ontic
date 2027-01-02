defmodule OnticWeb.RestartingTest do
  # What a browser gets while Ontic stops or its database does not answer, and that a page
  # which breaks for another reason keeps its own words.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  alias OnticWeb.ErrorHTML

  setup do
    Ontic.TestEnv.mark_async()
    :ok
  end

  defp stopping!, do: Ontic.TestEnv.put(:web_stopping, true)

  defp ask(method \\ :get, path, accept) do
    build_conn(method, path)
    |> put_req_header("accept", accept)
    |> OnticWeb.Endpoint.call(OnticWeb.Endpoint.init([]))
  end

  defp broken(reason) do
    %{conn: build_conn(), reason: reason}
    |> then(&ErrorHTML.render("500.html", &1))
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  @tag spec: "ontic.web.shell.req.restart_page"
  test "/up answers with no sign-in, and says no while Ontic stops" do
    assert %{status: 204, resp_body: ""} = ask("/up", "*/*")
    stopping!()
    assert %{status: 503, resp_body: "restarting"} = ask("/up", "*/*")
  end

  @tag spec: "ontic.web.shell.req.restart_page"
  test "/up answers only where a page of this Ontic can be open" do
    Ontic.TestEnv.put(OnticWeb.Plugs.TailnetUser,
      local_only: true,
      url: "https://ontic.tailnet-test.ts.net",
      login: "owner@example.com"
    )

    up = fn host, headers ->
      headers
      |> Enum.reduce(%{build_conn(:get, "/up") | host: host}, fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)
      |> OnticWeb.Endpoint.call(OnticWeb.Endpoint.init([]))
    end

    login = [{"tailscale-user-login", "owner@example.com"}]
    assert up.("127.0.0.1", []).status == 204
    assert up.("ontic.tailnet-test.ts.net", login).status == 204
    assert up.("other.example", []).status == 403
    assert up.("ontic.tailnet-test.ts.net", []).status == 403

    stopping!()
    assert up.("127.0.0.1", []).status == 503
    assert up.("ontic.tailnet-test.ts.net", login).status == 503
    assert up.("other.example", []).status == 403
  end

  @tag spec: "ontic.platform.database_gone"
  test "/up says when it is the database, which a page that lost its connection shows" do
    test = self()
    # No connection of this test's is lent to it.
    spawn(fn -> send(test, {:up, ask("/up", "*/*")}) end)
    assert_receive {:up, %{status: 503, resp_body: "database"}}, 5_000
  end

  @tag spec: "ontic.web.shell.req.restart_page"
  test "while Ontic stops a page waits, a form too, and a socket is refused" do
    stopping!()
    page = ask("/", "text/html,application/xhtml+xml")
    assert page.status == 503
    assert page.resp_body =~ "Ontic is restarting."
    assert page.resp_body =~ ~s(data-method="GET")
    assert get_resp_header(page, "cache-control") == ["no-store"]
    assert ask(:post, "/login", "text/html").resp_body =~ ~s(data-method="POST")
    assert %{status: 503, resp_body: "Ontic is restarting."} = ask("/live/websocket", "*/*")
  end

  @tag spec: "ontic.web.shell.req.restart_page"
  test "a page waits when the database was the cause, and only then" do
    lost = broken(%DBConnection.ConnectionError{message: "tcp connect: refused"})
    assert lost =~ "Ontic can't reach its database." or lost =~ "Ontic can&#39;t reach"
    assert lost =~ ~s(data-cause="database")
    assert broken(%{postgres: %{code: :cannot_connect_now}}) =~ ~s(data-cause="database")

    for reason <- [%RuntimeError{message: "no"}, %{postgres: %{code: :unique_violation}}, nil] do
      page = broken(reason)
      assert page =~ "Something broke on this page."
      refute page =~ "<script"
    end

    stopping!()
    assert broken(%RuntimeError{message: "no"}) =~ "Ontic is restarting."
  end
end
