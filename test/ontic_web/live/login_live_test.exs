defmodule OnticWeb.LoginLiveTest do
  # async: false -- deletes the pre-committed baseline owner row to exercise the no-owner /login state
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.AccountsFixtures

  alias Ontic.Accounts.UserToken
  alias Ontic.Repo
  alias OnticWeb.LoginLive

  setup do
    %{owner: owner_fixture()}
  end

  @tag spec: "ontic.access.req.sign_in_states"
  test "the form, the empty and wrong password lines, and Signing in while posting", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/login")

    assert has_element?(lv, "#login.in-data-keyboard-open\\:pt-3")
    assert has_element?(lv, "#login-form")
    assert has_element?(lv, "#login-email[readonly][value='owner@example.com']")
    assert has_element?(lv, "#login-message", "You stay signed in on this device for 60 days.")
    assert has_element?(lv, "#login-submit", "Sign in")
    refute has_element?(lv, "#login-return")

    lv |> form("#login-form", user: %{password: ""}) |> render_submit()

    assert LoginLive.message(:empty_password) == "Enter your password."
    assert has_element?(lv, "#login-error", "Enter your password.")
    # No phx-change, so a retry never wipes what autofill put in the fields.
    refute has_element?(lv, "#login-form[phx-change]")
    refute has_element?(lv, "#login-form[data-phx-trigger-action]")
    assert Repo.aggregate(UserToken, :count) == 0

    form = form(lv, "#login-form", user: %{email: owner_email(), password: "wrong-password"})
    render_submit(form)

    assert has_element?(lv, "#login-submit[disabled]", "Signing in")

    conn = follow_trigger_action(form, conn)
    assert redirected_to(conn) == ~p"/login"

    {:ok, lv, _html} = live(recycle(conn), ~p"/login")

    assert has_element?(
             lv,
             "#login-error",
             "Wrong password. Check your password manager or reset it from this machine."
           )

    assert Repo.aggregate(UserToken, :count) == 0
  end

  @tag spec: "ontic.access.req.sign_in_states"
  test "a followed link shows above the form and sign-in lands on it; bare / hides the banner and signed-in redirects",
       %{conn: conn, owner: owner} do
    {:ok, bare_lv, _html} = conn |> init_test_session(user_return_to: "/") |> live(~p"/login")
    assert has_element?(bare_lv, "#login-form")
    refute has_element?(bare_lv, "#login-return")

    assert {:error, {:redirect, %{to: "/"}}} = live(log_in_user(conn, owner), ~p"/login")

    conn = init_test_session(conn, user_return_to: "/look?x=1")
    {:ok, lv, _html} = live(conn, ~p"/login")

    assert has_element?(lv, "#login-return", "/look?x=1")

    form = form(lv, "#login-form", user: %{email: owner_email(), password: owner_password()})
    render_submit(form)

    assert redirected_to(follow_trigger_action(form, conn)) == "/look?x=1"
  end

  @tag spec: "ontic.access.req.sign_in_states"
  test "with no owner, /login shows the no-owner line and no form", %{conn: conn, owner: owner} do
    Repo.delete!(owner)

    Ontic.TestEnv.delete(:setup_mode)
    {:ok, default, _html} = live(conn, ~p"/login")
    assert has_element?(default, "#login-no-owner", "ontic-bootstrap")

    for {seed_set, mode, command} <- [
          {:starter, :launcher, "ontic setup-code"},
          {:starter, :public_dev, "mix ontic.dev.setup"},
          {:home, :host, "ontic-bootstrap"},
          {:work, :host, "ontic-bootstrap"}
        ] do
      Ontic.TestEnv.put(:setup_mode, mode)
      Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: seed_set)
      {:ok, lv, _html} = live(conn, ~p"/login")

      assert has_element?(lv, "#login-no-owner", "Ontic has no owner yet.")
      assert has_element?(lv, "#login-no-owner", "On the computer running Ontic")
      assert has_element?(lv, "#login-no-owner", command)
      assert has_element?(lv, "#login-no-owner", "open the printed setup address there")
      refute has_element?(lv, "#login-form")
    end
  end

  @tag spec: "ontic.access.req.tailnet_login_required"
  test "a tailnet request with no Tailscale-User-Login gets 403 and no form", %{conn: conn} do
    conn = conn |> put_req_header("x-forwarded-for", "100.101.102.103") |> get(~p"/login")
    document = conn |> html_response(403) |> LazyHTML.from_document()

    assert document |> LazyHTML.query("#login-form") |> Enum.empty?()

    assert document |> LazyHTML.query("#tailnet-refusal") |> LazyHTML.text() =~
             "This request came through the tailnet with no Tailscale-User-Login header."
  end
end
