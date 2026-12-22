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

  @shot %{"path" => "/schedules", "width" => 390, "height" => 844, "theme" => "dark"}

  defp tokens, do: Repo.aggregate(UserToken, :count)

  describe "POST /snaps/page" do
    @tag spec: "ontic.web.shell.req.page_snap_capture"
    test "opens the page signed in through a ticket that works once, and leaves no token behind",
         %{conn: conn} do
      test = self()
      before = tokens()

      Ontic.TestEnv.put(:page_browser_fun, fn url, shot ->
        path = URI.parse(url).path
        entered = get(build_conn(), path)
        page = entered |> recycle() |> get(redirected_to(entered))
        send(test, {:seen, url, shot, redirected_to(entered), page, get(build_conn(), path)})
        send(test, {:token, get_session(entered, :user_token), entered.resp_cookies})
        {:ok, %{png: SnapStub.png(), rect: %{x: 1, y: 2, w: 3, h: 4}}}
      end)

      conn =
        post(
          conn,
          ~p"/snaps/page",
          Map.merge(@shot, %{
            "path" => "/schedules?tab=watches&snap=t&diagnose=t",
            "full_page" => true,
            "scroll" => "end",
            "overlay" => "tickets",
            "pick" => "#rail"
          })
        )

      assert response(conn, 200) == SnapStub.png()
      assert get_resp_header(conn, "content-type") == ["image/png"]
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      assert [rect] = get_resp_header(conn, "x-snap-rect")
      assert Jason.decode!(rect) == %{"x" => 1, "y" => 2, "w" => 3, "h" => 4}

      assert_received {:seen, url, shot, to, page, again}
      assert url =~ ~r|\Ahttp://127\.0\.0\.1:\d+/snaps/enter/[\w-]{32}\z|
      # The params that act on a thread stay out of a fresh render.
      assert to == "/schedules?tab=watches"
      assert html_response(page, 200) =~ ~s(data-theme="dark")
      assert response(again, 404)

      assert %{
               width: 390,
               height: 844,
               theme: "dark",
               full: true,
               scroll: :end,
               overlay: "tickets",
               pick: "#rail"
             } =
               shot

      assert_received {:token, token, cookies}
      assert Accounts.get_user_by_session_token(token) == nil
      assert tokens() == before
      # Nothing a later visit could sign in with.
      refute Map.has_key?(cookies, elem(OnticWeb.UserAuth.remember_me_cookie(), 0))
    end

    @tag spec: "ontic.web.shell.req.page_snap_capture"
    test "renders only Ontic's own signed-in pages", %{conn: conn} do
      Ontic.TestEnv.put(:page_browser_fun, fn _url, _shot -> flunk("no browser may start") end)

      for path <- [
            "https://example.com/",
            "//example.com/usage",
            "/\\example.com",
            "/usage\r\nx: y",
            "usage",
            "/login",
            "/files/1",
            "/nowhere",
            nil
          ] do
        conn = post(conn, ~p"/snaps/page", %{@shot | "path" => path})
        assert conn.status == 422, "#{inspect(path)} was taken"
      end

      for junk <- [
            %{"width" => 9},
            %{"height" => "tall"},
            %{"theme" => "sepia"},
            %{"overlay" => "#rail"},
            %{"overlay" => ["info"]},
            %{"overlay" => false}
          ] do
        assert json_response(post(conn, ~p"/snaps/page", Map.merge(@shot, junk)), 422)
      end

      assert redirected_to(post(build_conn(), ~p"/snaps/page", @shot)) == ~p"/login"
    end
  end

  describe "GET /snaps/enter/:ticket" do
    @tag spec: "ontic.web.shell.req.page_snap_capture"
    test "lets in this machine's browser alone, and a refused request leaves the ticket good", %{
      owner: owner
    } do
      ticket = fn ->
        Snaps.put(
          %{token: Accounts.generate_user_session_token(owner), path: "/usage", theme: "light"},
          60_000
        )
      end

      good = ticket.()

      away = %{build_conn() | remote_ip: {100, 64, 0, 7}}
      assert response(SnapController.enter(away, %{"ticket" => good}), 404)
      proxy = %{build_conn() | host: "phone.example", port: 443, scheme: :https}
      assert response(SnapController.enter(proxy, %{"ticket" => good}), 404)

      # tailscale serve comes in over loopback with its own headers.
      Ontic.TestEnv.put(OnticWeb.Plugs.TailnetUser, login: "owner@example.com")

      served =
        build_conn()
        |> put_req_header("tailscale-user-login", "owner@example.com")
        |> put_req_header("x-forwarded-for", "100.64.0.7")

      assert response(get(served, "/snaps/enter/#{good}"), 404)

      assert redirected_to(get(build_conn(), "/snaps/enter/#{good}")) == "/usage"
      assert response(get(build_conn(), "/snaps/enter/#{good}"), 404)

      late =
        Snaps.put(%{token: "t", path: "/usage", theme: "light"}, 0)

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

    defp upload(bytes) do
      path = Path.join(Ontic.TestTmp.dir!("snap-upload"), Ecto.UUID.generate())
      File.write!(path, bytes)
      %Plug.Upload{path: path, filename: "Schedules snapshot.png", content_type: "image/png"}
    end

    defp snap(params),
      do: Map.merge(%{"target" => "diagnose", "chip" => Jason.encode!(@chip)}, params)

    @tag spec: "ontic.web.shell.req.page_snap_handoff"
    test "hands off a valid PNG once in scope and refuses non-PNGs, unknown threads and bad chips",
         %{conn: conn} do
      png = fn -> upload(SnapStub.png()) end

      ok = post(conn, ~p"/snaps", snap(%{"png" => png.(), "comment" => " Louder. "}))
      assert %{"path" => "/chat/diagnose?snap=" <> token} = json_response(ok, 200)
      token = URI.decode_www_form(token)

      assert {:ok, %{slug: "diagnose", image: image, chip: chip, comment: "Louder."}} =
               PageSnap.take(token)

      agent = Ontic.Agents.get("diagnose")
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
