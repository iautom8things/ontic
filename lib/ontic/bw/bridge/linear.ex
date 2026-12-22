defmodule Ontic.Bw.Bridge.Linear do
  @moduledoc "Poll one Linear team by UUID using a personal API key."
  @behaviour Ontic.Bw.Bridge
  alias Ontic.Bw.Bridge
  alias Ontic.Bw.Bridge.HTTP

  @impl Bridge
  def pull(config, cursor) do
    query = """
    query($team: String!, $after: String) {
      team(id: $team) {
        issues(first: 100, after: $after) {
          nodes { id title }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
    """

    with {:ok, %{"team" => %{"issues" => %{"nodes" => rows, "pageInfo" => page}}}}
         when is_list(rows) <-
           graphql(config, query, %{team: config.scope, after: cursor}) do
      case page do
        %{"hasNextPage" => false} ->
          {:ok, rows, nil}

        %{"hasNextPage" => true, "endCursor" => next}
        when is_binary(next) and next != "" and next != cursor ->
          {:ok, rows, next}

        _ ->
          {:error, :invalid_cursor}
      end
    else
      {:ok, _} -> {:error, :malformed}
      error -> error
    end
  end

  @impl Bridge
  def normalize(%{"id" => id, "title" => title})
      when is_binary(id) and id != "" and is_binary(title),
      do: %{id: id, title: title}

  def normalize(_), do: {:error, :malformed}

  @impl Bridge
  defdelegate plan(base, local, remote), to: Bridge

  @impl Bridge
  def lookup(config, id) do
    query = "query($id: String!) { issue(id: $id) { id title team { id } } }"

    with {:ok, data} <- graphql(config, query, %{id: id}),
         do: item(data["issue"], id, config.scope)
  end

  @impl Bridge
  def apply(config, %{id: id, title: title}) do
    query = """
    mutation($id: String!, $title: String!) {
      issueUpdate(id: $id, input: {title: $title}) { success issue { id title team { id } } }
    }
    """

    with {:ok, data} <- graphql(config, query, %{id: id, title: title}) do
      case data["issueUpdate"] do
        %{"success" => true, "issue" => issue} -> item(issue, id, config.scope)
        _ -> {:error, :rejected}
      end
    end
  end

  defp item(%{"id" => id, "team" => %{"id" => team}} = row, id, team) do
    with %{title: _} = item <- normalize(row), do: {:ok, item}
  end

  defp item(_, _, _), do: {:error, :wrong_issue}

  defp graphql(config, query, variables) do
    case HTTP.request(config,
           method: :post,
           url: "https://api.linear.app/graphql",
           headers: [{"authorization", config.token}],
           json: %{query: query, variables: variables}
         ) do
      {:ok, %{"errors" => errors}} -> HTTP.graphql_error(errors)
      {:ok, %{"data" => data}} when is_map(data) -> {:ok, data}
      {:ok, _} -> {:error, :malformed}
      error -> error
    end
  end
end
