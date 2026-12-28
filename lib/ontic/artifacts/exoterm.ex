defmodule Ontic.Artifacts.Exoterm do
  @moduledoc """
  Reads an Exoterm artifact's source for a preview
  (ontic.artifacts.exoterm_preview). It only reads.

  `read/1` answers `{:ok, page}` with the page's `:source`, its `:type`
  (`"html"` or `"markdown"`) and its `:version`, or `{:error, words}` for
  the owner. With a token it asks Exoterm's API, else mcpd when its release
  serves `exoterm-artifacts`. The token never leaves the request's header.

  Config, `config :ontic, Ontic.Artifacts.Exoterm`: `:reader` (a module
  with `read/1`, which a test puts in place) and `:token` (default: the
  `EXOTERM_HARNESS_TOKEN` the `exoterm` CLI reads; nil for none).
  """

  require Logger

  alias Ontic.Artifacts.Cache
  alias Ontic.{HostCatalog, Mcpd}

  @mount "exoterm-artifacts"
  @timeout to_timeout(second: 10)

  @type page :: %{source: String.t(), type: String.t(), version: pos_integer() | nil}
  @callback read(id :: String.t()) :: {:ok, page()} | {:error, String.t()}

  @doc "mcpd's mount for Exoterm's artifacts."
  def mount, do: @mount

  @doc "Whether mcpd serves Exoterm's artifacts, by the last look at this machine."
  @spec mounted?() :: boolean()
  def mounted? do
    host = HostCatalog.snapshot()
    not host.mcpd_off? and Enum.any?(host.mounts, &(&1.name == @mount))
  end

  @doc """
  The page's source, from the last two minutes or fresh. `version` keys the cache: the
  publish's version, or its time when Exoterm named none.
  """
  @spec read(String.t(), term()) :: {:ok, page()} | {:error, String.t()}
  def read(id, version \\ nil) do
    reader = config()[:reader]

    cond do
      not (id =~ ~r/\A[0-9A-Za-z-]+\z/) -> {:error, "This page has no Exoterm id Ontic can read."}
      reader -> reader.read(id)
      true -> Cache.fetch({:exoterm, id, version}, fn -> live(id) end)
    end
  end

  defp live(id) do
    cond do
      token = token() -> api(id, token)
      mounted?() -> mcpd(id)
      true -> {:error, "Ontic has no way to read Exoterm on this machine. Open the page instead."}
    end
  end

  defp api(id, token) do
    [
      base_url: Ontic.Env.get(:exoterm_url, "https://exoterm.dev"),
      url: "/api/artifacts/#{id}/source",
      headers: [{"x-exoterm-token", token}],
      retry: false,
      redirect: false,
      decode_body: false,
      receive_timeout: @timeout
    ]
    |> Keyword.merge(Ontic.Env.get(:req_options, []))
    |> Req.get()
    |> case do
      {:ok, %{status: 200, body: body} = response} when is_binary(body) ->
        type = response |> Req.Response.get_header("content-type") |> List.first("")
        version = response |> Req.Response.get_header("x-exoterm-version") |> List.first("")
        page(body, type, version)

      {:ok, %{status: status}} when status in [401, 403] ->
        {:error, "Exoterm refused Ontic's token. Open the page instead."}

      {:ok, %{status: 404}} ->
        {:error, "Exoterm has no such page for you. It may have been deleted."}

      {:ok, %{status: status}} ->
        {:error, "Exoterm answered #{status}. Try again in a moment."}

      {:error, error} ->
        Logger.warning("Exoterm did not answer: " <> Exception.message(error))
        {:error, "Exoterm did not answer. Try again in a moment."}
    end
  end

  defp mcpd(id) do
    with {:ok, %{"content" => content} = result} <-
           Mcpd.Client.call("artifact_read", %{"id" => id}, receive_timeout: @timeout),
         text when is_binary(text) <- Enum.find_value(content, & &1["text"]) do
      case {result["isError"], Jason.decode(text)} do
        {true, _json} ->
          {:error, "Exoterm could not read this page: #{String.slice(text, 0, 200)}"}

        {_ok, {:ok, %{"truncated" => true}}} ->
          {:error, "This page is too large to show here. Open it instead."}

        {_ok, {:ok, %{"source" => source, "version" => %{} = version}}} ->
          page(source, version["content_type"], version["number"])

        _other ->
          {:error, "Exoterm's answer held no page. Try again in a moment."}
      end
    else
      {:error, words} -> {:error, words}
      _other -> {:error, "Exoterm's answer held no page. Try again in a moment."}
    end
  end

  defp page(source, type, version) do
    if String.valid?(source) do
      type = if to_string(type) =~ "markdown", do: "markdown", else: "html"
      {:ok, %{source: source, type: type, version: number(version)}}
    else
      {:error, "This page is not text, so Ontic can't show it here. Open it instead."}
    end
  end

  defp number(n) when is_integer(n), do: n

  defp number(text) do
    case Integer.parse(to_string(text)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp token do
    case Keyword.get_lazy(config(), :token, fn -> System.get_env("EXOTERM_HARNESS_TOKEN") end) do
      "" <> token when token != "" -> token
      _none -> nil
    end
  end

  defp config, do: Ontic.Env.get(__MODULE__, [])
end
