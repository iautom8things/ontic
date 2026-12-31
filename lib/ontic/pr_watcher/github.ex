defmodule Ontic.PrWatcher.GitHub do
  @moduledoc """
  One GraphQL request for a batch of unique PRs of one account
  (ontic.workers.no_github_poller): each PR is an aliased field (`p0`,
  `p1`, ...) whose owner, name and number go in as variables, so no repo
  text is spliced into the query. It asks for state, head commit, mergeable,
  merge state, review decision, draft/auto-merge flags, review-thread
  resolution counts, head check rollup contexts, latest reviewer logins,
  title, head branch, and top-level `rateLimit`, never a PR body, review
  body or comment. Human-UI-only fields (`title`, `head_ref`) live strictly
  inside `snapshot.details` and are firewalled from agent prompts and
  `pr.status`, while sanitized failing check names/GitHub URLs, reviewer
  logins, and PR state enums are exposed safely.

  Requests go through Req with `Ontic.Env.get(:req_options, [])` merged in,
  so a test reaches only its `Req.Test` stub.

  `fetch/2` answers `{:ok, results}` and `fetch_with_meta/2` answers
  `{:ok, results, rate_limit}` with one entry per PR id:
  `{:ok, snapshot}`, `{:error, :not_found}` (GitHub's NOT_FOUND for that
  PR: no access, or no such PR) or `{:error, :forbidden}`. A request GitHub
  refused whole answers `{:error, :sso}` (a 401 or 403 carrying
  `X-GitHub-SSO`), `{:error, :unauthorized}` or
  `{:error, {:transient, reason}}`. A 200 whose body has no `data`, an
  error that names no PR (a rate limit does, with status 200) or a PR with
  neither a node nor its own error is transient too, so it never pauses a
  watch.
  """

  alias Ontic.PrWatcher.Times

  @url "https://api.github.com/graphql"
  @max_checks 50

  @type rate_limit :: %{
          limit: integer(),
          remaining: integer(),
          cost: integer(),
          reset_at: DateTime.t() | nil
        }

  @type snapshot :: %{
          state: :open | :merged | :closed,
          head_sha: String.t() | nil,
          checks: :pending | :success | :failure | nil,
          review: :approved | :changes_requested | :review_required | nil,
          decision: :approved | :changes_requested | :review_required | nil,
          mergeable: :mergeable | :conflicting | :unknown | nil,
          details: map()
        }
  @type result :: {:ok, snapshot()} | {:error, :not_found | :forbidden}

  @fields """
  pullRequest(number: $n) {
        state
        title
        headRefName
        headRefOid
        isDraft
        createdAt
        mergedAt
        closedAt
        timelineItems(last: 1, itemTypes: [CONVERT_TO_DRAFT_EVENT, READY_FOR_REVIEW_EVENT]) {
          nodes {
            __typename
            ... on ConvertToDraftEvent { createdAt }
          }
        }
        mergeable
        mergeStateStatus
        reviewDecision
        latestReviews(last: 10) {
          nodes {
            state
            author { login }
          }
        }
        latestOpinionatedReviews(last: 20) {
          nodes {
            state
            submittedAt
            authorAssociation
            authorCanPushToRepository
          }
        }
        autoMergeRequest { enabledAt }
        reviewThreads(first: 100) {
          totalCount
          nodes { isResolved }
        }
        commits(last: 1) {
          nodes {
            commit {
              statusCheckRollup {
                state
                contexts(first: 100) {
                  totalCount
                  pageInfo { hasNextPage }
                  nodes {
                    ... on CheckRun {
                      name status conclusion startedAt completedAt detailsUrl isRequired(pullRequestNumber: $n)
                      checkSuite { workflowRun { databaseId event workflow { databaseId } } }
                    }
                    ... on StatusContext { context state createdAt targetUrl isRequired(pullRequestNumber: $n) }
                  }
                }
              }
            }
          }
        }
      }
  """

  # Advisory coverage checks that frequently report red even when all required
  # CI checks pass; ignored when evaluating non-required check contexts.
  @advisory_check ~r/\Acodecov(?:\/|\b)/i
  # Members of its organization can review and still be allowed to read alone.
  @belongs ~w(OWNER MEMBER COLLABORATOR)
  @github_login ~r/\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})(?:\[bot\])?\z/

  @doc "The state of each `{id, repo_slug, pr_number}` in `prs`, read with `token`."
  @spec fetch([{term(), String.t(), pos_integer()}], String.t()) ::
          {:ok, %{term() => result()}}
          | {:error, :sso | :unauthorized | {:transient, term()}}
  def fetch(prs, token) do
    case fetch_with_meta(prs, token) do
      {:ok, results, _rate_limit} -> {:ok, results}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Like `fetch/2`, also returning the parsed `rateLimit` metadata when GitHub includes it."
  @spec fetch_with_meta([{term(), String.t(), pos_integer()}], String.t()) ::
          {:ok, %{term() => result()}, rate_limit() | nil}
          | {:error, :sso | :unauthorized | {:transient, term()}}
  def fetch_with_meta([], _token), do: {:ok, %{}, nil}

  def fetch_with_meta(prs, token) do
    aliased = prs |> Enum.with_index() |> Enum.map(fn {pr, i} -> {"p#{i}", pr} end)

    case post(query(aliased), variables(aliased), token) do
      {:ok, body} -> results(aliased, body)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The numbers of the open PRs of `branch` in `slug`, at most two, read with `token`."
  @spec open_on(String.t(), String.t(), String.t()) ::
          {:ok, [pos_integer()]} | {:error, :sso | :unauthorized | {:transient, term()}}
  def open_on(slug, branch, token) do
    [owner, name] = String.split(slug, "/", parts: 2)

    query = """
    query PrOnBranch($owner: String!, $name: String!, $branch: String!) {
      repository(owner: $owner, name: $name) {
        pullRequests(headRefName: $branch, states: OPEN, first: 2) { nodes { number } }
      }
    }
    """

    with {:ok, body} <- post(query, %{owner: owner, name: name, branch: branch}, token) do
      case get_in(body, ["data", "repository", "pullRequests", "nodes"]) do
        nodes when is_list(nodes) -> {:ok, for(%{"number" => n} <- nodes, do: n)}
        _none -> {:error, {:transient, {:graphql, error_types(body["errors"] || [])}}}
      end
    end
  end

  @typedoc "A pull request with the files it touches, at most 50. `merge` is its commit once merged."
  @type pull :: %{
          number: pos_integer(),
          state: :open | :merged,
          title: String.t(),
          branch: String.t(),
          files: [String.t()],
          merge: String.t() | nil,
          merged_at: String.t() | nil
        }

  @pull "number title headRefName mergedAt mergeCommit { oid } files(first: 50) { nodes { path } }"

  @doc """
  The 30 newest open pull requests of `slug` and the 30 merged last, read with `token` in one
  request. Whoever can open one chooses its title and its branch, so they are data.
  """
  @spec pulls(String.t(), String.t()) ::
          {:ok, [pull()]} | {:error, :sso | :unauthorized | {:transient, term()}}
  def pulls(slug, token) do
    [owner, name] = String.split(slug, "/", parts: 2)
    newest = "first: 30, orderBy: {field: UPDATED_AT, direction: DESC}"

    query = """
    query Pulls($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) {
        open: pullRequests(states: OPEN, #{newest}) { nodes { #{@pull} } }
        merged: pullRequests(states: MERGED, #{newest}) { nodes { #{@pull} } }
      }
    }
    """

    with {:ok, body} <- post(query, %{owner: owner, name: name}, token) do
      case get_in(body, ["data", "repository"]) do
        %{"open" => %{"nodes" => open}, "merged" => %{"nodes" => merged}}
        when is_list(open) and is_list(merged) ->
          {:ok, for(p <- open, do: pull(p, :open)) ++ for(p <- merged, do: pull(p, :merged))}

        _none ->
          {:error, {:transient, {:graphql, error_types(body["errors"] || [])}}}
      end
    end
  end

  defp pull(node, state) do
    %{
      number: node["number"],
      state: state,
      title: node["title"] || "",
      branch: node["headRefName"] || "",
      files: for(%{"path" => path} <- get_in(node, ["files", "nodes"]) || [], do: path),
      merge: get_in(node, ["mergeCommit", "oid"]),
      merged_at: node["mergedAt"]
    }
  end

  @doc "Whether GitHub calls the repo `slug` private, read with `token`."
  @spec private?(String.t(), String.t()) ::
          {:ok, boolean()} | {:error, :sso | :unauthorized | {:transient, term()}}
  def private?(slug, token) do
    [owner, name] = String.split(slug, "/", parts: 2)

    query = """
    query RepoPrivate($owner: String!, $name: String!) {
      repository(owner: $owner, name: $name) { isPrivate }
    }
    """

    with {:ok, body} <- post(query, %{owner: owner, name: name}, token) do
      case get_in(body, ["data", "repository", "isPrivate"]) do
        private? when is_boolean(private?) -> {:ok, private?}
        _none -> {:error, {:transient, {:graphql, error_types(body["errors"] || [])}}}
      end
    end
  end

  @doc "The query for `aliased` PRs, each `{alias, {id, repo_slug, number}}`."
  @spec query([{String.t(), {term(), String.t(), pos_integer()}}]) :: String.t()
  def query(aliased) do
    params =
      Enum.map_join(aliased, ", ", fn {a, _pr} ->
        "$#{a}o: String!, $#{a}r: String!, $#{a}n: Int!"
      end)

    fields =
      Enum.map_join(aliased, "\n", fn {a, _pr} ->
        "  #{a}: repository(owner: $#{a}o, name: $#{a}r) { " <>
          String.replace(@fields, "$n", "$#{a}n") <> " }"
      end)

    "query PrWatch(#{params}) {\n  rateLimit { limit remaining cost resetAt }\n#{fields}\n}"
  end

  defp variables(aliased) do
    Enum.reduce(aliased, %{}, fn {a, {_id, slug, number}}, acc ->
      [owner, name] = String.split(slug, "/", parts: 2)
      Map.merge(acc, %{"#{a}o" => owner, "#{a}r" => name, "#{a}n" => number})
    end)
  end

  defp post(query, variables, token) do
    req_opts = Ontic.Env.get(:req_options, [])

    options =
      Keyword.merge(
        [
          url: @url,
          json: %{query: query, variables: variables},
          auth: {:bearer, token},
          headers: [{"user-agent", "ontic-pr-watcher"}],
          retry: false,
          receive_timeout: 15_000
        ],
        req_opts
      )

    case safe_post(options) do
      {:ok, %Req.Response{status: 200, body: %{} = body}} ->
        {:ok, body}

      {:ok, %Req.Response{status: status} = resp} when status in [401, 403] ->
        cond do
          Req.Response.get_header(resp, "x-github-sso") != [] -> {:error, :sso}
          status == 401 -> {:error, :unauthorized}
          true -> {:error, {:transient, status}}
        end

      {:ok, %Req.Response{status: status}} ->
        {:error, {:transient, status}}

      {:error, exception} ->
        {:error, {:transient, Exception.message(exception)}}
    end
  end

  defp safe_post(options) do
    Req.post(options)
  rescue
    e ->
      if test_stub_exception?(e, options) do
        reraise e, __STACKTRACE__
      else
        {:error, e}
      end
  end

  defp test_stub_exception?(e, options) do
    struct_name = Atom.to_string(e.__struct__)

    struct_name in ["Elixir.ExUnit.AssertionError", "Elixir.Req.Test.OwnershipError"] or
      (Keyword.has_key?(options, :plug) and
         match?(%RuntimeError{message: "cannot find mock" <> _}, e))
  end

  # Only a NOT_FOUND or FORBIDDEN on one PR's alias speaks for that PR.
  # Anything else GitHub says, or a PR it leaves blank, fails the request.
  defp results(aliased, %{"data" => %{} = data} = body) do
    errors = body["errors"] || []
    aliases = Enum.map(aliased, &elem(&1, 0))

    results =
      Map.new(aliased, fn {a, {id, _slug, _number}} ->
        {id, result(get_in(data, [a, "pullRequest"]), error_type(errors, a))}
      end)

    if Enum.all?(errors, &pr_error?(&1, aliases)) and :unknown not in Map.values(results),
      do: {:ok, results, parse_rate_limit(data["rateLimit"])},
      else: {:error, {:transient, {:graphql, error_types(errors)}}}
  end

  defp results(_aliased, body),
    do: {:error, {:transient, {:graphql, error_types(body["errors"] || [])}}}

  defp pr_error?(%{"type" => type, "path" => [a]}, aliases),
    do: type in ["NOT_FOUND", "FORBIDDEN"] and a in aliases

  defp pr_error?(%{"type" => type, "path" => [a, "pullRequest"]}, aliases),
    do: type in ["NOT_FOUND", "FORBIDDEN"] and a in aliases

  defp pr_error?(_error, _aliases), do: false

  defp error_types(errors), do: Enum.map(errors, &(&1["type"] || "ERROR"))

  defp error_type(errors, a) do
    Enum.find_value(errors, fn
      %{"type" => type, "path" => [^a]} -> type
      %{"type" => type, "path" => [^a, "pullRequest"]} -> type
      _other -> nil
    end)
  end

  defp result(%{} = pr, _error), do: {:ok, snapshot(pr)}
  defp result(nil, "FORBIDDEN"), do: {:error, :forbidden}
  defp result(nil, "NOT_FOUND"), do: {:error, :not_found}
  defp result(nil, _other), do: :unknown

  @doc "A pullRequest node as the watcher stores it, with enums and structured UI/count details."
  @spec snapshot(map()) :: snapshot()
  def snapshot(pr) do
    rollup = get_in(pr, ["commits", "nodes", Access.at(0), "commit", "statusCheckRollup"])

    %{
      state: state(pr["state"]),
      head_sha: pr["headRefOid"],
      checks: rollup_checks(rollup),
      review: review(pr["reviewDecision"]) || reviewed(reviews_that_count(pr)),
      decision: review(pr["reviewDecision"]),
      mergeable: mergeable(pr["mergeable"]),
      details: build_details(pr, rollup)
    }
  end

  defp parse_rate_limit(%{"limit" => limit, "remaining" => remaining} = rl)
       when is_integer(limit) and is_integer(remaining) do
    %{
      limit: limit,
      remaining: remaining,
      cost: if(is_integer(rl["cost"]), do: rl["cost"], else: 0),
      reset_at: parse_datetime(rl["resetAt"])
    }
  end

  defp parse_rate_limit(_other), do: nil

  defp parse_datetime(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_datetime(_other), do: nil

  defp build_details(pr, rollup) do
    asked_at = newest_review(reviews_that_count(pr), "CHANGES_REQUESTED")
    {nodes, upstream_truncated?, total_contexts} = rollup_context_info(rollup)
    has_required_flags? = Enum.any?(nodes, &(&1["isRequired"] == true))

    classified =
      Enum.flat_map(nodes, fn node ->
        case context_state(node) do
          nil ->
            []

          st ->
            required? = node["isRequired"] == true

            advisory? =
              if has_required_flags?, do: not required?, else: advisory?(node)

            [
              %{
                name: context_name(node),
                state: st,
                required: required?,
                advisory: advisory?,
                optional: not required? and not advisory?(node),
                url: safe_url(node["detailsUrl"] || node["targetUrl"]),
                main: not advisory?,
                # A status says one thing once.
                began: node["startedAt"] || node["createdAt"],
                ended: node["completedAt"] || node["createdAt"]
              }
            ]
        end
      end)

    {advisory_list, primary_list} = Enum.split_with(classified, & &1.advisory)

    check_basis =
      cond do
        has_required_flags? -> "required"
        classified != [] -> "relevant"
        true -> "rollup"
      end

    sorted_checks =
      classified
      |> Enum.sort_by(fn c ->
        {
          state_rank(c.state),
          if(c.required, do: 0, else: 1),
          if(c.advisory, do: 1, else: 0),
          c.name,
          c.url || ""
        }
      end)
      |> Enum.take(@max_checks)
      |> Enum.map(fn c ->
        %{
          "name" => c.name,
          "state" => Atom.to_string(c.state),
          "required" => c.required,
          "advisory" => c.advisory,
          "url" => c.url
        }
      end)

    checks_total =
      case total_contexts do
        n when is_integer(n) and n >= 0 -> max(n, length(classified))
        _ -> length(classified)
      end

    {unresolved_count, threads_total, threads_truncated?} =
      review_thread_info(pr["reviewThreads"])

    {reviewers_changes_requested, reviewers_approved} =
      reviewers_by_state(pr["latestReviews"])

    %{
      "pr_state" => Atom.to_string(state(pr["state"])),
      "required_passed" => Enum.count(primary_list, &(&1.state == :success)),
      "required_failed" => Enum.count(primary_list, &(&1.state == :failure)),
      "required_pending" => Enum.count(primary_list, &(&1.state == :pending)),
      "advisory_total" => length(advisory_list),
      "advisory_failed" => Enum.count(advisory_list, &(&1.state == :failure)),
      # What a pass waits for and tells. A check of `@advisory_check` never counts.
      "optional_running" => Enum.count(classified, &(&1.optional and &1.state == :pending)),
      "optional_failed" => Enum.count(classified, &(&1.optional and &1.state == :failure)),
      "checks_total" => checks_total,
      "checks_shown" => length(sorted_checks),
      "checks_truncated" => upstream_truncated?,
      "checks_capped" => length(classified) > @max_checks,
      "check_basis" => check_basis,
      "is_draft" => pr["isDraft"] == true,
      "merge_state" => merge_state(pr["mergeStateStatus"]),
      "unresolved_threads" => unresolved_count,
      "review_threads_total" => threads_total,
      "review_threads_truncated" => threads_truncated?,
      "auto_merge" => is_map(pr["autoMergeRequest"]),
      "reviewers_changes_requested" => reviewers_changes_requested,
      "reviewers_approved" => reviewers_approved,
      # Only of people who can write to the repo. `reviewDecision` is null where no rule
      # asks for a review, and stays the same when one of two needed approvals comes.
      "approved_at" => newest_review(reviews_that_count(pr), "APPROVED"),
      "changes_requested_at" => asked_at,
      "times" => Times.from_github(pr, if(not upstream_truncated?, do: classified), asked_at),
      "title" => non_empty_string(pr["title"]),
      "head_ref" => non_empty_string(pr["headRefName"]),
      "checks" => sorted_checks
    }
  end

  defp rollup_context_info(%{"contexts" => %{} = ctx}) do
    raw_nodes =
      case ctx["nodes"] do
        nodes when is_list(nodes) -> Enum.filter(nodes, &is_map/1)
        _ -> []
      end

    total_count = ctx["totalCount"]

    truncated? =
      get_in(ctx, ["pageInfo", "hasNextPage"]) == true or
        (is_integer(total_count) and total_count > length(raw_nodes))

    nodes = newest_runs(raw_nodes)
    superseded = length(raw_nodes) - length(nodes)
    {nodes, truncated?, is_integer(total_count) && total_count - superseded}
  end

  defp rollup_context_info(_other), do: {[], false, nil}

  # A commit keeps the checks of each run of a workflow. Of one workflow, event and check name
  # only the newest run counts. A cancelled check counts for nothing once that workflow and event
  # has a newer run, whose own check of that name may not exist yet. A check without a workflow
  # run, such as a status or another app's, stands for itself.
  defp newest_runs(nodes) do
    keyed = Enum.map(nodes, &{&1, workflow_run(&1)})

    newest =
      for {node, {workflow, run}} <- keyed,
          key <- [workflow, {workflow, node["name"]}],
          reduce: %{} do
        newest -> Map.update(newest, key, run, &max(&1, run))
      end

    for {node, run} <- keyed, newest_run?(node, run, newest), do: node
  end

  defp newest_run?(_node, nil, _newest), do: true

  defp newest_run?(%{"conclusion" => "CANCELLED"}, {workflow, run}, newest),
    do: run == newest[workflow]

  defp newest_run?(node, {workflow, run}, newest), do: run == newest[{workflow, node["name"]}]

  # GitHub's run ids grow.
  defp workflow_run(node) do
    case get_in(node, ["checkSuite", "workflowRun"]) do
      %{"databaseId" => run, "workflow" => %{"databaseId" => workflow}} = found
      when is_integer(run) and is_integer(workflow) ->
        {{workflow, found["event"]}, run}

      _none ->
        nil
    end
  end

  defp review_thread_info(%{} = rt) do
    nodes =
      case rt["nodes"] do
        list when is_list(list) -> Enum.filter(list, &is_map/1)
        _ -> []
      end

    unresolved = Enum.count(nodes, &match?(%{"isResolved" => false}, &1))

    total =
      if is_integer(rt["totalCount"]),
        do: max(rt["totalCount"], length(nodes)),
        else: length(nodes)

    truncated? = is_integer(rt["totalCount"]) and rt["totalCount"] > length(nodes)
    {unresolved, total, truncated?}
  end

  defp review_thread_info(_other), do: {0, 0, false}

  defp reviewers_by_state(%{"nodes" => nodes}) when is_list(nodes) do
    extract = fn wanted ->
      nodes
      |> Enum.flat_map(fn
        %{"state" => ^wanted, "author" => %{"login" => login}} when is_binary(login) ->
          login = String.trim(login)
          if Regex.match?(@github_login, login), do: [login], else: []

        _other ->
          []
      end)
      |> Enum.uniq()
      |> Enum.take(10)
    end

    {extract.("CHANGES_REQUESTED"), extract.("APPROVED")}
  end

  defp reviewers_by_state(_other), do: {[], []}

  # Of a reviewer who may only read, GitHub says whether they belong to the repo. On a public one
  # anybody can review, and a stranger wakes no agent.
  defp reviews_that_count(%{"latestOpinionatedReviews" => %{"nodes" => nodes}})
       when is_list(nodes) do
    for %{} = review <- nodes,
        review["authorCanPushToRepository"] == true or review["authorAssociation"] in @belongs,
        do: review
  end

  defp reviews_that_count(_pr), do: []

  defp newest_review(nodes, state) do
    times = for %{"state" => ^state, "submittedAt" => at} when is_binary(at) <- nodes, do: at

    Enum.max(times, fn -> nil end)
  end

  defp state_rank(:failure), do: 0
  defp state_rank(:pending), do: 1
  defp state_rank(:success), do: 2

  defp context_name(%{"name" => name}) when is_binary(name) do
    case String.trim(name) do
      "" -> "check"
      trimmed -> trimmed
    end
  end

  defp context_name(%{"context" => ctx}) when is_binary(ctx) do
    case String.trim(ctx) do
      "" -> "check"
      trimmed -> trimmed
    end
  end

  defp context_name(_other), do: "check"

  defp safe_url("https://github.com/" <> rest = url) when rest != "" do
    if Regex.match?(~r/[\s\x00-\x1f]/, url), do: nil, else: url
  end

  defp safe_url(_other), do: nil

  defp merge_state("CLEAN"), do: "clean"
  defp merge_state("BEHIND"), do: "behind"
  defp merge_state("BLOCKED"), do: "blocked"
  defp merge_state("UNSTABLE"), do: "unstable"
  defp merge_state("DIRTY"), do: "dirty"
  defp merge_state("DRAFT"), do: "draft"
  defp merge_state("HAS_HOOKS"), do: "has_hooks"
  defp merge_state(_other), do: nil

  defp non_empty_string(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty_string(_other), do: nil

  defp state("MERGED"), do: :merged
  defp state("CLOSED"), do: :closed
  defp state(_open), do: :open

  # Prefer required contexts when the repo configures required checks so
  # advisory checks (e.g. CodeCov) never trigger false checks_failed wakes.
  # On repos with no required checks configured, drop known advisory checks
  # (CodeCov) before aggregating; when all fetched contexts are advisory and
  # upstream is not truncated, return nil rather than falling back to a red
  # rollup. When contexts are truncated (`hasNextPage` or `totalCount` >
  # fetched) and the rollup state is FAILURE/PENDING, fall back to the rollup
  # state; when truncated and the rollup is unknown/nil, never infer :success
  # from a passing subset.
  defp rollup_checks(%{"contexts" => %{} = ctx} = rollup) do
    {nodes, truncated?, _total} = rollup_context_info(rollup)
    rollup_state = checks(rollup["state"])

    cond do
      nodes == [] and is_list(ctx["nodes"]) ->
        if truncated? and rollup_state == :success, do: nil, else: rollup_state

      nodes == [] ->
        rollup_state

      true ->
        required = Enum.filter(nodes, &(&1["isRequired"] == true))
        relevant = if required != [], do: required, else: Enum.reject(nodes, &advisory?/1)

        case {relevant, aggregate_contexts(relevant)} do
          {[], _} ->
            if truncated? and rollup_state in [:failure, :pending], do: rollup_state, else: nil

          {_rel, :failure} ->
            :failure

          {_rel, _state} when truncated? and rollup_state in [:failure, :pending] ->
            rollup_state

          {_rel, :success} when truncated? and is_nil(rollup_state) ->
            nil

          {_rel, nil} ->
            rollup_state

          {_rel, result} ->
            result
        end
    end
  end

  defp rollup_checks(%{"state" => state}), do: checks(state)
  defp rollup_checks(_none), do: nil

  defp advisory?(%{"name" => name}) when is_binary(name), do: Regex.match?(@advisory_check, name)

  defp advisory?(%{"context" => ctx}) when is_binary(ctx), do: Regex.match?(@advisory_check, ctx)
  defp advisory?(_node), do: false

  defp aggregate_contexts([]), do: nil

  defp aggregate_contexts(nodes) do
    states = Enum.map(nodes, &context_state/1) |> Enum.reject(&is_nil/1)

    cond do
      :failure in states -> :failure
      :pending in states -> :pending
      :success in states -> :success
      true -> nil
    end
  end

  defp context_state(%{"status" => status})
       when status in ["QUEUED", "IN_PROGRESS", "WAITING", "PENDING", "REQUESTED"],
       do: :pending

  defp context_state(%{"conclusion" => conclusion})
       when conclusion in [
              "FAILURE",
              "TIMED_OUT",
              "ACTION_REQUIRED",
              "STARTUP_FAILURE",
              "STALE",
              "CANCELLED"
            ],
       do: :failure

  defp context_state(%{"conclusion" => conclusion})
       when conclusion in ["SUCCESS", "NEUTRAL", "SKIPPED"],
       do: :success

  defp context_state(%{"status" => "COMPLETED", "conclusion" => nil}), do: :pending
  defp context_state(%{"state" => state}), do: checks(state)
  defp context_state(_other), do: nil

  defp checks("SUCCESS"), do: :success
  defp checks(state) when state in ["FAILURE", "ERROR"], do: :failure
  defp checks(state) when state in ["PENDING", "EXPECTED"], do: :pending
  defp checks(_none), do: nil

  # Where no rule asks for a review GitHub decides nothing. Then the newest opinion of each
  # person who can write to the repo counts, and one that asks for changes wins.
  defp reviewed(nodes) do
    states = for %{"state" => state} <- nodes, do: state

    cond do
      "CHANGES_REQUESTED" in states -> :changes_requested
      "APPROVED" in states -> :approved
      true -> nil
    end
  end

  defp review("APPROVED"), do: :approved
  defp review("CHANGES_REQUESTED"), do: :changes_requested
  defp review("REVIEW_REQUIRED"), do: :review_required
  defp review(_none), do: nil

  defp mergeable("MERGEABLE"), do: :mergeable
  defp mergeable("CONFLICTING"), do: :conflicting
  defp mergeable("UNKNOWN"), do: :unknown
  defp mergeable(_none), do: nil
end
