defmodule Ontic.Bw.Bridge.HTTP do
  @moduledoc false
  require Logger

  def request(config, opts) do
    options = Keyword.merge(Ontic.Env.get(:req_options, []), opts)

    with url when is_binary(url) <- options[:url],
         {:ok, %URI{scheme: "https", host: host, port: 443, userinfo: nil}} <- URI.new(url),
         true <- host in [Ontic.Bw.Bridge.GitHubIssues.host(), "api.linear.app"] do
      send_request(config, options)
    else
      _ -> {:error, :invalid_url}
    end
  end

  defp send_request(config, opts) do
    options =
      Keyword.merge(opts, retry: false, redirect: false, receive_timeout: to_timeout(second: 10))

    options = if config[:plug], do: Keyword.put(options, :plug, config.plug), else: options

    case Req.request(options) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: 429}} ->
        {:error, :rate_limited}

      {:ok, %{status: 403} = response} ->
        if Req.Response.get_header(response, "x-ratelimit-remaining") == ["0"] or
             Req.Response.get_header(response, "retry-after") != [],
           do: {:error, :rate_limited},
           else: {:error, :revoked}

      {:ok, %{status: 401}} ->
        {:error, :revoked}

      {:ok, %{status: 400, body: %{"errors" => errors}}} ->
        case graphql_error(errors) do
          {:error, reason} when reason in [:graphql, :malformed] -> {:error, {:http, 400}}
          error -> error
        end

      {:ok, %{status: status}} ->
        {:error, {:http, status}}

      {:error, error} ->
        Logger.warning(
          "#{URI.parse(opts[:url]).host} did not answer: " <> Exception.message(error)
        )

        {:error, :offline}
    end
  end

  def graphql_error(errors) when is_list(errors) do
    codes = for %{"extensions" => %{"code" => code}} <- errors, is_binary(code), do: code

    cond do
      "RATELIMITED" in codes -> {:error, :rate_limited}
      "UNAUTHENTICATED" in codes or "FORBIDDEN" in codes -> {:error, :revoked}
      errors == [] or not Enum.all?(errors, &is_map/1) -> {:error, :malformed}
      "BAD_USER_INPUT" in codes or "GRAPHQL_VALIDATION_FAILED" in codes -> {:error, :rejected}
      true -> {:error, :graphql}
    end
  end

  def graphql_error(_), do: {:error, :malformed}
end
