defmodule OnticWeb.UserAuthTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Ontic.AccountsFixtures

  alias Ontic.Accounts
  alias Ontic.Accounts.{User, UserToken}
  alias Ontic.Repo
  alias OnticWeb.{UserAuth, UserSessionController}

  setup do
    %{owner: owner_fixture()}
  end

  defp sign_in(conn \\ build_conn(), password) do
    post(conn, ~p"/login", user: %{email: owner_email(), password: password})
  end

  # A GET on `path` as the browser pipeline leaves it for a route in
  # live_session :ontic. A3b mounts / and /look; until then the plugs run here.
  defp page_request(path, session \\ %{}) do
    build_conn(:get, path)
    |> Map.replace!(:secret_key_base, OnticWeb.Endpoint.config(:secret_key_base))
    |> init_test_session(session)
    |> UserAuth.fetch_current_scope_for_user([])
    |> UserAuth.require_authenticated_user([])
  end

  defp live_socket do
    %Phoenix.LiveView.Socket{
      endpoint: OnticWeb.Endpoint,
      assigns: %{__changed__: %{}, flash: %{}}
    }
  end

  @tag spec: "ontic.access.req.single_owner"
  test "one owner: no sign-up or account routes, and a second create inserts nothing" do
    for path <- ["/users/register", "/users/settings", "/users/log-in/abc123"] do
      assert build_conn() |> get(path) |> response(404)
    end

    assert {:error, :owner_exists} =
             Accounts.create_owner(%{
               email: "second@example.com",
               password: "another long password"
             })

    assert Repo.aggregate(User, :count) == 1
  end

  @tag spec: "ontic.access.req.password_sign_in"
  test "the right password signs in; a wrong or empty one creates no token and shows the form again",
       %{owner: owner} do
    conn = sign_in(owner_password())

    assert redirected_to(conn) == "/"
    assert conn.resp_cookies["_ontic_key"]
    assert token = get_session(conn, :user_token)
    assert %UserToken{context: "session"} = Repo.get_by(UserToken, token: UserToken.hash(token))

    for {password, line} <- [
          {"wrong-password",
           "Wrong password. Check your password manager or reset it from this machine."},
          {"", "Enter your password."}
        ] do
      conn = sign_in(password)

      assert redirected_to(conn) == ~p"/login"
      refute get_session(conn, :user_token)
      html = conn |> recycle() |> get(~p"/login") |> html_response(200)
      assert html =~ line |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
    end

    # A direct POST that skips the LiveView's empty check is refused the same way.
    conn =
      build_conn(:post, "/login")
      |> init_test_session(%{})
      |> Phoenix.Controller.fetch_flash()
      |> UserSessionController.create(%{"user" => %{"email" => owner_email(), "password" => ""}})

    assert redirected_to(conn) == ~p"/login"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Enter your password."
    assert Repo.aggregate(UserToken, :count) == 1

    # A refused password sent with a week-old session inserts no token either.
    old = Accounts.generate_user_session_token(owner)
    offset_user_token(old, -10, :day)
    conn = build_conn() |> init_test_session(%{user_token: old}) |> sign_in("wrong-password")

    assert redirected_to(conn) == ~p"/login"
    assert get_session(conn, :user_token) == old
    assert Repo.aggregate(UserToken, :count) == 2

    owner = Repo.reload!(owner)
    assert String.starts_with?(owner.hashed_password, "$2b$")
    refute owner.hashed_password =~ "correct horse"
    assert User.valid_password?(owner, owner_password())
  end

  @tag spec: "ontic.access.req.sixty_day_session"
  test "the remember-me cookie and the session token both last 60 days", %{owner: owner} do
    assert UserToken.session_validity_in_days() == 60

    {cookie, _options} = UserAuth.remember_me_cookie()
    assert %{max_age: 5_184_000} = sign_in(owner_password()).resp_cookies[cookie]

    day_59 = Accounts.generate_user_session_token(owner)
    offset_user_token(day_59, -59, :day)
    conn = page_request("/", %{user_token: day_59})

    refute conn.halted
    assert conn.assigns.current_scope.user == owner

    # The GET swapped in a fresh token and a fresh 60-day cookie.
    fresh = get_session(conn, :user_token)
    refute fresh == day_59
    assert Repo.get_by(UserToken, token: UserToken.hash(fresh))
    assert %{max_age: 5_184_000} = conn.resp_cookies[cookie]

    day_61 = Accounts.generate_user_session_token(owner)
    offset_user_token(day_61, -61, :day)
    conn = page_request("/", %{user_token: day_61})

    assert conn.halted
    assert redirected_to(conn) == ~p"/login"

    assert {:halt, socket} =
             UserAuth.on_mount(
               :require_authenticated,
               %{},
               %{"user_token" => day_61},
               live_socket()
             )

    assert socket.redirected == {:redirect, %{status: 302, to: ~p"/login"}}
  end

  @tag spec: "ontic.access.req.sixty_day_session"
  test "the remember-me cookie alone signs a fresh browser session in" do
    {cookie, _options} = UserAuth.remember_me_cookie()
    %{value: signed} = sign_in(owner_password()).resp_cookies[cookie]

    conn = build_conn() |> put_req_cookie(cookie, signed) |> get(~p"/")

    assert html_response(conn, 200) =~ ~s(id="home")
    assert Repo.get_by(UserToken, token: UserToken.hash(get_session(conn, :user_token)))
  end

  @tag spec: "ontic.access.req.deep_link_returns"
  test "a signed-out deep link is stored, and the next sign-in lands on it, else on /" do
    for path <- ["/look?x=1", "/?item=x"] do
      conn = page_request(path)

      assert conn.halted
      assert redirected_to(conn) == ~p"/login"
      assert get_session(conn, :user_return_to) == path

      conn = build_conn() |> init_test_session(user_return_to: path) |> sign_in(owner_password())

      assert redirected_to(conn) == path
      refute get_session(conn, :user_return_to)
    end

    assert redirected_to(sign_in(owner_password())) == "/"

    assert {:halt, socket} = UserAuth.on_mount(:require_authenticated, %{}, %{}, live_socket())
    assert socket.redirected == {:redirect, %{status: 302, to: ~p"/login"}}
  end

  @tag spec: "ontic.access.req.no_lockout"
  test "after 20 wrong passwords from 127.0.0.1 the right one still signs in" do
    for _attempt <- 1..20 do
      conn = sign_in("wrong-password")

      assert conn.remote_ip == {127, 0, 0, 1}
      assert redirected_to(conn) == ~p"/login"
      assert get_resp_header(conn, "retry-after") == []
      refute Phoenix.Flash.get(conn.assigns.flash, :error) =~ ~r/too many|try again later/i
    end

    conn = sign_in(owner_password())

    assert redirected_to(conn) == "/"
    assert Repo.get_by(UserToken, token: UserToken.hash(get_session(conn, :user_token)))
  end

  @tag spec: "ontic.access.req.sign_out"
  test "DELETE /logout deletes the token, so the cookie it set no longer signs in" do
    signed_in = sign_in(owner_password())
    token = get_session(signed_in, :user_token)

    assert signed_in |> recycle() |> get(~p"/login") |> redirected_to() == "/"

    signed_out = signed_in |> recycle() |> delete(~p"/logout")

    assert redirected_to(signed_out) == ~p"/login"
    refute Repo.get_by(UserToken, token: UserToken.hash(token))

    # The same cookies as before sign-out: the form again, and pages redirect.
    assert signed_in |> recycle() |> get(~p"/login") |> html_response(200) =~ ~s(id="login-form")
    assert page_request("/", %{user_token: token}) |> redirected_to() == ~p"/login"
  end

  @tag spec: "ontic.access.req.sign_out"
  test "DELETE /logout ends a week-old token and disconnects the session's live pages" do
    # The DELETE carries a 10-day-old token and must delete that one.
    signed_in = sign_in(owner_password())
    token = get_session(signed_in, :user_token)
    live_socket_id = get_session(signed_in, :live_socket_id)
    offset_user_token(token, -10, :day)
    OnticWeb.Endpoint.subscribe(live_socket_id)

    signed_out = signed_in |> recycle() |> delete(~p"/logout")

    assert redirected_to(signed_out) == ~p"/login"
    assert Repo.aggregate(UserToken, :count) == 0
    assert_receive %Phoenix.Socket.Broadcast{topic: ^live_socket_id, event: "disconnect"}
    assert page_request("/", %{user_token: token}) |> redirected_to() == ~p"/login"

    # A page GET swapped the old token first: sign-out deletes the new one and
    # still reaches pages mounted before the swap.
    signed_in = sign_in(owner_password())
    old = get_session(signed_in, :user_token)
    live_socket_id = get_session(signed_in, :live_socket_id)
    offset_user_token(old, -10, :day)
    swapped = signed_in |> recycle() |> get(~p"/login")
    new = get_session(swapped, :user_token)

    refute new == old
    assert get_session(swapped, :live_socket_id) == live_socket_id

    OnticWeb.Endpoint.subscribe(live_socket_id)
    signed_out = swapped |> recycle() |> delete(~p"/logout")

    assert redirected_to(signed_out) == ~p"/login"
    refute Repo.get_by(UserToken, token: UserToken.hash(new))
    assert_receive %Phoenix.Socket.Broadcast{topic: ^live_socket_id, event: "disconnect"}
    assert swapped |> recycle() |> get(~p"/login") |> html_response(200) =~ ~s(id="login-form")
  end
end
