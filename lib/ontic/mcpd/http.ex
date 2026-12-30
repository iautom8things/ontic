defmodule Ontic.Mcpd.HTTP do
  @moduledoc """
  `Ontic.Mcpd.Client` over HTTP on loopback.

  Tool calls go to mcpd's MCP endpoint, `POST /mcp/<mount>`: initialize,
  notifications/initialized, then tools/call with the session id mcpd gave,
  each with `X-Mcpd-Token` (the client token), `X-Mcpd-Client: ontic` and
  `X-Mcpd-Ontic-Auth`, plus `X-Mcpd-Profile` when the `:profile` option
  names one (every Jira read, a work-domain hold's submit). A response may
  come as JSON or as an SSE stream. A submit adds `_meta.ontic` to the
  tools/call and waits up to 35 minutes, past the 31 a card can wait in
  mcpd.

  The card API goes to `/ontic/*` with `Authorization: Bearer` derived
  from mcpd's ontic.key (`Ontic.Mcpd.Keys`). A refusal comes back as
  `{:refused, code, message}` with mcpd's code (`digest`, `short_name`,
  `not_found`, `bad_request`, `invalid`); a refused bearer, a missing key
  file or an unreachable mcpd as `{:failing, message}`, which names the key
  file when the bearer is the trouble.

  Options, over `config :ontic, Ontic.Mcpd`:

    * `:base_url` - default `http://127.0.0.1:7425`;
    * `:token` - the client token; default the `token` file in mcpd's
      config dir (`Ontic.Mcpd.Keys`);
    * `:dir` - mcpd's config dir, where `token` and `ontic.key` live.

  In the test environment a base URL on port 7425 is refused before any
  request, so a test reaches only a Req.Test stub or a scratch mcpd on a
  free port. Errors name the tool or route and what went wrong, never a
  header.
  """
  @behaviour Ontic.Mcpd.Client

  alias Ontic.Mcpd.Keys

  @live_port 7425
  @refuse_live_port Mix.env() == :test
  @protocol "2025-11-25"
  @submit_timeout to_timeout(minute: 35)
  @api_timeout to_timeout(second: 20)
  @events_timeout to_timeout(second: 30)

  @impl Ontic.Mcpd.Client
  def call_tool(mount, tool, arguments, opts) do
    read_result(tools_call(mount, tool, read_params(tool, arguments), opts))
  end

  @impl Ontic.Mcpd.Client
  def submit(mount, tool, arguments, meta, opts) do
    params = %{"name" => tool, "arguments" => arguments, "_meta" => %{"ontic" => meta}}
    tools_call(mount, tool, params, Keyword.put_new(opts, :receive_timeout, @submit_timeout))
  end

  @impl Ontic.Mcpd.Client
  def list_cards(opts), do: api(:get, "/ontic/cards", nil, opts)

  @impl Ontic.Mcpd.Client
  def decide(body, opts), do: api(:post, "/ontic/cards/decide", body, opts)

  @impl Ontic.Mcpd.Client
  def outcome(hold_ref, opts), do: api(:get, "/ontic/holds/" <> URI.encode(hold_ref), nil, opts)

  @impl Ontic.Mcpd.Client
  def close_session(sid, body, opts) do
    path = "/ontic/sessions/" <> URI.encode(sid, &URI.char_unreserved?/1) <> "/close"
    api(:post, path, body, opts, to_timeout(second: 2))
  end

  @impl Ontic.Mcpd.Client
  def reconcile_sessions(body, opts), do: api(:post, "/ontic/sessions/reconcile", body, opts)

  # mcpd gives each mount 20 seconds, so Ontic waits a little longer.
  @impl Ontic.Mcpd.Client
  def events_probe(opts) do
    {mount, opts} = Keyword.pop(opts, :mount)
    query = if mount, do: "?" <> URI.encode_query(mount: mount), else: ""
    api(:get, "/ontic/events/probe" <> query, nil, opts, @events_timeout)
  end

  @impl Ontic.Mcpd.Client
  def events_read(body, opts), do: api(:post, "/ontic/events/read", body, opts, @events_timeout)

  ## The MCP endpoint

  @doc "Runs a sequence of tool reads against one initialized MCP session."
  def with_session(mount, first_tool, opts, run) do
    case open_session(mount, first_tool, opts) do
      {:ok, req} ->
        run.(fn tool, arguments ->
          read_result(tools_request(req, tool, read_params(tool, arguments)))
        end)

      {:error, {_kind, message}} ->
        {:error, message}
    end
  end

  defp read_params(tool, arguments), do: %{"name" => tool, "arguments" => arguments}

  defp read_result({:ok, result}), do: {:ok, result}
  defp read_result({:error, {_kind, message}}), do: {:error, message}

  defp tools_call(mount, tool, params, opts) do
    with {:ok, req} <- open_session(mount, tool, opts), do: tools_request(req, tool, params)
  end

  defp tools_request(req, tool, params) do
    id = System.unique_integer([:positive, :monotonic]) + 2
    request(req, tool, id, "tools/call", params)
  end

  defp open_session(mount, tool, opts) do
    opts = config(opts)
    base_url = base_url(opts)

    with :ok <- allowed(base_url) |> unreachable(),
         {:ok, token} <- token(opts) |> unreachable(),
         {:ok, auth} <- Keys.beam_auth(opts) |> unreachable() do
      headers =
        [
          {"x-mcpd-token", token},
          {"x-mcpd-client", "ontic"},
          {"x-mcpd-ontic-auth", auth},
          {"accept", "application/json, text/event-stream"},
          {"content-type", "application/json"},
          {"mcp-protocol-version", @protocol}
        ] ++ profile(opts[:profile])

      req =
        Req.new(
          [
            base_url: base_url,
            url: "/mcp/#{mount}",
            method: :post,
            retry: false,
            decode_body: false,
            receive_timeout: Keyword.get(opts, :receive_timeout, @api_timeout),
            headers: headers
          ] ++ Ontic.Env.get(:req_options, [])
        )

      with {:ok, session} <- initialize(req, tool, opts),
           req = Req.Request.put_header(req, "mcp-session-id", session),
           :ok <- initialized(req, tool) do
        {:ok, req}
      end
    end
  end

  defp unreachable(:ok), do: :ok
  defp unreachable({:ok, value}), do: {:ok, value}
  defp unreachable({:error, message}), do: {:error, {:unreachable, message}}

  defp profile(nil), do: []
  defp profile(name), do: [{"x-mcpd-profile", name}]

  defp allowed(base_url) do
    if URI.parse(base_url).port == @live_port &&
         (@refuse_live_port || System.get_env("ONTIC_LANE") || System.get_env("ONTIC_STAGE_MODE")),
       do:
         {:error, "Refused mcpd on port #{@live_port}: isolated runs never reach the live mcpd."},
       else: :ok
  end

  # A blank token, given or in the file, counts as none.
  defp token(opts) do
    case present(Keyword.get(opts, :token)) do
      nil -> Keys.client_token(opts)
      token -> {:ok, token}
    end
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp present(_value), do: nil

  defp initialize(req, tool, opts) do
    params = %{
      "protocolVersion" => @protocol,
      "capabilities" => %{},
      "clientInfo" => %{"name" => "ontic", "version" => version()}
    }

    case post(req, %{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => params}) do
      {:ok, %Req.Response{status: 200} = response} ->
        case Req.Response.get_header(response, "mcp-session-id") do
          [session | _] -> {:ok, session}
          [] -> {:error, {:refused, "mcpd gave no session for #{tool}."}}
        end

      {:ok, %Req.Response{status: status}} when status in [401, 403] ->
        {:error,
         {:refused,
          "mcpd answered #{status} to initialize for #{tool}. Check #{Keys.key_path(opts)}."}}

      {:ok, %Req.Response{status: status}} ->
        {:error, {before_card(status), "mcpd answered #{status} to initialize for #{tool}."}}

      {:error, why} ->
        {:error, {:unreachable, "mcpd could not be reached for #{tool}: #{why}."}}
    end
  end

  defp initialized(req, tool) do
    case post(req, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status}} ->
        {:error, {before_card(status), "mcpd answered #{status} to initialized for #{tool}."}}

      {:error, why} ->
        {:error, {:unreachable, "mcpd could not be reached for #{tool}: #{why}."}}
    end
  end

  # Before tools/call no card can exist: a 5xx is worth another try later,
  # a 4xx (a fenced mount, a refused token) is not.
  defp before_card(status) when status >= 500, do: :unreachable
  defp before_card(_status), do: :refused

  # Once tools/call is out, mcpd may hold a card for it, so a broken call
  # is never one that made no card.
  defp request(req, tool, id, method, params) do
    case post(req, %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) do
      {:ok, %Req.Response{status: 200} = response} ->
        case message(response, id) do
          {:ok, %{"result" => result}} ->
            {:ok, result}

          {:ok, %{"error" => %{"message" => message}}} ->
            {:error, {:refused, "mcpd refused #{tool}: #{redact(message, req)}"}}

          _ ->
            {:error, {:broken, "mcpd's answer to #{tool} was not JSON-RPC."}}
        end

      {:ok, %Req.Response{status: status}} ->
        {:error, {:broken, "mcpd answered #{status} to #{tool}."}}

      {:error, why} ->
        {:error, {:broken, "mcpd could not be reached for #{tool}: #{why}."}}
    end
  end

  defp redact(message, req) do
    ["x-mcpd-token", "x-mcpd-ontic-auth"]
    |> Enum.flat_map(&Req.Request.get_header(req, &1))
    |> Enum.reduce(message, &String.replace(&2, &1, "[redacted]"))
  end

  defp post(req, body) do
    case Req.request(req, body: Jason.encode!(body)) do
      {:ok, response} -> {:ok, response}
      {:error, exception} -> {:error, reason(exception)}
    end
  end

  # Words only: an exception struct can carry the request, and the request
  # carries the token.
  defp reason(exception), do: Ontic.Reason.connection(exception)

  # The JSON-RPC message with this id, from a JSON body or an SSE stream.
  defp message(response, id) do
    body = IO.iodata_to_binary(response.body)

    if Enum.any?(Req.Response.get_header(response, "content-type"), &(&1 =~ "text/event-stream")) do
      body
      |> String.split(~r/\r?\n\r?\n/)
      |> Enum.find_value(:error, fn event ->
        data =
          for "data:" <> rest <- String.split(event, ~r/\r?\n/), do: String.trim_leading(rest)

        with [_ | _] <- data,
             {:ok, %{"id" => ^id} = message} <- Jason.decode(Enum.join(data, "\n")) do
          {:ok, message}
        else
          _ -> nil
        end
      end)
    else
      Jason.decode(body)
    end
  end

  ## The loopback API

  defp api(method, path, body, opts, timeout \\ @api_timeout) do
    opts = config(opts)
    base_url = base_url(opts)

    with :ok <- allowed(base_url) |> failing(),
         {:ok, bearer} <- Keys.bearer(opts) |> failing() do
      req =
        Req.new(
          [
            base_url: base_url,
            url: path,
            method: method,
            retry: false,
            decode_body: false,
            receive_timeout: timeout,
            headers: [{"authorization", "Bearer " <> bearer}]
          ] ++
            if(body, do: [json: body], else: []) ++
            Ontic.Env.get(:req_options, [])
        )

      case Req.request(req) do
        {:ok, %Req.Response{status: 200, body: body}} ->
          case Jason.decode(IO.iodata_to_binary(body)) do
            {:ok, %{} = decoded} -> {:ok, decoded}
            _ -> {:error, {:failing, "mcpd's answer to #{path} was not a JSON object."}}
          end

        # A refused bearer has no code. A 401 or 403 with one is about the service behind mcpd.
        {:ok, %Req.Response{status: status, body: body}} ->
          case Jason.decode(IO.iodata_to_binary(body)) do
            {:ok, %{"refusal" => "rate_limited", "retry_after_s" => seconds, "error" => error}}
            when is_integer(seconds) and seconds > 0 ->
              {:error, {:wait, seconds, error}}

            {:ok, %{"refusal" => code, "error" => error}} ->
              {:error, {:refused, code, error}}

            _ when status in [401, 403] ->
              {:error,
               {:failing,
                "mcpd refused Ontic's bearer on #{path}. It derives from #{Keys.key_path(opts)}; check that file matches mcpd's."}}

            _ ->
              {:error, {:failing, "mcpd answered #{status} to #{path}."}}
          end

        {:error, exception} ->
          {:error,
           {transport_failure(path),
            "mcpd could not be reached for #{path}: #{reason(exception)}."}}
      end
    end
  end

  defp transport_failure("/ontic/cards"), do: :unreachable
  defp transport_failure(_path), do: :failing

  defp failing(:ok), do: :ok
  defp failing({:ok, value}), do: {:ok, value}
  defp failing({:error, message}), do: {:error, {:failing, message}}

  defp config(opts), do: Keyword.merge(Ontic.Env.get(Ontic.Mcpd, []), opts)

  @doc "Where mcpd answers: `:base_url` of `opts` or of the config, unchecked, or the default."
  @spec base_url(keyword()) :: term()
  def base_url(opts \\ []),
    do: opts |> config() |> Keyword.get(:base_url, "http://127.0.0.1:#{@live_port}")

  defp version do
    case :application.get_key(:ontic, :vsn) do
      {:ok, vsn} -> List.to_string(vsn)
      :undefined -> "0.0.0"
    end
  end
end
