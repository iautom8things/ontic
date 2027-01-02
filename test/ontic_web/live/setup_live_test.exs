defmodule OnticWeb.SetupLiveTest do
  # Direct-loopback owner claim UI and controller: refuses non-loopback IPs,
  # hosts, origins, and forwarded/Tailscale headers with 403 on HTTP and
  # WebSocket connect; keeps raw claim codes out of rendered HTML and Phoenix
  # parameter logs; validates inputs; atomically claims ownership and signs in;
  # returns 404 immediately once an owner exists (even before CSRF).
  # async: false -- deletes and re-inserts the pre-committed baseline owner row under users_single_owner_index
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.Accounts
  alias Ontic.Accounts.{User, UserToken}
  alias Ontic.Repo
  alias Ontic.Safety.Presets
  alias OnticWeb.{SetupController, SetupLive, UserAuth}
  alias OnticWeb.Plugs.LoopbackOnly

  setup do
    Repo.delete_all(User)
    :ok
  end

  defp loopback_conn(conn \\ build_conn()) do
    %{conn | remote_ip: {127, 0, 0, 1}, host: "127.0.0.1"}
  end

  @tag spec: "ontic.access.req.loopback_owner_claim"
  test "validates expired/wrong/exhausted claims without leaking codes, claims ownership, signs in, and returns 404 after" do
    Ontic.TestEnv.put(:setup_mode, :launcher)

    # Expired claim rejected by controller
    past = DateTime.add(DateTime.utc_now(), -1200, :second)
    {:ok, %{code: expired_code}} = Accounts.issue_setup_claim(now: past, ttl_seconds: 600)

    expired_conn =
      loopback_conn()
      |> post(~p"/setup",
        setup: %{
          code: expired_code,
          email: "friend@example.com",
          password: "correct horse battery staple",
          password_confirmation: "correct horse battery staple"
        }
      )

    assert redirected_to(expired_conn) == "/setup"

    assert Phoenix.Flash.get(expired_conn.assigns.flash, :error) ==
             SetupLive.message(:claim_expired)

    # Fresh claim: missing confirmation does not burn attempt; 5 wrong codes lock it without leak
    {:ok, %{code: first_code}} = Accounts.issue_setup_claim()

    no_confirm_conn =
      loopback_conn()
      |> post(~p"/setup",
        setup: %{
          code: first_code,
          email: "friend@example.com",
          password: "correct horse battery staple"
        }
      )

    assert Phoenix.Flash.get(no_confirm_conn.assigns.flash, :error) ==
             SetupLive.message(:password_mismatch)

    assert {:active, %{attempts_left: 5}} = Accounts.setup_claim_status()

    for expected <- [4, 3, 2, 1, 0] do
      c =
        loopback_conn()
        |> post(~p"/setup",
          setup: %{
            code: "ZZZZZ-ZZZZZ-ZZZZZ-ZZZZZ",
            email: "friend@example.com",
            password: "correct horse battery staple",
            password_confirmation: "correct horse battery staple"
          }
        )

      assert redirected_to(c) == "/setup"
      flash = Phoenix.Flash.get(c.assigns.flash, :error)
      refute flash =~ "ZZZZZ"
      if expected == 4, do: assert(flash =~ "4 tries left")
    end

    {:ok, locked, _html} = live(loopback_conn(), ~p"/setup")
    assert has_element?(locked, "#setup-status-notice", "locked after too many wrong tries")
    assert Accounts.owner() == nil

    # Renewing clears the lockout and allows claiming ownership
    {:ok, %{code: code}} = Accounts.issue_setup_claim()

    assert %{
             "_csrf_token" => "[FILTERED]",
             "token" => "[FILTERED]",
             "setup" => %{
               "code" => "[FILTERED]",
               "password" => "[FILTERED]",
               "email" => "friend@example.com"
             }
           } =
             Phoenix.Logger.filter_values(%{
               "_csrf_token" => "csrf-secret",
               "token" => "session-token",
               "setup" => %{
                 "code" => code,
                 "password" => "secret",
                 "email" => "friend@example.com"
               }
             })

    conn = loopback_conn()
    {:ok, lv, _html} = live(conn, ~p"/setup")
    assert has_element?(lv, "#setup-form")
    refute has_element?(lv, "#setup-status-notice")

    mismatch_html =
      lv
      |> form("#setup-form",
        setup: %{
          code: code,
          email: "friend@example.com",
          password: "correct horse battery staple",
          password_confirmation: "different password"
        }
      )
      |> render_submit()

    assert has_element?(lv, "#setup-error", "Passwords do not match.")
    refute mismatch_html =~ code
    assert {:active, %{attempts_left: 5}} = Accounts.setup_claim_status()

    form =
      form(lv, "#setup-form",
        setup: %{
          code: code,
          email: "friend@example.com",
          password: "correct horse battery staple",
          password_confirmation: "correct horse battery staple"
        }
      )

    trigger_html = render_submit(form)
    assert has_element?(lv, "#setup-submit[disabled]", "Claiming")
    refute trigger_html =~ code

    conn = follow_trigger_action(form, conn)
    assert redirected_to(conn) == "/"
    assert get_session(conn, :user_token)
    assert Repo.aggregate(User, :count) == 1
    assert Repo.aggregate(UserToken, :count) == 1

    # Immediately disabled: GET /setup and POST /setup (even without CSRF token) return 404
    disabled_get = loopback_conn() |> get(~p"/setup")
    assert response(disabled_get, 404)
    assert get_resp_header(disabled_get, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(disabled_get, "content-security-policy") != []

    tokenless_conn =
      loopback_conn(build_conn(:post, "/setup"))
      |> Plug.Conn.put_private(:plug_skip_csrf_protection, false)
      |> OnticWeb.Endpoint.call([])

    assert tokenless_conn.status == 404

    direct =
      loopback_conn()
      |> init_test_session(%{})
      |> Phoenix.Controller.fetch_flash()
      |> SetupController.create(%{})

    assert redirected_to(direct) == ~p"/setup"
  end

  @tag spec: "ontic.access.req.claim_preset"
  test "offers Standard and Locked, keeps the pick when a claim is refused, and saves it" do
    {:ok, %{code: code}} = Accounts.issue_setup_claim()

    claim = fn code, preset ->
      post(loopback_conn(), ~p"/setup",
        setup: %{
          code: code,
          email: "friend@example.com",
          password: "correct horse battery staple",
          password_confirmation: "correct horse battery staple",
          preset: preset
        }
      )
    end

    {:ok, lv, _html} = live(loopback_conn(), ~p"/setup")
    assert has_element?(lv, "#setup-presets legend", "How agents work on this computer")
    assert has_element?(lv, "#setup-preset-standard-input[checked]")
    assert has_element?(lv, "#setup-preset-locked-input:not([checked])")
    refute has_element?(lv, "#setup-presets input[value=open]")
    assert has_element?(lv, "#setup-form", "You can change this at any time in Settings, Safety.")

    open = claim.(code, "open")
    assert redirected_to(open) == ~p"/setup"
    assert Phoenix.Flash.get(open.assigns.flash, :error) == "Pick Standard or Locked."

    refused = claim.("ZZZZZ-ZZZZZ-ZZZZZ-ZZZZZ", "locked")
    {:ok, lv, _html} = refused |> recycle() |> loopback_conn() |> live(~p"/setup")
    assert has_element?(lv, "#setup-error", "4 tries left")
    assert has_element?(lv, "#setup-preset-locked-input[checked]")
    assert has_element?(lv, "#setup-preset-standard-input:not([checked])")
    assert Accounts.owner() == nil
    assert Presets.picked() == nil

    assert redirected_to(claim.(code, "locked")) == "/"
    assert Presets.picked() == :locked
    refute Ontic.Terminals.on?()
  end

  @tag spec: "ontic.access.req.loopback_owner_claim"
  test "refuses non-loopback IPs, hosts, origins, and proxied or Tailscale headers with 403 on HTTP and WebSocket" do
    {:ok, %{code: code}} = Accounts.issue_setup_claim()
    Ontic.TestEnv.put(OnticWeb.Plugs.TailnetUser, login: "owner@example.com")

    rejected_conns = [
      %{loopback_conn() | remote_ip: {10, 0, 0, 5}},
      %{loopback_conn() | host: "ontic.example-tailnet.ts.net"},
      put_req_header(loopback_conn(), "origin", "https://evil.example.com"),
      put_req_header(loopback_conn(), "origin", "https://ontic.example-tailnet.ts.net"),
      put_req_header(loopback_conn(), "origin", "http://evil.com@127.0.0.1"),
      put_req_header(loopback_conn(), "origin", "http://127.0.0.1:bad"),
      put_req_header(loopback_conn(), "origin", "http://localhost:99999"),
      put_req_header(loopback_conn(), "origin", "http://localhost:0"),
      put_req_header(loopback_conn(), "origin", "http://[::1]bad"),
      put_req_header(loopback_conn(), "origin", "http://127.0.0.1/path"),
      put_req_header(loopback_conn(), "x-forwarded-for", "127.0.0.1"),
      put_req_header(loopback_conn(), "x-forwarded-host", "ontic.ts.net"),
      put_req_header(loopback_conn(), "x-forwarded-custom", "1"),
      put_req_header(loopback_conn(), "forwarded", "for=127.0.0.1"),
      put_req_header(loopback_conn(), "via", "1.1 proxy"),
      put_req_header(loopback_conn(), "x-real-ip", "100.64.0.1"),
      # Even a valid configured Tailscale-User-Login or any Tailscale-* header is refused on /setup
      put_req_header(loopback_conn(), "tailscale-user-login", "owner@example.com"),
      put_req_header(loopback_conn(), "tailscale-custom", "1")
    ]

    for bad_conn <- rejected_conns do
      get_resp = get(bad_conn, ~p"/setup")
      html = html_response(get_resp, 403)
      assert get_resp_header(get_resp, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(get_resp, "content-security-policy") != []
      assert html =~ "Setup only runs on this machine"
      refute html =~ "setup-form"

      post_resp =
        post(bad_conn, ~p"/setup",
          setup: %{
            code: code,
            email: "friend@example.com",
            password: "correct horse battery staple",
            password_confirmation: "correct horse battery staple"
          }
        )

      assert response(post_resp, 403)
    end

    # LiveView WebSocket connect_info fails closed on missing or invalid metadata
    base_ci = %{
      auth_token: :ok,
      peer_data: %{address: {127, 0, 0, 1}},
      uri: %URI{scheme: "http", host: "127.0.0.1", port: 4848, path: "/setup"},
      x_headers: []
    }

    connected_socket = fn ci ->
      %Phoenix.LiveView.Socket{
        endpoint: OnticWeb.Endpoint,
        transport_pid: self(),
        private: %{connect_info: ci}
      }
    end

    assert :ok == LoopbackOnly.check_connect_info(connected_socket.(base_ci))

    assert {:cont, _} =
             UserAuth.on_mount(:require_setup_loopback, %{}, %{}, connected_socket.(base_ci))

    for bad_ci <- [
          %{},
          Map.put(base_ci, :auth_token, nil),
          Map.put(base_ci, :auth_token, {:error, :non_loopback_origin}),
          Map.put(base_ci, :auth_token, {:error, :forwarded_request}),
          Map.put(base_ci, :peer_data, nil),
          Map.put(base_ci, :peer_data, %{address: {10, 0, 0, 1}}),
          Map.put(base_ci, :uri, nil),
          Map.put(base_ci, :uri, %URI{scheme: "https", host: "ontic.example-tailnet.ts.net"}),
          Map.put(base_ci, :x_headers, nil),
          Map.put(base_ci, :x_headers, [:bad]),
          Map.put(base_ci, :x_headers, [{:x, "1"}]),
          Map.put(base_ci, :x_headers, [{"x-forwarded-for", "127.0.0.1"}])
        ] do
      assert {:error, _} = LoopbackOnly.check_connect_info(connected_socket.(bad_ci))

      assert {:halt, %{redirected: {:redirect, %{to: "/login"}}}} =
               UserAuth.on_mount(:require_setup_loopback, %{}, %{}, connected_socket.(bad_ci))
    end

    # Valid loopback Origins with explicit valid ports succeed; malformed x_headers fail closed
    assert :ok ==
             loopback_conn()
             |> put_req_header("origin", "http://127.0.0.1:4848")
             |> LoopbackOnly.check_conn()

    assert :ok ==
             loopback_conn()
             |> put_req_header("origin", "http://[::1]:4000")
             |> LoopbackOnly.check_conn()

    assert {:error, :invalid_x_headers} ==
             LoopbackOnly.check_connect_info(
               connected_socket.(Map.put(base_ci, :x_headers, [:bad]))
             )

    assert LoopbackOnly.forwarded_headers?([:bad]) == true
    assert LoopbackOnly.loopback_ip?({127, 0, 0, 1})
    assert LoopbackOnly.loopback_ip?({0, 0, 0, 0, 0, 0, 0, 1})
    assert LoopbackOnly.loopback_ip?({0, 0, 0, 0, 0, 65535, 32512, 1})
    refute LoopbackOnly.loopback_ip?({192, 168, 1, 10})
    assert LoopbackOnly.loopback_host?("localhost")
    assert LoopbackOnly.loopback_host?("[::1]")
    refute LoopbackOnly.loopback_host?("example.com")

    for {mode, command} <- [
          launcher: "ontic setup-code",
          public_dev: "mix ontic.dev.setup",
          host: "ontic-bootstrap"
        ] do
      Ontic.TestEnv.put(:setup_mode, mode)

      for reason <- [:no_active_claim, :claim_expired, :too_many_attempts] do
        assert SetupLive.message(reason) =~ command
      end
    end

    assert Accounts.owner() == nil
  end
end
