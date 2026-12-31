defmodule OnticWeb.UserAuth do
  @moduledoc """
  Signs the owner in and out, and guards every page behind sign-in
  (ontic.access).

  A sign-in stores a session token in the session and in a signed remember-me
  cookie. Both last 60 days, the token's validity in Ontic.Accounts.UserToken,
  so the phone stays signed in (ontic.access.req.sixty_day_session). A token a
  week old or more is swapped for a fresh one on the next page GET, so a device
  in use never meets the 60-day edge.

  The router's `live_session :ontic` pipes `require_authenticated_user/2` and
  mounts `on_mount(:require_authenticated, ...)`. A signed-out GET stores its
  path and query string, and the next sign-in lands there, or on / with none
  stored (ontic.access.req.deep_link_returns).
  """
  use OnticWeb, :verified_routes

  import Plug.Conn
  import Phoenix.Controller

  alias Ontic.Accounts
  alias Ontic.Accounts.{Devices, Scope, UserToken}
  alias OnticWeb.Plugs.LoopbackOnly

  @remember_me_cookie "_ontic_web_user_remember_me"
  @remember_me_options [
    sign: true,
    max_age: UserToken.session_validity_in_days() * 24 * 60 * 60,
    same_site: "Lax"
  ]
  @reissue_age_in_days 7

  # Pages live in `live_session :ontic`; A3b mounts the home page at /.
  @signed_in_path "/"

  @doc "The remember-me cookie's name and options, as every sign-in writes it."
  @spec remember_me_cookie() :: {String.t(), keyword()}
  def remember_me_cookie, do: {@remember_me_cookie, @remember_me_options}

  @doc """
  Signs `user` in on this device: a new session with a new token, the
  remember-me cookie, then a redirect to the stored return path or /.
  """
  @spec log_in_user(Plug.Conn.t(), Accounts.User.t()) :: Plug.Conn.t()
  def log_in_user(conn, user) do
    return_to = get_session(conn, :user_return_to)
    token = Accounts.generate_user_session_token(user)

    conn
    |> renew_session()
    |> put_token(token)
    |> redirect(to: return_to || @signed_in_path)
  end

  @doc """
  Gives this browser `token`'s session and nothing that outlives it: a new
  session with no remember-me cookie. A page capture enters with it
  (`Ontic.Parts.Snap.page/4`), which made the token and deletes it.
  """
  @spec enter(Plug.Conn.t(), binary()) :: Plug.Conn.t()
  def enter(conn, token) do
    # It is no device of the owner's, so their list does not show it.
    conn |> renew_session() |> put_token_in_session(token) |> put_session(:unlisted, true)
  end

  @doc """
  Signs out: deletes the session's token, so its cookies stop authenticating,
  disconnects its live pages and lands on /login.
  """
  @spec log_out_user(Plug.Conn.t()) :: Plug.Conn.t()
  def log_out_user(conn) do
    if token = get_session(conn, :user_token), do: Accounts.delete_user_session_token(token)

    if live_socket_id = get_session(conn, :live_socket_id) do
      OnticWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
    |> renew_session()
    |> delete_resp_cookie(@remember_me_cookie, @remember_me_options)
    |> redirect(to: ~p"/login")
  end

  @doc """
  Assigns `:current_scope` from the session token, or from the remember-me
  cookie when the session has none. An unknown or expired token assigns nil.
  """
  @spec fetch_current_scope_for_user(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def fetch_current_scope_for_user(conn, _opts) do
    with {token, conn} <- ensure_user_token(conn),
         {user, row} <- Accounts.get_user_by_session_token(token) do
      agent = conn |> get_req_header("user-agent") |> List.first()
      device = device(row, get_session(conn), agent)

      conn
      |> assign(:current_scope, Scope.for_user(user, device))
      |> maybe_reissue_token(user, row.inserted_at, device)
    else
      nil -> assign(conn, :current_scope, nil)
    end
  end

  @doc """
  Lets a signed-in request through. A signed-out one redirects to /login, and
  a GET stores its path and query string for the next sign-in.
  """
  @spec require_authenticated_user(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def require_authenticated_user(conn, _opts) do
    if signed_in?(conn.assigns[:current_scope]) do
      conn
    else
      conn
      |> maybe_store_return_to()
      |> redirect(to: ~p"/login")
      |> halt()
    end
  end

  @doc """
  Refuses `/setup` with 404 as soon as an owner exists
  (ontic.access.req.loopback_owner_claim).
  """
  @spec require_no_owner(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def require_no_owner(conn, _opts) do
    if Accounts.owner_exists?() do
      owner_exists_not_found(conn)
    else
      conn
    end
  end

  @doc "Responds 404 Not Found when an owner already exists."
  @spec owner_exists_not_found(Plug.Conn.t()) :: Plug.Conn.t()
  def owner_exists_not_found(conn) do
    conn
    |> put_status(:not_found)
    |> Phoenix.Controller.put_view(html: OnticWeb.ErrorHTML)
    |> Phoenix.Controller.render(:"404")
    |> halt()
  end

  @doc """
  LiveView mounts:

    * `:require_authenticated` for `live_session :ontic`: assigns
      `:current_scope`, or redirects to /login when no one is signed in.
    * `:redirect_if_authenticated` for `live_session :login`: sends a
      signed-in owner to /.
    * `:require_setup_loopback` for `live_session :setup`: verifies direct
      loopback on WebSocket mount and redirects to `/login` if an owner was
      claimed concurrently.
  """
  def on_mount(:require_setup_loopback, _params, _session, socket) do
    cond do
      Accounts.owner_exists?() ->
        {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/login")}

      Phoenix.LiveView.connected?(socket) and LoopbackOnly.check_connect_info(socket) != :ok ->
        {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/login")}

      true ->
        {:cont, socket}
    end
  end

  def on_mount(:require_authenticated, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if signed_in?(socket.assigns.current_scope) do
      OnticWeb.WidgetController.bind_session(session)
      {:cont, socket}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/login")}
    end
  end

  def on_mount(:redirect_if_authenticated, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if signed_in?(socket.assigns.current_scope) do
      {:halt, Phoenix.LiveView.redirect(socket, to: @signed_in_path)}
    else
      {:cont, socket}
    end
  end

  defp mount_current_scope(socket, session) do
    Phoenix.Component.assign_new(socket, :current_scope, fn ->
      with token when is_binary(token) <- session["user_token"],
           {user, row} <- Accounts.get_user_by_session_token(token) do
        Scope.for_user(user, device(row, session, agent(socket)))
      else
        _ -> nil
      end
    end)
  end

  defp device(_row, %{"unlisted" => true}, _agent), do: nil
  defp device(row, _session, agent), do: Devices.meet(row, agent)

  # A page that stayed open through an update comes only here.
  defp agent(socket) do
    if Phoenix.LiveView.connected?(socket),
      do: Phoenix.LiveView.get_connect_info(socket, :user_agent)
  end

  defp signed_in?(%Scope{user: %Accounts.User{}}), do: true
  defp signed_in?(_scope), do: false

  defp ensure_user_token(conn) do
    if token = get_session(conn, :user_token) do
      {token, conn}
    else
      conn = fetch_cookies(conn, signed: [@remember_me_cookie])

      if token = conn.cookies[@remember_me_cookie] do
        {token, put_token_in_session(conn, token)}
      end
    end
  end

  # Only a GET swaps the token. POST /login and DELETE /logout act on the token
  # the session carries, so sign-out deletes that one and a refused password
  # inserts none. The swap keeps live_socket_id, so sign-out still disconnects
  # pages mounted before it.
  defp maybe_reissue_token(%Plug.Conn{method: "GET"} = conn, user, inserted_at, device) do
    if DateTime.diff(DateTime.utc_now(), inserted_at, :day) >= @reissue_age_in_days do
      token = Accounts.generate_user_session_token(user, device)

      conn
      |> put_session(:user_token, token)
      |> put_resp_cookie(@remember_me_cookie, token, @remember_me_options)
    else
      conn
    end
  end

  defp maybe_reissue_token(conn, _user, _inserted_at, _device), do: conn

  defp put_token(conn, token) do
    conn
    |> put_token_in_session(token)
    |> put_resp_cookie(@remember_me_cookie, token, @remember_me_options)
  end

  defp put_token_in_session(conn, token) do
    conn
    |> put_session(:user_token, token)
    |> put_session(:live_socket_id, "users_sessions:#{Base.url_encode64(token)}")
  end

  # A new session id and an empty session, so a session fixed before sign-in
  # or left after sign-out carries nothing over.
  defp renew_session(conn) do
    delete_csrf_token()

    conn
    |> configure_session(renew: true)
    |> clear_session()
  end

  defp maybe_store_return_to(%Plug.Conn{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn
end
