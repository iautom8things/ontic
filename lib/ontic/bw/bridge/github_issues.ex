defmodule Ontic.Bw.Bridge.GitHubIssues do
  @moduledoc "Poll repository issues in creation order. GitHub includes pull requests in page counts."
  @behaviour Ontic.Bw.Bridge
  alias Ontic.Bw.Bridge
  alias Ontic.Bw.Bridge.HTTP

  @endpoint "https://api.github.com/repos/:owner/:repo/issues"
  @host URI.new!(@endpoint).host
  def host, do: @host

  def validate_scope(scope) when is_binary(scope) do
    if Regex.match?(~r/\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\/[A-Za-z0-9_.-]{1,100}\z/, scope) and
         Path.basename(scope) not in [".", ".."] and byte_size(hd(String.split(scope, "/"))) <= 39,
       do: :ok,
       else: {:error, :invalid_scope}
  end

  def validate_scope(_), do: {:error, :invalid_scope}

  @impl Bridge
  def pull(config, cursor) when is_nil(cursor) or (is_integer(cursor) and cursor > 0) do
    page = cursor || 1

    with {:ok, rows} when is_list(rows) <-
           request(config, "",
             params: [state: "all", sort: "created", direction: "asc", page: page, per_page: 100]
           ) do
      {:ok, Enum.reject(rows, &match?(%{"pull_request" => _}, &1)),
       if(length(rows) == 100, do: page + 1)}
    else
      {:ok, _} -> {:error, :malformed}
      error -> error
    end
  end

  def pull(_, _), do: {:error, :invalid_cursor}

  @impl Bridge
  def normalize(%{"pull_request" => _}), do: {:error, :wrong_issue}

  def normalize(%{"number" => n, "title" => title})
      when is_integer(n) and n > 0 and is_binary(title),
      do: %{id: Integer.to_string(n), title: title}

  def normalize(_), do: {:error, :malformed}

  @impl Bridge
  defdelegate plan(base, local, remote), to: Bridge

  @impl Bridge
  def lookup(config, id), do: issue(config, id, [])

  @impl Bridge
  def apply(config, %{id: id, title: title}),
    do: issue(config, id, method: :patch, json: %{title: title})

  defp issue(config, id, options) do
    with true <- is_binary(id) and Regex.match?(~r/\A[1-9][0-9]*\z/, id),
         {:ok, row} <- request(config, "/" <> id, options),
         %{id: actual} = item <- normalize(row) do
      if actual == id, do: {:ok, item}, else: {:error, :wrong_issue}
    else
      false -> {:error, :invalid_id}
      error -> error
    end
  end

  defp request(config, suffix, options) do
    with :ok <- validate_scope(config[:scope]) do
      url = String.replace(@endpoint, ":owner/:repo", config.scope) <> suffix
      HTTP.request(config, [url: url, auth: {:bearer, config.token}] ++ options)
    end
  end
end
