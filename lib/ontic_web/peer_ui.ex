defmodule OnticWeb.PeerUi do
  @moduledoc """
  Carries `/peer-ui/<machine>/...` to a linked machine and back: its setup pages, their assets and
  both sockets, for the frame of `OnticWeb.SetupPageLive` (ontic.decision.peer_ui_embed).

  That machine checks the link. Whether the owner asks is checked here alone: each request needs
  their sign-in, and a socket needs an `Origin` of this Ontic. No cookie of this Ontic goes there
  but the choice of the theme, and only the pass of the page comes back.

  While the owner has setup pages open only on their own machine (`OnticWeb.SetupPages.here?/0`),
  nothing is carried.

  `OnticWeb.Endpoint` calls it after the check of the address, before its own sockets.
  """
  import Plug.Conn

  alias Ontic.{Accounts, Fleet}
  alias Ontic.Accounts.Devices
  alias OnticWeb.Plugs.ThemeCookie
  alias OnticWeb.{PageLinks, SetupPages}
  alias Phoenix.Socket.Transport

  @pass "_ontic_page"
  @asks ~w(accept accept-encoding accept-language if-none-match user-agent)
  @answers ~w(cache-control content-encoding content-security-policy content-type etag location
              referrer-policy vary x-content-type-options x-permitted-cross-domain-policies)
  @frame_bytes 8_000_000
  @wait_ms to_timeout(second: 10)

  @doc "Answers a request below /peer-ui, and leaves every other `conn` as it is."
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(%{path_info: ["peer-ui", name | path]} = conn, session) do
    conn = read(conn, session)

    cond do
      sign_in(conn) == nil ->
        refuse(conn, 401, "Sign in first.")

      upgrade?(conn) and not own_origin?(conn) ->
        refuse(conn, 403, "Forbidden")

      turned_off?(conn) ->
        refuse(conn, 403, "Setup pages of linked machines do not open in here.")

      upgrade?(conn) ->
        socket(conn, name, path)

      conn.method not in ~w(GET HEAD) ->
        refuse(conn, 405, "Not allowed")

      # Opened by itself, it is the page around the frame.
      dest(conn) == "document" ->
        around(conn, name, path)

      true ->
        page(conn, name, path)
    end
  end

  # A link that was missed in such a frame must not show this machine's page as one of another.
  # Only files of threads stand in frames else.
  def call(%{path_info: path} = conn, _session) do
    if dest(conn) == "iframe" and List.first(path) != "files",
      do: refuse(conn, 404, "Not found"),
      else: conn
  end

  defp read(conn, session) do
    %{conn | secret_key_base: OnticWeb.Endpoint.config(:secret_key_base)}
    |> Plug.Session.call(Plug.Session.init(session))
    |> fetch_session()
    |> fetch_cookies()
  end

  defp sign_in(conn) do
    with token when is_binary(token) <- get_session(conn, :user_token),
         {_user, row} <- Accounts.get_user_by_session_token(token),
         do: row
  end

  # The page around the frame says so in its own words.
  defp turned_off?(conn),
    do: not SetupPages.here?() and (upgrade?(conn) or dest(conn) != "document")

  defp upgrade?(conn), do: get_req_header(conn, "upgrade") != []

  # The origins that the sockets of `OnticWeb.Endpoint` take. A build that lists none, as in dev,
  # takes the address that was asked.
  defp own_origin?(conn) do
    allowed =
      case Ontic.Env.get(OnticWeb.Endpoint, [])[:check_origin] do
        origins when is_list(origins) -> origins
        _none -> :conn
      end

    match?([_one], get_req_header(conn, "origin")) and
      not Transport.check_origin(
        conn,
        Phoenix.LiveView.Socket,
        OnticWeb.Endpoint,
        [check_origin: allowed],
        &Function.identity/1
      ).halted
  end

  defp dest(conn), do: conn |> get_req_header("sec-fetch-dest") |> List.first()

  defp around(conn, name, path) do
    conn
    |> put_resp_header("location", asked(conn, PageLinks.there(name, "/setup/" <> encoded(path))))
    |> send_resp(302, "")
    |> halt()
  end

  defp page(conn, name, path) do
    asks = for({key, _value} = header <- conn.req_headers, key in @asks, do: header)

    with {:ok, req} <- Fleet.Peer.rpc(name),
         {:ok, answer} <-
           Req.get(req,
             url: there(conn, path),
             headers: asks ++ cookies(conn) ++ SetupPages.serves(),
             raw: true,
             redirect: false,
             receive_timeout: @wait_ms
           ) do
      passed =
        for "_ontic_page=" <> _ = set <- Req.Response.get_header(answer, "set-cookie"),
            do: {"set-cookie", set}

      said =
        for {key, values} <- answer.headers, key in @answers, value <- values, do: {key, value}

      %{conn | resp_headers: said ++ passed}
      |> send_resp(answer.status, if(conn.method == "HEAD", do: "", else: answer.body))
      |> halt()
    else
      _offline -> refuse(conn, 502, "#{name} does not answer.")
    end
  end

  # The pass gets new time first, so a page that was open for long goes on with what was typed.
  defp socket(conn, name, path) do
    with {:ok, set} <- SetupPages.pass(name, cookies(conn)),
         headers = passed(conn, set) ++ SetupPages.serves(),
         {:ok, there} <- Fleet.Dial.open(name, there(conn, path), headers) do
      # What says that this sign-in ended.
      device =
        with %{device_id: "" <> id} <- sign_in(conn), do: Devices.topic(id), else: (_ -> nil)

      state =
        Map.merge(there, %{
          signed_in: [get_session(conn, "live_socket_id"), device],
          setup_page?: true
        })

      conn
      |> WebSockAdapter.upgrade(OnticWeb.Peer.Relay, state,
        timeout: 90_000,
        max_frame_size: @frame_bytes
      )
      |> halt()
    else
      :refused -> refuse(conn, 403, "Forbidden")
      {:refused, status} -> refuse(conn, status, "Refused")
      _away -> refuse(conn, 503, "#{name} does not answer.")
    end
  end

  defp there(conn, path), do: asked(conn, "/peer/v1/page/" <> encoded(path))

  defp asked(%{query_string: ""}, path), do: path
  defp asked(conn, path), do: path <> "?" <> conn.query_string

  defp encoded(path),
    do: Enum.map_join(path, "/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))

  defp cookies(conn), do: cookie(Map.take(conn.req_cookies, [@pass, ThemeCookie.cookie()]))

  defp passed(conn, set) do
    new =
      for "_ontic_page=" <> rest <- set,
          into: %{},
          do: {@pass, rest |> String.split(";", parts: 2) |> hd()}

    conn.req_cookies |> Map.take([@pass]) |> Map.merge(new) |> cookie()
  end

  defp cookie(kept) when kept == %{}, do: []

  defp cookie(kept),
    do: [{"cookie", Enum.map_join(kept, "; ", fn {key, value} -> "#{key}=#{value}" end)}]

  defp refuse(conn, status, words) do
    conn |> put_resp_content_type("text/plain") |> send_resp(status, words) |> halt()
  end
end
