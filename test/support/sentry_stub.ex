defmodule Ontic.SentryStub do
  @moduledoc """
  mcpd with one mount of a made-up Sentry, for tests of its adapter. `put!/1` says what stands
  in it. It sorts, searches and pages as Sentry does, and refuses what mcpd refuses.
  """
  @behaviour Ontic.Mcpd.Client

  @tenant "sentry.test/northstar"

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
        "title" => "Timeout for card 4242",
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
  def events_read(%{"mount" => mount, "operation" => "issues_list", "params" => params}, _opts) do
    state = Ontic.Env.fetch!(__MODULE__)
    send(state.test, {:asked, mount, params})
    state[:answer] || {:ok, page(state, params)}
  end

  defp page(state, %{"query" => query, "sort" => sort} = params) do
    from = String.to_integer(params["cursor"] || "0")

    issues =
      state.issues |> Enum.filter(&found?(&1, query)) |> Enum.sort_by(&seen(&1, sort), :desc)

    more? = length(issues) > from + state.page

    %{
      "tenant_id" => state[:tenant] || @tenant,
      "items" => Enum.slice(issues, from, state.page),
      "next_cursor" => if(more?, do: to_string(from + state.page)),
      "has_more" => more?
    }
  end

  # Without a query Sentry leaves out what is resolved, so the adapter must send an empty one.
  defp found?(_issue, ""), do: true
  defp found?(issue, "is:regressed"), do: issue["substatus"] == "regressed"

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
