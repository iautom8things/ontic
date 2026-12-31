defmodule Ontic.SentryStub do
  @moduledoc """
  mcpd with one mount of a made-up Sentry, for tests of its adapter. `put!/1` says what stands
  in it. It sorts, searches and pages as Sentry does, and refuses what mcpd refuses.

  `projects`, `releases` and `values` (issue id to its releases) answer the reads a watched project
  needs, `principal` is who is signed in, and `old: true` is an mcpd from before those reads. An
  issue is in the environments of its `in`, which mcpd does not send.
  """
  @behaviour Ontic.Mcpd.Client

  @tenant "sentry.test/northstar"
  @new ~w(projects_list issue_get issue_releases releases_list)

  @doc "Puts it in place of mcpd: `issues`, and `answer` or `mounts` to say something else."
  def put!(state) do
    Ontic.TestEnv.put(Ontic.Mcpd.Client, impl: __MODULE__)
    Ontic.TestEnv.put(__MODULE__, Enum.into(state, %{page: 100, test: self()}))
  end

  def ready,
    do: %{"mount" => "sentry", "provider" => "sentry", "state" => "ready", "tenant_id" => @tenant}

  @doc "An issue, first and last seen at `at`."
  def issue(id, at, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => to_string(id),
        "shortId" => "CHECKOUT-#{id}",
        "title" => "Timeout for card plumtree",
        "permalink" => "https://sentry.test/issues/#{id}/",
        "status" => "unresolved",
        "substatus" => "new",
        "assignedTo" => nil,
        "count" => "1",
        "userCount" => 1,
        "firstSeen" => time(at),
        "lastSeen" => time(at),
        "project" => %{"id" => "1", "name" => "Checkout API", "slug" => "checkout-api"}
      },
      attrs
    )
  end

  # Sentry gives whole seconds.
  defp time(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  @impl true
  def events_probe(_opts) do
    state = Ontic.Env.fetch!(__MODULE__)
    send(state.test, :probed)
    state[:probe] || {:ok, %{"mounts" => state[:mounts] || [ready()]}}
  end

  @impl true
  def events_read(%{"mount" => mount, "operation" => operation, "params" => params}, _opts) do
    state = Ontic.Env.fetch!(__MODULE__)
    if operation == "issues_list", do: send(state.test, {:asked, mount, params})
    send(state.test, {:read, operation, params})

    cond do
      state[:old] && operation in @new && operation != "issue_get" ->
        {:error, {:refused, "operation_not_allowed", "That operation is not on this list."}}

      answer = state[:answer] || state[:answers][operation] ->
        answer

      true ->
        {:ok, state |> page(operation, params) |> signed(state)}
    end
  end

  defp signed(page, %{old: true}), do: page
  defp signed(page, state), do: Map.put(page, "principal_id", state[:principal] || "7")

  defp page(state, "issues_list", %{"query" => query, "sort" => sort} = params) do
    state.issues
    |> Enum.filter(&(found?(&1, query) and in?(&1, params)))
    |> Enum.sort_by(&seen(&1, sort), :desc)
    |> Enum.map(&sent(&1, state))
    |> paged(state, params)
  end

  defp page(state, "issue_get", %{"issue" => id} = params),
    do:
      for(%{"id" => ^id} = issue <- state.issues, do: sent(issue, state)) |> paged(state, params)

  defp page(state, "projects_list", params), do: paged(state[:projects] || [], state, params)

  defp page(state, "releases_list", %{"project" => _} = params),
    do: paged(state[:releases] || [], state, params)

  defp page(state, "issue_releases", %{"issue" => id, "environment" => _} = params),
    do: paged(state[:values][id] || [], state, params)

  defp paged(items, state, params) do
    from = String.to_integer(params["cursor"] || "0")
    more? = length(items) > from + state.page

    %{
      "tenant_id" => state[:tenant] || @tenant,
      "items" => Enum.slice(items, from, state.page),
      "next_cursor" => if(more?, do: to_string(from + state.page)),
      "has_more" => more?
    }
  end

  defp sent(issue, %{old: true}), do: Map.drop(issue, ~w(in no_release filtered lifetime))

  defp sent(issue, _state) do
    %{"filtered" => nil, "lifetime" => %{"firstSeen" => issue["firstSeen"]}}
    |> Map.merge(issue)
    |> Map.drop(~w(in no_release))
  end

  # A test can put an issue of another project into every answer, as a Sentry that errs would.
  defp in?(issue, params) do
    environments = params["environment"]
    projects = params["project"]

    (environments == nil or Enum.any?(environments, &(&1 in (issue["in"] || ["production"])))) and
      (projects == nil or issue["stray"] == true or issue["project"]["id"] in projects)
  end

  # Without a query Sentry leaves out what is resolved, so the adapter must send an empty one.
  defp found?(_issue, ""), do: true
  defp found?(issue, "is:regressed"), do: issue["substatus"] == "regressed"

  defp found?(issue, "issue:" <> query) do
    case String.split(query, " ") do
      [short] -> issue["shortId"] == short
      [short, "!has:release"] -> issue["shortId"] == short and issue["no_release"] == true
    end
  end

  defp seen(issue, "new"), do: issue["firstSeen"]
  defp seen(issue, "date"), do: issue["lastSeen"]

  @off {:error, {:failing, "This mcpd only reads events."}}

  @impl true
  def call_tool(_, _, _, _), do: @off
  @impl true
  def submit(_, _, _, _, _), do: @off
  @impl true
  def list_cards(_), do: @off
  @impl true
  def decide(_, _), do: @off
  @impl true
  def outcome(_, _), do: @off
  @impl true
  def close_session(_, _, _), do: @off
  @impl true
  def reconcile_sessions(_, _), do: @off
end
