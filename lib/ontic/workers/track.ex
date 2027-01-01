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
    * PR open when a `gh pr create` call completes; the PR number and its
      repo come from the URL in its result, and `Ontic.Workers.apply_moves/3` registers a PR watch
      on them (ontic.workers.pr_watch). One in another repo gets its watch and moves nothing here.
    * Merged when a `gh pr merge` call without `--auto` completes on the worker's
      own PR. The move names the PR the command named, and
      `Ontic.Workers.apply_moves/3` drops it when that is another one. The PR
      watcher also moves a worker to Merged when GitHub reads its PR
      merged (`Ontic.PrWatcher.Poller`), which no event of its own shows
      when the owner merges on GitHub.
    * The worker's own cleanup when `git worktree remove` or `wt rm` of its
      worktree, or `git branch -d` or `-D` of its ticket's branch completes.

  A failed call moves nothing. Whether a stage move is forward is the
  caller's check (`Ontic.Workers.Worker.after?/2`), so the track never
  moves back. Checks means a local run, never GitHub's CI, whose state
  shows on the card's PR chip instead. Nothing here reads GitHub
  (ontic.workers.no_github_poller).
  """

  @type move ::
          {:stage, :working | :checks | :pr_open | :merged}
          | {:pr, pos_integer()}
          | {:pr_repo, String.t()}
          | {:merged_pr, repo :: String.t() | nil, pos_integer()}
          | :merged
          | :worktree_removed
          | :branch_deleted
  @type calls :: %{optional(String.t()) => String.t()}
  @type worker :: %{ticket_ref: String.t(), worktree: String.t() | nil}

  @shells ~w(Bash bash shell execute exec_command)
  # The flags of `gh pr merge` that take a value.
  @merge_values ~w(-b --body -F --body-file -t --subject -A --author-email --match-head-commit)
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

  @doc "Whether `name` is a tool that runs a shell command."
  @spec shell?(term()) :: boolean()
  def shell?(name), do: name in @shells

  @doc """
  `calls` with the whole `command` of call `id` when the harness cut the one it began with,
  so a `gh pr create` late in it counts too.
  """
  @spec whole(calls(), String.t(), String.t() | nil) :: calls()
  def whole(calls, id, command) when is_binary(command) and command != "" do
    case calls do
      %{^id => cut} ->
        if cut?(cut), do: Map.put(calls, id, strip_heredocs(command)), else: calls

      _none ->
        calls
    end
  end

  def whole(calls, _id, _command), do: calls

  @doc "Whether the harness cut `command`. A heredoc cut before its end leaves its operator last."
  @spec cut?(String.t()) :: boolean()
  def cut?(command), do: String.ends_with?(command, ["…", "<<"])

  @doc "A shell call's command, or nil for any other tool."
  @spec command(map()) :: String.t() | nil
  def command(%{name: name} = tool) do
    if name in @shells or Map.get(tool, :kind) == :shell, do: Map.get(tool, :summary)
  end

  def command(_tool), do: nil

  defp completed(command, result, worker) do
    [command | scripts(command)]
    |> Enum.flat_map(&steps/1)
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
    # A backslash at the end of a line goes on with the same command.
    |> String.replace(~r/\\\r?\n/, " ")
    |> String.replace(@quoted, fn word ->
      String.replace(word, ~r/[;&|\n]/, " ")
    end)
    |> String.split(@separators, trim: true)
    |> Enum.map(&String.trim/1)
  end

  defp moves(segment, result, worker) do
    cond do
      Regex.match?(~r/^(?:[\w]+=\S+\s+)*gh\s+pr\s+create\b/, segment) ->
        [{:stage, :pr_open}] ++
          created_pr(result)

      Regex.match?(~r/^(?:[\w]+=\S+\s+)*gh\s+pr\s+merge\b/, segment) and
        not Regex.match?(@heredoc, segment) and
          not Regex.match?(~r/(?:^|\s)--auto\b/, segment) ->
        merged_pr(segment)

      worktree_remove?(segment, worker) ->
        [:worktree_removed]

      branch_delete?(segment, worker) ->
        [:branch_deleted]

      true ->
        []
    end
  end

  @created ~r/^(?:\w+="?\$\(\s*|\(\s*)?(?:\w+=\S*\s+)*gh\s+pr\s+create\b/
  @pr_url ~r{https://github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)}
  @not_created ~r/a pull request for branch .* already exists|pull request create failed/
  # The script of a `bash -lc '...'`, but not one that stands in quotes itself.
  @script ~r/\b(?:ba|z)?sh\s+(?:-l\s+)?-l?c\s+'((?:[^']|'\\'')*)'|(?:#{Regex.source(@quoted)})(*SKIP)(*FAIL)/s

  @doc """
  The pull requests a completed shell call opened: `command` ran `gh pr create`, and
  `output` holds their addresses, each on a line of its own or as the only one in it. With
  more addresses than it ran creates, or GitHub's word that it made none, it is not sure
  and names none.
  """
  @spec opened(String.t(), String.t()) :: [{repo :: String.t(), pos_integer()}]
  def opened(command, output) when is_binary(command) and is_binary(output) do
    with true <- command =~ "gh pr create",
         false <- output =~ @not_created,
         found = named(output),
         true <- length(found) <= creates(command) do
      for [repo, n] <- found, do: {String.downcase(repo), String.to_integer(n)}
    else
      _none_or_unsure -> []
    end
  end

  def opened(_command, _output), do: []

  defp creates(command), do: command |> all_steps() |> Enum.count(&create?/1)

  @doc "How many of the commands that `command` runs match `regex`. What stands in a heredoc is none."
  @spec count(String.t(), Regex.t()) :: non_neg_integer()
  def count(command, regex), do: command |> all_steps() |> Enum.count(&(&1 =~ regex))

  defp all_steps(command), do: Enum.flat_map([command | scripts(command)], &steps/1)

  @works_on ~r/^(?:\w+=\S*\s+)*gh\s+pr\s+(?:edit|merge|ready|close|reopen|comment|review|checkout|update-branch)\b(.*)$/s
  @push ~r/^(?:\w+=\S*\s+)*git\s+(?:-C\s+\S+\s+)?push\b(.*)$/s

  @doc """
  The pull requests that `command` works on, each by its number, with its repo when it says one,
  and what it pushes, by the names it could be. One that only reads, as `gh pr view`, is none.
  """
  @spec touched(String.t()) :: [{String.t() | nil, pos_integer()} | {:branch, [String.t()]}]
  def touched(command) do
    command
    |> all_steps()
    |> Enum.flat_map(fn step ->
      case {Regex.run(@works_on, step), Regex.run(@push, step)} do
        {[_, args], _} ->
          for {:merged_pr, repo, n} <- merged_pr("gh pr merge" <> args), do: {repo, n}

        {_, [_, args]} ->
          branches(args)

        _neither ->
          []
      end
    end)
    |> Enum.uniq()
  end

  # `git push origin work`, `HEAD:work` or `+work`. A push that names nothing is no sign.
  defp branches(args) do
    names =
      for word <- words(args),
          not String.starts_with?(word, "-"),
          do: word |> String.split(":") |> List.last() |> String.trim_leading("+")

    case names do
      [_remote, _one | _] -> [{:branch, tl(names)}]
      _none -> []
    end
  end

  # These ask gh for something else than a new pull request.
  defp create?(step) do
    step =~ @created and
      not (String.replace(step, @quoted, "_") =~ ~r/\s(?:--help|--dry-run|--web|-w)(?:\s|$)/)
  end

  defp steps(command), do: command |> strip_heredocs() |> segments()

  defp scripts(command) do
    for [script] <- Regex.scan(@script, command, capture: :all_but_first),
        do: String.replace(script, "'\\''", "'")
  end

  @shell_script ~r/\b(?:ba|z)?sh\s+(?:-l\s+)?-l?c\s/
  @cd ~r/^cd\s+(?:--\s+)?("[^"]*"|'[^']*'|\S+)/
  # A folder change in a subshell, a branch or the folder stack: where it ends is not sure.
  @other_cd ~r/^(?:(?:[({!]|then|do|else)\s*(?:cd|pushd|popd)|pushd|popd|cd)\b/
  @switched ~r/^git\s+(?:-C\s+\S+\s+)?(?:switch|checkout)\b/

  @typedoc """
  What a `gh pr create` names itself: its repo and its branch, each nil when it comes from
  `folder`, where it ran. `:unsure` stands for one the command does not say for sure.
  """
  @type create :: %{
          repo: String.t() | :unsure | nil,
          branch: String.t() | :unsure | nil,
          folder: Path.t() | :unsure
        }

  @doc """
  The creates of a completed shell call whose `output` names no pull request, such as one
  cut by `tail`. `{:none, why}` when it says they made none or names too many, and nil when
  `command` ran no create or `opened/2` has its answer. A shell can keep the folder of an
  earlier call, so only a `cd` in `command` itself says where a create ran.
  """
  @spec unnamed(String.t(), String.t()) ::
          {:look, [create()]} | {:none, String.t()} | nil
  def unnamed(command, output) when is_binary(command) and is_binary(output) do
    ran = if command =~ "gh pr create", do: creates(command), else: 0
    found = named(output)

    cond do
      ran == 0 -> nil
      output =~ @not_created -> {:none, "GitHub made none"}
      length(found) > ran -> {:none, "the output names more pull requests than it made"}
      found != [] -> nil
      true -> look(command, Enum.filter(scripts(command), &makes?/1))
    end
  end

  def unnamed(_command, _output), do: nil

  defp look(command, []), do: {:look, command |> steps() |> walk(:unsure)}

  defp look(command, [script]) do
    if makes?(command) do
      {:none, "some ran in a script and some beside it"}
    else
      before = command |> steps() |> Enum.take_while(&(not (&1 =~ @shell_script)))
      {:look, walk(before ++ steps(script), :unsure)}
    end
  end

  defp look(_command, _scripts), do: {:none, "it ran in one of several scripts"}

  defp makes?(command), do: command |> steps() |> Enum.any?(&create?/1)

  defp walk([], _folder), do: []

  defp walk([step | rest], folder) do
    cond do
      create?(step) -> [create(step, rest, folder) | walk(rest, folder)]
      match = Regex.run(@cd, step) -> walk(rest, enter(List.last(match), folder))
      step =~ @other_cd -> walk(rest, :unsure)
      true -> walk(rest, folder)
    end
  end

  defp enter(path, folder) do
    path = unquote_word(path)

    cond do
      path =~ ~r/[$`*?\\]|^-/ -> :unsure
      String.starts_with?(path, "~") -> Ontic.Paths.expand_home(path, Ontic.Paths.home())
      Path.type(path) == :absolute -> path
      is_binary(folder) -> Path.expand(path, folder)
      true -> :unsure
    end
  end

  defp create(step, rest, folder) do
    [_, args] = Regex.run(~r/\bgh\s+pr\s+create\b(.*)$/s, step)
    # A quoted text with spaces is one value, whatever it says.
    args = args |> String.replace(@quoted, &if(&1 =~ ~r/\s/, do: "_", else: &1)) |> words()

    branch =
      with nil <- option(args, ~w(-H --head), ~r/^[\w.\/#+@-]+$/),
           true <- Enum.any?(rest, &(&1 =~ @switched)) do
        :unsure
      else
        false -> nil
        named -> named
      end

    repo =
      if step =~ "GH_REPO=",
        do: :unsure,
        else: option(args, ~w(-R --repo), ~r{^(?:https://)?(?:github\.com/)?[\w.-]+/[\w.-]+$})

    %{repo: if(is_binary(repo), do: slug(repo), else: repo), branch: branch, folder: folder}
  end

  # The value of one of `flags`, nil without it. One the shell still had to work out, or
  # that is no such name, is not sure.
  defp option(args, flags, shape) do
    value =
      case Enum.drop_while(args, &(hd(String.split(&1, "=", parts: 2)) not in flags)) do
        [] -> nil
        [flag | rest] -> flag |> String.split("=", parts: 2) |> Enum.at(1) || List.first(rest, "")
      end

    cond do
      is_nil(value) -> nil
      unquote_word(value) =~ shape -> unquote_word(value)
      true -> :unsure
    end
  end

  # gh prints the address of the pull request it made on a line of its own.
  defp named(output) do
    alone = Regex.scan(~r{^[ \t]*#{@pr_url.source}/?[ \t\r]*$}m, output, capture: :all_but_first)
    found = if alone == [], do: Regex.scan(@pr_url, output, capture: :all_but_first), else: alone
    Enum.uniq(found)
  end

  # The PR a merge command names by number or URL. One that names a branch or nothing says
  # not whose PR it is, so the PR watcher tells that merge.
  defp merged_pr(segment) do
    [_, args] = Regex.run(~r/\bgh\s+pr\s+merge\b(.*)$/s, segment)
    # A quoted text with spaces is one value, whatever it says.
    args = String.replace(args, @quoted, &if(&1 =~ ~r/\s/, do: "_", else: &1))
    {repo, names} = args |> words() |> merge_args(nil, [])

    case names do
      [] ->
        []

      [name | _] ->
        case Regex.run(
               ~r{^(?:https://github\.com/([\w.-]+/[\w.-]+)/pull/|#)?(\d+)(?:[/?#].*)?$},
               name
             ) do
          [_, "", n] -> [{:merged_pr, repo, String.to_integer(n)}]
          [_, url_repo, n] -> [{:merged_pr, String.downcase(url_repo), String.to_integer(n)}]
          nil -> []
        end
    end
  end

  defp merge_args([], repo, names), do: {repo, Enum.reverse(names)}
  defp merge_args(["#" | _comment], repo, names), do: {repo, Enum.reverse(names)}

  defp merge_args([flag, repo | rest], _repo, names) when flag in ~w(-R --repo),
    do: merge_args(rest, slug(repo), names)

  defp merge_args(["--repo=" <> repo | rest], _repo, names),
    do: merge_args(rest, slug(repo), names)

  defp merge_args([flag, _value | rest], repo, names) when flag in @merge_values,
    do: merge_args(rest, repo, names)

  # What a redirection sends away is no name.
  defp merge_args([word | rest], repo, names) do
    cond do
      word =~ ~r/^\d*[<>]+$/ -> merge_args(Enum.drop(rest, 1), repo, names)
      word =~ ~r/^(?:-|\d*[<>])/ -> merge_args(rest, repo, names)
      true -> merge_args(rest, repo, [word | names])
    end
  end

  defp slug(repo) do
    repo
    |> String.downcase()
    |> String.replace_prefix("https://", "")
    |> String.replace_prefix("github.com/", "")
  end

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

  defp worktree_remove?(segment, %{worktree: worktree}) when is_binary(worktree) do
    case Regex.run(~r/\b(?:git(?:\s+-C\s+\S+)?\s+worktree\s+remove|wt\s+rm)\b(.*)$/, segment) do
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
