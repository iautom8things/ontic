defmodule Ontic.Workers.Track do
  @moduledoc """
  The worker track read from its own session's normalized events
  (ontic.workers.track_from_own_events), as a pure function: `step/3` maps
  the calls in flight, one event and the worker's ticket and worktree to the
  new calls in flight and the moves the event makes. `Ontic.Workers.Server`
  feeds it only the events of the worker's own sessions and writes the moves.

    * Working at the session's first turn: its `turn_started`, or its
      status turning running, which the session broadcasts at every turn's
      start whatever the harness emits.
    * Checks at a shell `tool_started` whose command runs `mix precommit`,
      `make gates` or `mix test`.
    * PR open when a `gh pr create` call completes, or a `devbox ship`
      without `--no-pr`; the PR number and its repo come from the URL in
      its result, and `Ontic.Workers.apply_moves/3` registers a PR watch
      on them (ontic.workers.pr_watch).
    * Merged when a `gh pr merge` call without `--auto` completes. The PR
      watcher also moves a worker to Merged when GitHub reads its PR
      merged (`Ontic.PrWatcher.Poller`), which no event of its own shows
      when the owner merges on GitHub.
    * The worker's own cleanup when `git worktree remove` of its worktree,
      `git branch -d` or `-D` of its ticket's branch, or the agentic
      module's `make worktree-cleanup` of its worktree completes, or a
      devbox worker's `devbox rm` of its own lane (`Worker.lane/1` of its
      ticket), which counts as its worktree removed.

  A failed call moves nothing. Whether a stage move is forward is the
  caller's check (`Ontic.Workers.Worker.after?/2`), so the track never
  moves back. Checks means a local run, never GitHub's CI, whose state
  shows on the card's PR chip instead. Nothing here reads GitHub
  (ontic.workers.no_github_poller).
  """

  alias Ontic.Workers.Worker

  @type move ::
          {:stage, :working | :checks | :pr_open | :merged}
          | {:pr, pos_integer()}
          | {:pr_repo, String.t()}
          | :merged
          | :worktree_removed
          | :branch_deleted
  @type calls :: %{optional(String.t()) => String.t()}
  @type worker :: %{ticket_ref: String.t(), worktree: String.t() | nil}

  @shells ~w(Bash bash shell execute exec_command)
  @checks ~r/\b(?:mix\s+precommit|make\s+gates|mix\s+test)\b/
  @quoted ~r/\$'(?:\\.|[^'\\])*(?:'|\z)|'[^']*(?:'|\z)|"(?:\\.|[^"\\])*(?:"|\z)|\\./s
  # Skip quoted and escaped text without altering the delimiter after a real <<.
  @heredoc ~r/(?:#{Regex.source(@quoted)})(*SKIP)(*FAIL)|(?<!<)<<(?!<)/s
  @separators ~r/\s*(?:&&|\|\||;|\||\n)\s*/

  @doc "The calls in flight and the moves after `event`."
  @spec step(calls(), term(), worker()) :: {calls(), [move()]}
  def step(calls, {:turn_started, _turn}, _worker), do: {calls, [{:stage, :working}]}
  def step(calls, {:status, :running}, _worker), do: {calls, [{:stage, :working}]}

  def step(calls, {:tool_started, %{call_id: id} = tool}, _worker) do
    case command(tool) do
      nil ->
        {calls, []}

      command ->
        command = strip_heredocs(command)
        moves = if Regex.match?(@checks, command), do: [{:stage, :checks}], else: []
        {Map.put(calls, id, command), moves}
    end
  end

  def step(calls, {:tool_updated, %{call_id: id, status: :completed} = done}, worker) do
    case Map.pop(calls, id) do
      {nil, calls} -> {calls, []}
      {command, calls} -> {calls, completed(command, Map.get(done, :summary) || "", worker)}
    end
  end

  def step(calls, {:tool_updated, %{call_id: id, status: :failed}}, _worker),
    do: {Map.delete(calls, id), []}

  def step(calls, _event, _worker), do: {calls, []}

  @doc "A shell call's command, or nil for any other tool."
  @spec command(map()) :: String.t() | nil
  def command(%{name: name} = tool) do
    if name in @shells or Map.get(tool, :kind) == :shell, do: Map.get(tool, :summary)
  end

  def command(_tool), do: nil

  defp completed(command, result, worker) do
    command
    |> segments()
    |> Enum.flat_map(&moves(&1, result, worker))
    |> Enum.uniq()
  end

  # Keep the unresolved operator when a harness flattens or clips a heredoc.
  # The missing header boundary can hide --auto on that command.
  defp strip_heredocs(command) do
    case String.split(command, @heredoc, parts: 2) do
      [plain] ->
        plain

      [prefix, rest] ->
        with [_, dash, delimiter, args] <-
               Regex.run(~r/^(-?)[ \t]*['"\\]?([\w.-]+)['"]?((?:[ \t;&|<>)][^\n]*)?)\n/, rest),
             indent = if(dash == "-", do: "\\t*", else: ""),
             [_, tail] <-
               String.split(rest, ~r/\n#{indent}#{Regex.escape(delimiter)}(?:\n|$)/, parts: 2) do
          prefix <> strip_heredocs(args <> "\n" <> tail)
        else
          _ -> prefix <> "<<"
        end
    end
  end

  # A harness can clip a quoted search or PR body before its closing quote.
  defp segments(command) do
    command
    |> String.replace(@quoted, fn word ->
      String.replace(word, ~r/[;&|\n]/, " ")
    end)
    |> String.split(@separators, trim: true)
    |> Enum.map(&String.trim/1)
  end

  defp moves(segment, result, worker) do
    cond do
      Regex.match?(~r/^(?:[\w]+=\S+\s+)*gh\s+pr\s+create\b/, segment) or devbox_ship?(segment) ->
        [{:stage, :pr_open}] ++
          created_pr(result)

      Regex.match?(~r/^(?:[\w]+=\S+\s+)*gh\s+pr\s+merge\b/, segment) and
        not Regex.match?(@heredoc, segment) and
          not Regex.match?(~r/(?:^|\s)--auto\b/, segment) ->
        [{:stage, :merged}, :merged] ++
          pr(Regex.run(~r/^(?:[\w]+=\S+\s+)*gh\s+pr\s+merge\s+#?(\d+)\b/, segment))

      worktree_remove?(segment, worker) or lane_remove?(segment, worker) ->
        [:worktree_removed]

      branch_delete?(segment, worker) ->
        [:branch_deleted]

      module_cleanup?(segment, worker) ->
        [:worktree_removed, :branch_deleted]

      true ->
        []
    end
  end

  defp pr([_, n]), do: [{:pr, String.to_integer(n)}]
  defp pr(_none), do: []

  defp created_pr(result) when is_binary(result) do
    standalone =
      Regex.scan(
        ~r{^[ \t]*https://github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)/?[ \t\r]*$}m,
        result
      )

    matches =
      case standalone do
        [_ | _] -> standalone
        [] -> Regex.scan(~r{https://github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)(?:/|\b)}, result)
      end

    case List.last(matches) do
      [_, repo, n] -> [{:pr, String.to_integer(n)}, {:pr_repo, String.downcase(repo)}]
      nil -> []
    end
  end

  defp created_pr(_result), do: []

  # devbox ship pushes the lane and opens its PR unless --no-pr.
  defp devbox_ship?(segment) do
    case Regex.run(~r/^devbox\s+ship\b(.*)$/, segment) do
      [_, args] -> "--no-pr" not in words(args)
      nil -> false
    end
  end

  defp lane_remove?(segment, %{ticket_ref: ref}) when is_binary(ref) do
    case Regex.run(~r/\bdevbox\s+rm\s+(\S+)/, segment) do
      [_, lane] -> unquote_word(lane) == Worker.lane(ref)
      nil -> false
    end
  end

  defp lane_remove?(_segment, _worker), do: false

  defp worktree_remove?(segment, %{worktree: worktree}) when is_binary(worktree) do
    case Regex.run(~r/\bgit\b(?:\s+-C\s+\S+)?\s+worktree\s+remove\b(.*)$/, segment) do
      [_, args] -> args |> words() |> Enum.any?(&same_worktree?(&1, worktree))
      nil -> false
    end
  end

  defp worktree_remove?(_segment, _worker), do: false

  defp branch_delete?(segment, %{ticket_ref: ref}) do
    case Regex.run(~r/\bgit\b(?:\s+-C\s+\S+)?\s+branch\s+(.*)$/, segment) do
      [_, args] ->
        words = words(args)

        Enum.any?(words, &(&1 in ~w(-d -D --delete) or &1 =~ ~r/^-[a-zA-Z]*[dD]/)) and
          ref in words

      nil ->
        false
    end
  end

  # The agentic module's cleanup removes the worktree and deletes its branch,
  # and exits non-zero unless both are gone.
  defp module_cleanup?(segment, %{worktree: worktree, ticket_ref: ref}) do
    case Regex.run(~r/\bmake\b.*\bworktree-cleanup\b(.*)$/, segment) do
      [_, args] ->
        Enum.any?(words(args), fn word ->
          case String.split(word, "=", parts: 2) do
            [key, value] when key in ["NAME", "DIR"] ->
              (is_binary(worktree) and same_worktree?(value, worktree)) or value == ref

            _ ->
              false
          end
        end)

      nil ->
        false
    end
  end

  defp same_worktree?(arg, worktree) do
    arg = String.trim_trailing(arg, "/")
    arg == worktree or Path.basename(arg) == Path.basename(worktree)
  end

  defp words(text), do: text |> String.split(~r/\s+/, trim: true) |> Enum.map(&unquote_word/1)

  defp unquote_word(word), do: String.trim(word, "\"") |> String.trim("'")

  @doc """
  The Last action a tool start reads as, `{verb, object}`, such as
  `{"editing", "lib/triage/router.ex"}`, or nil for any other event.
  """
  @spec last_action(term()) :: {String.t(), String.t()} | nil
  def last_action({:tool_started, %{name: name} = tool}) do
    object = Map.get(tool, :path) || Map.get(tool, :summary) || ""

    cond do
      command(tool) -> {"running", object}
      name in ~w(Edit Write MultiEdit NotebookEdit) -> {"editing", object}
      name in ~w(Read) -> {"reading", object}
      name in ~w(Grep Glob) -> {"searching", object}
      name in ~w(WebFetch WebSearch) -> {"reading", object}
      true -> {"using", name}
    end
  end

  def last_action(_event), do: nil
end
