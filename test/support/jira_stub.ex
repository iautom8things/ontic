defmodule Ontic.JiraStub do
  @moduledoc """
  mcpd with one mount of a made-up Jira, for tests of its adapter. `put!/1` says what stands in
  it. It searches, pages and refuses as Jira and mcpd do.
  """
  @behaviour Ontic.Mcpd.Client

  @site "cloud-northstar"
  @me "acct-robin"
  @people %{
    "robin" => %{"accountId" => @me, "accountType" => "atlassian", "displayName" => "Robin Pine"},
    "sam" => %{
      "accountId" => "acct-sam",
      "accountType" => "atlassian",
      "displayName" => "Sam Oak"
    },
    "gale" => %{
      "accountId" => "acct-gale",
      "accountType" => "customer",
      "displayName" => "Gale Reed"
    }
  }

  @doc """
  Puts it in place of mcpd. `issues` holds those of `issue/3`, `filters` the keys each saved
  filter finds, by its number. `late` names keys that a filter's search does not show yet, but one
  that asks for them by id does. `old?`
  is an mcpd from before the marks, `nobody?` one that does not say who is signed in, `limit` how many reads it answers before a pause.
  """
  def put!(state) do
    Ontic.TestEnv.put(Ontic.Mcpd.Client, impl: __MODULE__)
    base = %{test: self(), asked: :counters.new(1, []), issues: [], filters: %{}, page: 50}
    Ontic.TestEnv.put(__MODULE__, Enum.into(state, base))
  end

  @doc "An issue made at `at` by `creator:`, with its `changes:` and `comments:`."
  def issue(key, at, opts \\ []) do
    log = opts[:changes] || []
    comments = opts[:comments] || []

    %{
      key: key,
      at: at,
      by: opts[:creator] || "sam",
      summary: opts[:summary] || "checkout-api is slow",
      changes: log,
      comments: comments,
      sent?: opts[:sent?] == true,
      updated: Enum.max([at | Enum.map(log ++ comments, & &1.at)], DateTime)
    }
  end

  def move(id, at, opts \\ []) do
    status = %{"field" => "status", "fieldId" => "status"}
    item = Map.merge(status, %{"fromString" => "To do", "toString" => "In progress"})
    entry(id, at, opts, %{"items" => opts[:items] || [item]})
  end

  def comment(id, at, opts \\ []) do
    body = %{
      "type" => "doc",
      "version" => 1,
      "content" => [paragraph(opts[:text] || "Looks good")]
    }

    entry(id, at, opts, Map.merge(%{"body" => body, "jsdPublic" => true}, opts[:more] || %{}))
  end

  def paragraph(text),
    do: %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => text}]}

  defp entry(id, at, opts, more),
    do: %{id: id, at: at, by: opts[:by] || "sam", sent?: opts[:sent?] == true, more: more}

  @impl true
  def events_probe(_opts) do
    state = Ontic.Env.fetch!(__MODULE__)
    reads = ~w(search issue_get comments_list changelog_list)

    mount = %{
      "mount" => "jira",
      "provider" => "jira",
      "state" => "ready",
      "tenant_id" => @site,
      "principal_id" => if(state[:nobody?], do: nil, else: @me),
      "capabilities" => if(state[:old?], do: reads, else: reads ++ ~w(project_get filter_get))
    }

    {:ok, %{"mounts" => [mount]}}
  end

  @impl true
  def events_read(%{"mount" => "jira", "operation" => operation, "params" => params}, _opts) do
    state = Ontic.Env.fetch!(__MODULE__)
    send(state.test, {:asked, operation, params})
    :counters.add(state.asked, 1, 1)

    if :counters.get(state.asked, 1) > (state[:limit] || 1_000),
      do: {:error, {:wait, 30, "slow down"}},
      else: answer(operation, params, state)
  end

  defp answer(operation, _params, %{old?: true}) when operation in ~w(project_get filter_get),
    do: {:error, {:refused, "operation_not_allowed", "mcpd does not offer that read."}}

  defp answer("project_get", %{"project" => key}, state) do
    if key in (state[:projects] || ~w(HARB OAK)),
      do: page([%{"id" => "7", "key" => key, "name" => key}], 0, nil, state),
      else: not_found()
  end

  defp answer("filter_get", %{"filter" => id}, state) do
    if is_map_key(state.filters, id),
      do: page([%{"id" => id, "name" => "Mine"}], 0, nil, state),
      else: not_found()
  end

  defp answer("search", %{"jql" => jql, "max_results" => most} = params, state) do
    [_all, where, ids] =
      Regex.run(~r/\A(.+?)(?: AND id in \((.+)\))?(?: ORDER BY updated DESC)?\z/, jql)
      |> pad()

    ids = if ids, do: String.split(ids, ", ")
    from = String.to_integer(params["next_page_token"] || "0")

    state.issues
    |> Enum.filter(
      &(in?(&1, where, state) and (ids == nil or id(&1) in ids) and
          not late?(&1, where, ids, state))
    )
    |> Enum.sort_by(& &1.updated, {:desc, DateTime})
    |> Enum.map(&%{"id" => id(&1), "key" => &1.key, "fields" => fields(&1, params["fields"])})
    |> page(from, min(most, state.page), state)
  end

  defp answer("issue_get", %{"issue" => id} = params, state) do
    with %{} = issue <- find(state, id) do
      histories =
        issue.changes |> Enum.sort_by(& &1.at, {:desc, DateTime}) |> Enum.map(&row(&1, state))

      log = %{
        "histories" => Enum.take(histories, state[:cap] || 100),
        "total" => length(histories)
      }

      item =
        %{"id" => id(issue), "key" => issue.key, "fields" => fields(issue, params["fields"])}
        |> Map.merge(if(params["expand"], do: %{"changelog" => log}, else: %{}))
        |> Map.merge(mark(issue, state))

      item =
        if state[:old?],
          do: item,
          else: Map.put(item, "url", "https://pine.test/browse/#{issue.key}")

      page([item], 0, nil, state)
    end
  end

  defp answer(
         "comments_list",
         %{"issue" => id, "order_by" => "-created", "start_at" => from},
         state
       ) do
    with %{} = issue <- find(state, id) do
      issue.comments
      |> Enum.sort_by(& &1.at, {:desc, DateTime})
      |> Enum.map(&row(&1, state))
      |> page(number(from), state.page, state)
    end
  end

  defp answer("changelog_list", %{"issue" => id, "start_at" => from}, state) do
    with %{} = issue <- find(state, id) do
      issue.changes
      |> Enum.sort_by(& &1.at, DateTime)
      |> Enum.map(&row(&1, state))
      |> page(number(from), state.page, state)
    end
  end

  defp pad([all, where]), do: [all, where, nil]
  defp pad(whole), do: whole

  defp number(from), do: if(is_binary(from), do: String.to_integer(from), else: from)

  defp in?(issue, ~s(project = ") <> key, _state),
    do: project(issue) == String.trim_trailing(key, ~s("))

  defp in?(issue, ~s(issuekey = ") <> key, _state),
    do: issue.key == String.trim_trailing(key, ~s("))

  defp in?(_issue, "updated >= -30d", _state), do: true

  defp in?(issue, "filter = " <> id, state),
    do: issue.key in (state.filters[id] || [])

  defp late?(issue, "filter = " <> _id, nil, state), do: issue.key in (state[:late] || [])
  defp late?(_issue, _where, _ids, _state), do: false

  defp find(state, id), do: Enum.find(state.issues, &(id in [id(&1), &1.key])) || not_found()
  defp not_found, do: {:error, {:refused, "not_found", "Not there."}}

  defp id(%{key: key}), do: key |> String.to_charlist() |> Enum.join()
  defp project(%{key: key}), do: key |> String.split("-") |> hd()

  defp fields(issue, names) do
    %{
      "summary" => issue.summary,
      "description" => %{"type" => "doc", "content" => [paragraph("Since noon.")]},
      "project" => %{
        "key" => project(issue),
        "self" => "https://northstar.test/rest/api/3/project/7"
      },
      "creator" => @people[issue.by],
      "created" => time(issue.at),
      "updated" => time(issue.updated)
    }
    |> Map.take(names)
  end

  defp row(entry, state) do
    %{"id" => entry.id, "created" => time(entry.at), "author" => @people[entry.by]}
    |> Map.merge(entry.more)
    |> Map.merge(mark(entry, state))
  end

  defp mark(_what, %{old?: true}), do: %{}
  defp mark(what, _state), do: %{"from_mcpd" => what.sent?}

  # As Jira writes it, without a colon in the offset.
  defp time(at),
    do: at |> DateTime.truncate(:millisecond) |> Calendar.strftime("%Y-%m-%dT%H:%M:%S.%f+0000")

  defp page(items, from, size, _state) do
    size = size || length(items)
    more? = length(items) > from + size

    {:ok,
     %{
       "tenant_id" => @site,
       "items" => Enum.slice(items, from, size),
       "next_cursor" => if(more?, do: to_string(from + size)),
       "has_more" => more?
     }}
  end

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
