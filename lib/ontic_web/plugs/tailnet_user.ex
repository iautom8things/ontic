defmodule OnticWeb.Plugs.TailnetUser do
  @moduledoc """
  Lets a request that came through tailscale serve reach a page only when it
  carries the owner's tailnet login (ontic.access.req.tailnet_login_required).

  A request came through tailscale serve when it carries a
  `Tailscale-User-Login` header or any header in the forwarding set. Such a
  request passes only when `Tailscale-User-Login` equals the configured
  login. Every other one gets 403 before any form renders, with one line that
  names the header: `Tailscale-User-Login: <value seen>`, or "This request
  came through the tailnet with no Tailscale-User-Login header." An unset or
  empty login matches no request. A request straight to loopback with none of
  these headers skips the check and still needs the password.

  tailscale serve keeps the name that was asked for in `Host`. So the login
  counts only when `Host` is the name in the tailnet URL. At any other name, or
  with no URL set, the answer is a plain 403 that is the same for each login.

  Trusted HTTPS ingress uses a separate credential and an exact origin
  allowlist. Both paths run before socket dispatch and require owner login.

  Config, read on every request:

      config :ontic, OnticWeb.Plugs.TailnetUser,
        login: "owner@example.com",
        url: "https://ontic.example.ts.net",
        forwarding_headers: ["x-forwarded-for", ...]

  A4 reads `login` and `url` from the tailnet_login and tailnet_url files in
  `Ontic.Paths.config_dir/0`. `forwarding_headers`
  defaults to `default_forwarding_headers/0`, also when it is nil, and A4's smoke checks it against
  the real tailscale serve.
  """
  @behaviour Plug

  use OnticWeb, :html

  import Plug.Conn

  alias OnticWeb.Plugs.{LoopbackOnly, TrustedProxy}

  @login_header "tailscale-user-login"
  @forwarding_headers ~w(
    x-forwarded-for x-forwarded-host x-forwarded-proto forwarded
    tailscale-user-name tailscale-user-profile-pic tailscale-headers-info
  )

  @doc "The headers that mark a request as forwarded by tailscale serve."
  @spec default_forwarding_headers() :: [String.t()]
  def default_forwarding_headers, do: @forwarding_headers

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    config = Ontic.Env.get(__MODULE__, [])
    login = config |> Keyword.get(:login) |> blank_to_nil()

    # One header is a login; two or more never match and are named together.
    seen =
      case get_req_header(conn, @login_header) do
        [] -> nil
        [seen] -> seen
        many -> Enum.join(many, ", ")
      end

    cond do
      not LoopbackOnly.matching_host?(conn) or
          (config[:local_only] == true and not LoopbackOnly.loopback_ip?(conn.remote_ip)) ->
        deny(conn)

      proxy_request?(conn, config[:trusted_proxy]) ->
        TrustedProxy.call(conn, config[:trusted_proxy])

      seen == nil and not LoopbackOnly.forwarded_headers?(conn.req_headers) ->
        if (config[:local_only] || config[:trusted_proxy]) &&
             not LoopbackOnly.loopback_host?(conn.host),
           do: deny(conn),
           else: conn

      not forwarded?(conn, config) and is_nil(seen) ->
        deny(conn)

      seen != nil and not tailnet_host?(conn, config[:url]) ->
        deny(conn)

      seen != nil and seen == login and get_req_header(conn, @login_header) == [login] and
          known_headers?(conn, config) ->
        conn

      true ->
        refuse(conn, seen, login)
    end
  end

  defp proxy_request?(conn, proxy) do
    cond do
      get_req_header(conn, "x-ontic-proxy-token") != [] ->
        true

      is_nil(proxy) ->
        false

      ("https://" <> conn.host) in proxy.origins ->
        true

      true ->
        Enum.any?(get_req_header(conn, "origin"), fn value ->
          host = URI.parse(value).host
          is_binary(host) and ("https://" <> String.downcase(host)) in proxy.origins
        end)
    end
  end

  defp tailnet_host?(conn, url) do
    case URI.parse(url || "") do
      %URI{host: host} when host not in [nil, ""] ->
        String.downcase(conn.host) == String.downcase(host)

      _unset ->
        false
    end
  end

  defp deny(conn), do: conn |> send_resp(403, "Forbidden") |> halt()

  defp known_headers?(conn, config) do
    allowed = [
      @login_header
      | Enum.map(config[:forwarding_headers] || @forwarding_headers, &String.downcase/1)
    ]

    conn.req_headers
    |> Enum.reject(fn {name, _} -> name in allowed end)
    |> LoopbackOnly.forwarded_headers?()
    |> Kernel.not()
  end

  defp forwarded?(conn, config) do
    (Keyword.get(config, :forwarding_headers) || @forwarding_headers)
    |> Enum.any?(&(get_req_header(conn, String.downcase(&1)) != []))
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(login) do
    case String.trim(login) do
      "" -> nil
      login -> login
    end
  end

  defp refuse(conn, seen, login) do
    conn
    |> Phoenix.Controller.put_format("html")
    |> Phoenix.Controller.put_secure_browser_headers([])
    |> Phoenix.Controller.put_root_layout(html: {OnticWeb.Layouts, :root})
    |> put_status(:forbidden)
    |> Phoenix.Controller.put_view(html: __MODULE__)
    |> Phoenix.Controller.render(:refused,
      page_title: "Refused",
      seen: seen,
      configured?: login != nil
    )
    |> halt()
  end

  @doc false
  def refused(assigns) do
    ~H"""
    <main
      id="tailnet-refused"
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
          <h2 class="mb-2 text-lead font-semibold">Ontic only answers its owner</h2>
          <%= cond do %>
            <% @seen == nil -> %>
              <p id="tailnet-refusal" class="mb-3 text-body-sm text-ink-2">
                This request came through the tailnet with no Tailscale-User-Login header.
              </p>
            <% @configured? -> %>
              <p class="mb-3 text-body-sm text-ink-2">
                You reached Ontic as <b class="break-all">{@seen}</b>. Only the owner's tailnet
                login can open it.
              </p>
              <code id="tailnet-refusal" class={code_class()}>Tailscale-User-Login: {@seen}</code>
            <% true -> %>
              <p class="mb-3 text-body-sm text-ink-2">
                No tailnet login is set, so Ontic turns away every tailnet request. Put your login
                in the tailnet_login file in Ontic's config directory.
              </p>
              <code id="tailnet-refusal" class={code_class()}>Tailscale-User-Login: {@seen}</code>
          <% end %>
          <p class="text-meta text-graphite">
            If this is you on a new device, sign that device in to your tailnet account, then reload.
          </p>
        </section>
      </div>
    </main>
    """
  end

  defp code_class do
    "mb-3 block rounded-md bg-well px-3 py-2.5 font-mono text-caption break-all"
  end
end
