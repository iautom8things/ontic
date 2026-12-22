defmodule OnticWeb.Plugs.LoopbackOnly do
  @moduledoc """
  Restricts setup and owner-claim routes to direct loopback connections from
  this machine (ontic.access.req.loopback_owner_claim).

  Refuses any request with 403 before a form renders or an action runs when:

    * `conn.remote_ip` is not IPv4 loopback (`127.0.0.0/8`), IPv6 loopback
      (`::1`), or IPv4-mapped IPv6 loopback (`::ffff:127.0.0.0/104`);
    * `conn.host` is not a loopback host (`127.0.0.1`, `localhost`, `::1`);
    * an `Origin` header is present and does not point cleanly at a loopback
      host (no userinfo, path, query, or fragment; rejects Tailnet origins);
    * any proxy, forwarding, or Tailscale identity header is present
      (`X-Forwarded-*`, `Tailscale-*`, `Forwarded`, `Via`, `X-Real-IP`,
      `True-Client-IP`, `CF-Connecting-IP`, or configured
      `OnticWeb.Plugs.TailnetUser` forwarding headers).

  LiveView WebSocket connects fail closed via `check_connect_info/1`, checking
  both the full HTTP upgrade verdict (`:auth_token` set by `OnticWeb.Endpoint`)
  and `:peer_data`, `:uri`, and `:x_headers`.
  """
  @behaviour Plug

  use OnticWeb, :html

  import Plug.Conn

  alias OnticWeb.Plugs.TailnetUser

  @proxy_headers ~w(
    x-ontic-proxy-token
    forwarded
    via
    x-real-ip
    true-client-ip
    cf-connecting-ip
  )

  @proxy_prefixes ~w(
    x-forwarded-
    tailscale-
  )

  @loopback_hosts MapSet.new(["127.0.0.1", "localhost", "::1", "[::1]"])
  @loopback_origin_regex ~r/\Ahttps?:\/\/(?:127\.0\.0\.1|localhost|\[::1\])(?::([1-9][0-9]{0,4}))?\z/i

  @doc "Exact non-prefixed headers whose presence marks a request as proxied or forwarded."
  @spec forbidden_headers() :: [String.t()]
  def forbidden_headers do
    extra =
      Ontic.Env.get(TailnetUser, [])
      |> Keyword.get(:forwarding_headers)
      |> case do
        list when is_list(list) -> Enum.map(list, &String.downcase/1)
        _ -> []
      end

    Enum.uniq(@proxy_headers ++ extra)
  end

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case check_conn(conn) do
      :ok -> conn
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "Checks a `Plug.Conn` against every direct-loopback invariant."
  @spec check_conn(Plug.Conn.t()) :: :ok | {:error, atom()}
  def check_conn(conn), do: check_conn(conn, :browser)

  # Older Fleet clients use the literal authority "peer" over the SSH tunnel.
  def check_conn(%Plug.Conn{} = conn, listener) do
    cond do
      not loopback_ip?(conn.remote_ip) ->
        {:error, :non_loopback_ip}

      not (loopback_host?(conn.host) or (listener == :agent and conn.host == "peer")) or
          not matching_host?(conn) ->
        {:error, :non_loopback_host}

      not allowed_origin?(conn) ->
        {:error, :non_loopback_origin}

      forwarded_headers?(conn.req_headers) ->
        {:error, :forwarded_request}

      true ->
        :ok
    end
  end

  @doc """
  Fail-closed check of LiveView `connect_info` fields on WebSocket mount.

  Requires `:auth_token` (the full `check_conn/1` verdict recorded on the
  upgrade request by `OnticWeb.Endpoint`), `:peer_data`, `:uri`, and
  `:x_headers` to all be present and pass direct-loopback validation.
  """
  @spec check_connect_info(Phoenix.LiveView.Socket.t()) :: :ok | {:error, atom()}
  def check_connect_info(%Phoenix.LiveView.Socket{private: %{connect_info: %Plug.Conn{} = conn}}) do
    check_conn(conn)
  end

  def check_connect_info(%Phoenix.LiveView.Socket{private: %{connect_info: %{}}} = socket) do
    auth_verdict = Phoenix.LiveView.get_connect_info(socket, :auth_token)
    peer_data = Phoenix.LiveView.get_connect_info(socket, :peer_data)
    uri = Phoenix.LiveView.get_connect_info(socket, :uri)
    x_headers = Phoenix.LiveView.get_connect_info(socket, :x_headers)

    cond do
      auth_verdict != :ok ->
        case auth_verdict do
          {:error, reason} -> {:error, reason}
          _ -> {:error, :missing_upgrade_verdict}
        end

      not (is_map(peer_data) and loopback_ip?(Map.get(peer_data, :address))) ->
        {:error, :non_loopback_ip}

      not (match?(%URI{}, uri) and loopback_host?(uri.host)) ->
        {:error, :non_loopback_host}

      not is_list(x_headers) ->
        {:error, :missing_x_headers}

      not valid_headers?(x_headers) ->
        {:error, :invalid_x_headers}

      forwarded_headers?(x_headers) ->
        {:error, :forwarded_request}

      true ->
        :ok
    end
  end

  def check_connect_info(_socket), do: {:error, :missing_connect_info}

  @doc "Whether `ip` is a loopback address (`127.0.0.0/8`, `::1`, or `::ffff:127.0.0.0/104`)."
  @spec loopback_ip?(term()) :: boolean()
  def loopback_ip?({127, _, _, _}), do: true
  def loopback_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  # IPv4-mapped IPv6 ::ffff:127.0.0.0/104 (high byte of 7th hextet is 127 = 0x7f).
  def loopback_ip?({0, 0, 0, 0, 0, 65535, hi, _lo}) when div(hi, 256) == 127, do: true
  def loopback_ip?(_), do: false

  @doc "Whether `host` names a local loopback host."
  @spec loopback_host?(term()) :: boolean()
  def loopback_host?(host) when is_binary(host) do
    MapSet.member?(@loopback_hosts, host |> String.trim() |> String.downcase())
  end

  def loopback_host?(_), do: false

  @doc "Whether any request header marks a proxied or Tailscale-forwarded hop."
  @spec forwarded_headers?(term()) :: boolean()
  def forwarded_headers?(headers) when is_list(headers) do
    forbidden = MapSet.new(forbidden_headers())

    Enum.any?(headers, fn
      {name, value} when is_binary(name) and is_binary(value) ->
        down = String.downcase(name)

        MapSet.member?(forbidden, down) or
          Enum.any?(@proxy_prefixes, &String.starts_with?(down, &1))

      # Fail closed on malformed header tuples instead of raising FunctionClauseError.
      _malformed ->
        true
    end)
  end

  def forwarded_headers?(_), do: false

  defp valid_headers?(headers) when is_list(headers) do
    Enum.all?(headers, fn
      {name, value} when is_binary(name) and is_binary(value) -> true
      _ -> false
    end)
  end

  # An absolute request target takes precedence over Host in Bandit.
  def matching_host?(conn) do
    host = if conn.host == "::1", do: "[::1]", else: String.downcase(conn.host)

    case get_req_header(conn, "host") do
      [] -> true
      [raw] -> String.downcase(raw) in [host, host <> ":" <> Integer.to_string(conn.port)]
      _ -> false
    end
  end

  defp allowed_origin?(conn) do
    case get_req_header(conn, "origin") do
      [] ->
        true

      [origin] ->
        case Regex.run(@loopback_origin_regex, origin) do
          [_full] ->
            true

          [_full, port_str] ->
            port = String.to_integer(port_str)
            port >= 1 and port <= 65_535

          nil ->
            false
        end

      _many ->
        false
    end
  end

  defp refuse(conn, reason) do
    conn
    |> Phoenix.Controller.put_root_layout(html: {OnticWeb.Layouts, :root})
    |> put_status(:forbidden)
    |> Phoenix.Controller.put_view(html: __MODULE__)
    |> Phoenix.Controller.render(:refused,
      page_title: "Refused",
      reason: reason
    )
    |> halt()
  end

  @doc false
  def refused(assigns) do
    ~H"""
    <main
      id="loopback-refused"
      class="flex min-h-dvh justify-center bg-canvas px-4 pt-14 pb-9 text-ink desk:px-5 desk:pt-24 desk:pb-12"
    >
      <div class="w-full max-w-86">
        <header class="mb-7 text-center">
          <h1 class="text-title font-bold tracking-tight">Ontic</h1>
        </header>
        <section
          role="alert"
          class="rounded-xl border border-line-strong bg-raised p-5"
        >
          <h2 class="mb-2 text-lead font-semibold">Setup only runs on this machine</h2>
          <p id="loopback-refusal" class="text-body-sm text-ink-2">
            Open setup directly on 127.0.0.1 from the machine running Ontic. Proxied, forwarded,
            and tailnet requests are refused.
          </p>
        </section>
      </div>
    </main>
    """
  end
end
