defmodule OnticWeb.SnapControllerTest do
  # Annotate page's requests: a fresh render under a one-time ticket, the
  # ticket's door, and an annotated snapshot kept for another thread.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  alias Ontic.{Accounts, Attachments, Repo, Snaps}
  alias Ontic.Accounts.UserToken
  alias Ontic.Parts.{PageBrowserStub, SnapStub}
  alias OnticWeb.{PageSnap, SnapController}

  setup :register_and_log_in_owner

  setup do
    Ontic.TestEnv.put(:page_browser, PageBrowserStub)
    Ontic.TestEnv.put(:snap_browser, __ENV__.file)
    :ok
  end

  @shot %{"width" => 390, "height" => 844, "theme" => "dark", "full" => false}
  @copy ~s(<!doctype html><html data-theme="dark"><main id="main">Half a sentence</main></html>)

  defp tokens, do: Repo.aggregate(UserToken, :count)

  defp draw(conn, copy, shot \\ %{}) do
    copy = if is_binary(copy), do: upload(copy), else: copy
    shot = Jason.encode!(Map.merge(@shot, shot))
    post(conn, ~p"/snaps/page", %{"copy" => copy, "shot" => shot})
  end

  defp upload(bytes) do
    path = Path.join(Ontic.TestTmp.dir!("snap-upload"), Ecto.UUID.generate())
    File.write!(path, bytes)
    %Plug.Upload{path: path, filename: "Schedules snapshot.png", content_type: "image/png"}
  end

  describe "POST /snaps/page" do
    @tag spec: "ontic.web.shell.req.page_snap_capture"
    test "draws the copy signed in through a ticket that works once, and leaves no token behind",
         %{conn: conn} do
      test = self()
      before = tokens()

      Ontic.TestEnv.put(:page_browser_fun, fn url, shot ->
        path = URI.parse(url).path
        entered = get(build_conn(), path)
        send(test, {:seen, url, shot, entered, get(build_conn(), path)})
        {:ok, SnapStub.png()}
      end)

      conn =
        conn
        |> Plug.Conn.put_session(:live_socket_id, "users_sessions:theirs")
        |> draw(:zlib.gzip(@copy), %{"full" => true})

      assert response(conn, 200) == SnapStub.png()
      assert get_resp_header(conn, "content-type") == ["image/png"]
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]

      assert_received {:seen, url, shot, entered, again}
      assert url =~ ~r|\Ahttp://127\.0\.0\.1:\d+/snaps/enter/[\w-]{32}\z|
      assert html_response(entered, 200) == @copy
      assert [policy] = get_resp_header(entered, "content-security-policy")
      assert policy =~ "script-src 'none'"
      assert response(again, 404)
      # The widgets on the copy answer to the session that shows them.
      assert get_session(entered, :live_socket_id) == "users_sessions:theirs"
      assert %{width: 390, height: 844, theme: "dark", full: true} = shot

      assert Accounts.get_user_by_session_token(get_session(entered, :user_token)) == nil
      assert tokens() == before
      # Nothing a later visit could sign in with.
      refute Map.has_key?(entered.resp_cookies, elem(OnticWeb.UserAuth.remember_me_cookie(), 0))
    end

    @tag spec: "ontic.web.shell.req.page_snap_capture"
    test "refuses what is no copy, one that unpacks too large and a size no screen has", %{
      conn: conn
    } do
      Ontic.TestEnv.put(:page_browser_fun, fn _url, _shot -> flunk("no browser may start") end)

      assert json_response(post(conn, ~p"/snaps/page", %{}), 422)
      assert json_response(draw(conn, <<0x1F, 0x8B, "cut off">>), 422)
      assert json_response(draw(conn, :zlib.gzip(:binary.copy(<<0>>, 65_000_000))), 422)

      for junk <- [%{"width" => 9}, %{"height" => "tall"}, %{"theme" => "sepia"}] do
        assert json_response(draw(conn, @copy, junk), 422)
      end

      assert redirected_to(draw(build_conn(), @copy)) == ~p"/login"
    end
  end

  describe "GET /snaps/enter/:ticket" do
    @tag spec: "ontic.web.shell.req.page_snap_capture"
    test "lets in this machine's browser alone, and a refused request leaves the ticket good", %{
      owner: owner
    } do
      ticket = fn ->
        Snaps.put(
          %{
            token: Accounts.generate_user_session_token(owner),
            html: @copy,
            live_socket_id: nil,
            theme: "light"
          },
          60_000
        )
      end

      good = ticket.()

      away = %{build_conn() | remote_ip: {100, 64, 0, 7}}
      assert response(SnapController.enter(away, %{"ticket" => good}), 404)
      proxy = %{build_conn() | host: "phone.example", port: 443, scheme: :https}
      assert response(SnapController.enter(proxy, %{"ticket" => good}), 404)

      # tailscale serve comes in over loopback with its own headers.
      Ontic.TestEnv.put(OnticWeb.Plugs.TailnetUser,
        url: "https://ontic.tailnet-test.ts.net",
        login: "owner@example.com"
      )

      served =
        %{build_conn() | host: "ontic.tailnet-test.ts.net"}
        |> put_req_header("tailscale-user-login", "owner@example.com")
        |> put_req_header("x-forwarded-for", "100.64.0.7")

      assert response(get(served, "/snaps/enter/#{good}"), 404)

      assert html_response(get(build_conn(), "/snaps/enter/#{good}"), 200) == @copy
      assert response(get(build_conn(), "/snaps/enter/#{good}"), 404)

      late =
        Snaps.put(%{token: "t", html: @copy, live_socket_id: nil, theme: "light"}, 0)

      assert response(get(build_conn(), "/snaps/enter/#{late}"), 404)
    end
  end

  describe "POST /snaps" do
    @chip %{
      "kind" => "page",
      "label" => "Schedules",
      "path" => "/schedules",
      "viewport" => %{"w" => 1440, "h" => 900},
      "theme" => "light",
      "fresh" => true
    }

    defp snap(params),
      do: Map.merge(%{"target" => "diagnose", "chip" => Jason.encode!(@chip)}, params)

    @tag spec: "ontic.web.shell.req.page_snap_handoff"
    test "hands off a valid PNG once in scope and refuses non-PNGs, unknown threads and bad chips",
         %{conn: conn} do
      png = fn -> upload(SnapStub.png()) end

      ok = post(conn, ~p"/snaps", snap(%{"png" => png.(), "comment" => " Louder. "}))
      assert %{"path" => "/chat/operator?snap=" <> token} = json_response(ok, 200)
      token = URI.decode_www_form(token)

      assert {:ok, %{slug: "operator", image: image, chip: chip, comment: "Louder."}} =
               PageSnap.take(token)

      agent = Ontic.Agents.get("operator")
      domain = Ontic.Domains.domain_of({:claude, Ontic.Agents.current_version(agent).profile})
      assert Attachments.in_scope?(image, {domain, agent.id})
      assert chip.kind == :page and chip.meta.path == "/schedules"
      assert :error = PageSnap.take(token)
      assert :error = PageSnap.take("not signed here")

      for params <- [
            %{"png" => upload("<svg xmlns='http://www.w3.org/2000/svg'></svg>")},
            %{"png" => upload("GIF89a" <> <<1::little-16, 1::little-16>> <> "x")},
            %{"png" => upload("plain words")},
            %{},
            %{"png" => png.(), "target" => "nobody"},
            %{"png" => png.(), "chip" => "{"},
            %{"png" => png.(), "chip" => Jason.encode!(%{@chip | "path" => "https://x.test"})},
            %{"png" => png.(), "chip" => Jason.encode!(%{"kind" => "quote", "body" => "x"})}
          ] do
        assert json_response(post(conn, ~p"/snaps", snap(params)), 422)
      end

      assert redirected_to(post(build_conn(), ~p"/snaps", snap(%{"png" => png.()}))) == ~p"/login"
    end
  end
end
