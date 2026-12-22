defmodule Ontic.Runtime.Gate.Normalize do
  # The gate answers within agy's 4 s for the whole warden chain, so one
  # lookup that stalls gives up well inside it.
  @lookup_timeout 1_000

  @moduledoc """
  The one normalizer behind the gate: it turns a call as warden or a harness
  sends it into an `Ontic.Runtime.Gate.Call`, and both `Gate.classify/2`
  and the canonical digest read its output.

  Paths resolve the way the kernel would open them: relative to the call's
  cwd (or the cwd a `cd`, `git -C` or `git --work-tree` before it set), `..` expanded,
  symlinks followed, a leading tilde as the session's home
  (`Ontic.Paths.expand_home/2`), and /tmp and /var read as
  /private/tmp and /private/var, as macOS links them. A path that does not
  exist resolves as far as it can, then lexically. Resolving reads the file
  system, which is why it happens here and not in `classify/2`.

  Each path resolves in one fast metadata task through `Ontic.Ops.Disk`,
  past the VM's file server, with a deadline of #{@lookup_timeout} ms, since a call can name a
  folder macOS holds (ontic.platform.reads_never_stall). A path with a
  lookup that has no answer by then stays unresolved, nil, so a delete of it
  is held while other commands go on.
  """

  alias Ontic.Ops.Disk
  alias Ontic.Paths
  alias Ontic.Runtime.Gate.{Call, Shell}

  @shells ~w(sh bash zsh dash ksh fish)
  @max_depth 8

  @doc """
  The normalized call of `raw` (`tool`, `command` or `input`, `cwd`,
  `tool_use_id`) for a session `context` (`cwd`, `env`, `mounts`,
  `foreign`).
  """
  @spec call(map(), map()) :: Call.t()
  def call(raw, context) do
    raw = Map.new(raw, fn {k, v} -> {to_string(k), v} end)
    tool = raw["tool"] || ""
    input = if is_map(raw["input"]), do: raw["input"], else: %{}
    env = Map.get(context, :env, %{})
    cwd = resolve(present(raw["cwd"]) || Map.get(context, :cwd), "/", env)
    {server, mcp_tool} = server(tool, context)

    call = %Call{
      tool: tool,
      input: input,
      tool_use_id: present(raw["tool_use_id"]),
      server: server,
      mcp_tool: mcp_tool,
      cwd: cwd
    }

    command = present(raw["command"]) || present(input["command"]) || present(input["patch"])

    cond do
      server != nil -> %{call | words: [tool, canonical(input)]}
      tool in ["Bash", "Monitor"] and is_binary(command) -> shell(call, command, env)
      tool == "apply_patch" and is_binary(command) -> patch(call, command, env)
      true -> %{call | words: [tool, canonical(input)]}
    end
  end

  ## MCP

  # Claude names a server's tools mcp__<name>__<tool>, each character of the
  # name outside [A-Za-z0-9_-] made an underscore, so the session's mounts
  # and foreign servers map back to the name as the session knows it.
  defp server("mcp__" <> rest, context) do
    known = ["ontic" | Map.get(context, :mounts, [])] ++ Map.get(context, :foreign, [])

    known = Enum.sort_by(known, &byte_size(mcp_name(&1)), :desc)

    case Enum.find(known, &String.starts_with?(rest, mcp_name(&1) <> "__")) do
      nil ->
        case String.split(rest, "__", parts: 2) do
          [server, tool] -> {server, tool}
          [server] -> {server, ""}
        end

      name ->
        {name, String.replace_prefix(rest, mcp_name(name) <> "__", "")}
    end
  end

  defp server(_tool, _context), do: {nil, nil}

  @doc "A server's name as it appears in Claude's tool names."
  @spec mcp_name(String.t()) :: String.t()
  def mcp_name(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "_")

  ## Shell

  defp shell(call, command, env) do
    env = Map.put(env, "PWD", call.cwd)

    case Shell.parse(command, env) do
      {:ok, parsed} ->
        cmds = expand(parsed, call.cwd, env, 0)

        %{
          call
          | command: command,
            cmds: cmds,
            words: Enum.map(cmds, &digest_words/1),
            paths: paths(cmds)
        }

      :error ->
        %{call | command: command, unreadable: command, words: String.split(command)}
    end
  end

  defp expand(parsed, cwd, env, depth) do
    {cmds, _cwd} =
      Enum.flat_map_reduce(parsed, cwd, fn cmd, cwd -> expand_cmd(cmd, cwd, env, depth) end)

    cmds
  end

  defp expand_cmd(cmd, cwd, env, depth) do
    subs = for word <- cmd.words, inner <- word.subs, do: inner
    from_subs = Enum.flat_map(subs, &nested(&1, cwd, env, depth))

    case command_words(cmd.words, env) do
      {[], _env} ->
        {from_subs, cwd}

      {[%{text: "cd", dynamic?: false} | args], env} ->
        {from_subs, cd(args, cwd, env)}

      {words, env} ->
        {from_subs ++ run(words, cmd, cwd, env, depth), cwd}
    end
  end

  defp nested(_text, _cwd, _env, depth) when depth >= @max_depth,
    do: [%{unreadable: "commands nested too deep"}]

  defp nested(text, cwd, env, depth) do
    case Shell.parse(text, env) do
      {:ok, parsed} -> expand(parsed, cwd, env, depth + 1)
      :error -> [%{unreadable: text}]
    end
  end

  # What runs: a shell's -c script or heredoc, eval's words, xargs's command,
  # find's -exec commands, hc run's command, or the command
  # itself.
  defp run([first | args] = words, cmd, cwd, env, depth) do
    name = if first.dynamic?, do: nil, else: Path.basename(first.text)

    cond do
      name in @shells ->
        shell_script(words, args, cmd, cwd, env, depth)

      name == "eval" ->
        nested(Enum.map_join(args, " ", & &1.text), cwd, env, depth)

      name == "xargs" ->
        xargs(args, cmd, cwd, env, depth)

      name == "find" ->
        [item(words, cmd, cwd, env) | find_exec(args, cmd, cwd, env, depth)]

      name == "git" ->
        [git_item(words, cmd, cwd, env)]

      name in Ontic.Compat.HostDefaults.terminal_runners() ->
        [item(words, cmd, cwd, env) | runner(args, cmd, cwd, env, depth)]

      name == "devbox" ->
        [devbox_item(words, cmd, cwd, env) | devbox_inner(args, cmd, env, depth)]

      true ->
        [item(words, cmd, cwd, env)]
    end
  end

  # Terminal runners start the command they name in a terminal of their
  # own, so it is classified like one run directly and marked as a runner's
  # (via: :runner). Global options before run and run's own options, with
  # their values, are skipped. One word is a command line (hc run "cd app
  # && npm test"); several are the command's words (hc run -- make test).
  @runner_values ~w(-s --session -w --window -c --cwd -b --block --split --ratio --shell --label --name --on --parent --timeout -S --server -C --client --color)

  defp runner(args, cmd, cwd, env, depth) do
    case run_args(args) do
      nil ->
        []

      rest ->
        {words, cwd} = run_command(rest, cwd, env)

        items =
          case words do
            [] -> []
            [%{dynamic?: false, text: line}] -> nested(line, cwd, env, depth)
            words -> run_words(words, %{cmd | stdin: nil, piped?: false}, cwd, env, depth)
          end

        for item <- items do
          if Map.has_key?(item, :argv), do: %{item | via: item.via || :runner}, else: item
        end
    end
  end

  # The words after the run subcommand, when every word before it is an
  # option or an option's value (hc -s dev run, hc --on vps run).
  defp run_args([%{text: "run", dynamic?: false} | rest]), do: rest

  defp run_args([%{text: "-" <> _, dynamic?: false} | rest]),
    do: rest |> option_value() |> run_args()

  defp run_args(_words), do: nil

  defp option_value([%{text: "run"} | _] = words), do: words
  defp option_value([%{text: "-" <> _} | _] = words), do: words
  defp option_value([_value | rest]), do: rest
  defp option_value([]), do: []

  # The command after run's options; -c and --cwd set where it runs, and
  # --on another machine leaves that unknown.
  defp run_command([%{text: "--"} | rest], cwd, _env), do: {rest, cwd}

  defp run_command([%{text: flag}, dir | rest], cwd, env) when flag in ["-c", "--cwd"],
    do: run_command(rest, git_dir(dir, cwd, env), env)

  defp run_command([%{text: "--cwd=" <> dir} = word | rest], cwd, env),
    do: run_command(rest, git_dir(%{word | text: dir}, cwd, env), env)

  defp run_command([%{text: "--on"}, _machine | rest], _cwd, env), do: run_command(rest, nil, env)

  defp run_command([%{text: flag}, _value | rest], cwd, env) when flag in @runner_values,
    do: run_command(rest, cwd, env)

  defp run_command([%{text: "-" <> _} | rest], cwd, env), do: run_command(rest, cwd, env)
  defp run_command(words, cwd, _env), do: {words, cwd}

  defp run_words(words, cmd, cwd, env, depth) do
    case command_words(words, env) do
      {[], _env} -> []
      {words, env} -> run(words, cmd, cwd, env, depth)
    end
  end

  defp devbox_item(words, cmd, cwd, env) do
    Map.put(item(words, cmd, cwd, env), :devbox_overrides, Map.get(env, :devbox_overrides, []))
  end

  # The remote lane has its own working directory, so relative paths in
  # its commands cannot be compared to the local session's roots. Each
  # command carries the lane's static name, so a script piped into it is
  # read without the devbox sink.
  defp devbox_inner([%{text: "run", dynamic?: false}, lane | rest], cmd, env, depth),
    do: run_in_devbox(lane, rest, cmd, env, depth)

  defp devbox_inner(
         [%{text: "serve", dynamic?: false}, %{text: text} = lane, _name | rest],
         cmd,
         env,
         depth
       )
       when text != "--stop",
       do: run_in_devbox(lane, rest, cmd, env, depth)

  defp devbox_inner(_args, _cmd, _env, _depth), do: []

  defp run_in_devbox(lane, rest, cmd, env, depth) do
    case devbox_command(rest) do
      [] ->
        []

      _words when depth >= @max_depth ->
        [%{unreadable: "devbox commands nested too deep"}]

      words ->
        lane = if lane.dynamic?, do: nil, else: lane.text
        env = Map.drop(env, ["PWD", "HOME", "TMPDIR"])

        for item <- run_words(words, cmd, nil, env, depth + 1) do
          if Map.has_key?(item, :argv), do: Map.put_new(item, :devbox_lane, lane), else: item
        end
    end
  end

  @doc false
  def devbox_command([%{text: "--", dynamic?: false} | rest]), do: rest
  def devbox_command(words), do: words

  defp shell_script(words, args, cmd, cwd, env, depth) do
    case Enum.split_while(args, &(not script_flag?(&1))) do
      {_flags, [_c, %{dynamic?: false, text: script} | _]} ->
        nested(script, cwd, env, depth)

      {_flags, [_c, %{text: script} | _]} ->
        [%{unreadable: script}]

      {_flags, _no_c} ->
        if Enum.all?(args, &String.starts_with?(&1.text, "-")) and is_binary(cmd.stdin),
          do: nested(cmd.stdin, cwd, env, depth),
          else: [item(words, cmd, cwd, env)]
    end
  end

  defp script_flag?(%{text: "-" <> flags, dynamic?: false}),
    do: flags =~ ~r/^[a-zA-Z]*c[a-zA-Z]*$/

  defp script_flag?(_word), do: false

  @xargs_with_value ~w(-n -L -P -s -d -E -I -J -R -S -a --max-args --max-lines --max-procs --delimiter --arg-file --replace)

  # The command xargs runs, wrappers opened (xargs sudo rm), with the
  # replace string of -I or BSD's -J standing for the unknown input.
  defp xargs(args, cmd, cwd, env, depth) do
    {replace, inner} = xargs_opts(args, nil)

    inner =
      Enum.map(inner, fn word ->
        if replace && String.contains?(word.text, replace),
          do: %{word | dynamic?: true},
          else: word
      end)

    case command_words(inner, env) do
      {[], _env} ->
        []

      {inner, env} ->
        for item <- run(inner, %{cmd | stdin: nil}, cwd, env, depth) do
          if Map.has_key?(item, :argv), do: %{item | via: :xargs}, else: item
        end
    end
  end

  defp xargs_opts([%{text: flag}, %{text: r} | rest], _replace) when flag in ["-I", "-J"],
    do: xargs_opts(rest, r)

  defp xargs_opts([%{text: "-I" <> r} | rest], _replace) when r != "", do: xargs_opts(rest, r)
  defp xargs_opts([%{text: "--replace=" <> r} | rest], _replace), do: xargs_opts(rest, r)
  defp xargs_opts([%{text: "-i"} | rest], _replace), do: xargs_opts(rest, "{}")

  defp xargs_opts([%{text: flag}, _value | rest], replace) when flag in @xargs_with_value,
    do: xargs_opts(rest, replace)

  defp xargs_opts([%{text: "-" <> _} | rest], replace), do: xargs_opts(rest, replace)
  defp xargs_opts(rest, replace), do: {replace, rest}

  # find's -exec, -execdir, -ok and -okdir commands, wrappers opened (-exec
  # sudo rm), with {} standing for each starting point find walks wherever
  # it appears in a word ({}/sub).
  defp find_exec(args, cmd, cwd, env, depth) do
    roots =
      case find_roots(args) do
        [] -> [%{text: ".", dynamic?: false, subs: []}]
        roots -> roots
      end

    args
    |> exec_commands([])
    |> Enum.flat_map(fn inner ->
      words = Enum.flat_map(inner, &each_root(&1, roots))
      run_words(words, %{cmd | stdin: nil, piped?: false}, cwd, env, depth)
    end)
  end

  defp each_root(%{text: text} = word, roots) do
    if String.contains?(text, "{}") do
      for root <- roots,
          do: %{
            word
            | text: String.replace(text, "{}", root.text),
              dynamic?: word.dynamic? or root.dynamic?
          }
    else
      [word]
    end
  end

  @doc """
  The starting points of a find command's arguments: the words after its
  leading options (-H, -L, -P, -E, -X, -d, -s, -x, -O<level>, -D <debug>,
  and -f <path>, whose path is a starting point too) and before its
  expression. Empty when it names none, and then find walks its cwd.
  """
  @spec find_roots([map()]) :: [map()]
  def find_roots(args) do
    {from_f, rest} = find_options(args, [])
    from_f ++ Enum.take_while(rest, &(not find_expression?(&1)))
  end

  defp find_options([%{text: "-D"}, _debug | rest], acc), do: find_options(rest, acc)

  defp find_options([%{text: "-" <> letters, dynamic?: false} | rest] = args, acc) do
    cond do
      letters =~ ~r/^O\d*$/ -> find_options(rest, acc)
      letters =~ ~r/^[HLPEXdsx]*f$/ and rest != [] -> find_options(tl(rest), [hd(rest) | acc])
      letters =~ ~r/^[HLPEXdsx]+$/ -> find_options(rest, acc)
      true -> {Enum.reverse(acc), args}
    end
  end

  defp find_options(args, acc), do: {Enum.reverse(acc), args}

  defp find_expression?(%{text: text}), do: String.starts_with?(text, ["-", "(", "!", ")"])

  defp exec_commands([], acc), do: Enum.reverse(acc)

  defp exec_commands([%{text: flag} | rest], acc) when flag in ~w(-exec -execdir -ok -okdir) do
    {inner, rest} = Enum.split_while(rest, &(&1.text not in [";", "+"]))
    exec_commands(Enum.drop(rest, 1), [inner | acc])
  end

  defp exec_commands([_ | rest], acc), do: exec_commands(rest, acc)

  # git -C <dir> and --work-tree <dir>, among the global options before the
  # subcommand, set where the rest of the command runs. The values of the
  # other global options (-c name=value) stay with their option.
  @git_values ~w(-c --git-dir --namespace --config-env --super-prefix)

  defp git_item([git | args], cmd, cwd, env) do
    {cwd, args} = git_cwd(args, cwd, env, [])
    item([git | args], cmd, cwd, env)
  end

  defp git_cwd([%{text: flag}, dir | rest], cwd, env, acc) when flag in ["-C", "--work-tree"],
    do: git_cwd(rest, git_dir(dir, cwd, env), env, acc)

  defp git_cwd([%{text: "-C" <> dir} = word | rest], cwd, env, acc) when dir != "",
    do: git_cwd(rest, git_dir(%{word | text: dir}, cwd, env), env, acc)

  defp git_cwd([%{text: "--work-tree=" <> dir} = word | rest], cwd, env, acc),
    do: git_cwd(rest, git_dir(%{word | text: dir}, cwd, env), env, acc)

  defp git_cwd([%{text: flag} = word, value | rest], cwd, env, acc) when flag in @git_values,
    do: git_cwd(rest, cwd, env, [value, word | acc])

  defp git_cwd([%{text: "-" <> _} = word | rest], cwd, env, acc),
    do: git_cwd(rest, cwd, env, [word | acc])

  defp git_cwd(rest, cwd, _env, acc), do: {cwd, Enum.reverse(acc, rest)}

  defp git_dir(%{dynamic?: true}, _cwd, _env), do: nil
  defp git_dir(%{text: dir}, cwd, env), do: resolve(dir, cwd, env)

  defp item(words, cmd, cwd, env) do
    %{
      argv: Enum.map(words, &word(&1, cwd, env)),
      cwd: cwd,
      piped?: cmd.piped?,
      stdin: cmd.stdin,
      via: nil
    }
  end

  defp word(%{text: text, dynamic?: dynamic?}, cwd, env) do
    path =
      cond do
        dynamic? or text == "" or String.starts_with?(text, "-") -> nil
        true -> resolve(text, cwd, env)
      end

    %{text: text, dynamic?: dynamic?, path: path}
  end

  # Commands that run the command after them: sudo, env, nice, nohup, time,
  # timeout, command, exec, builtin and stdbuf.
  @wrappers ~w(sudo doas env nice nohup time timeout command exec builtin stdbuf caffeinate unbuffer chronic)
  @wrapper_values %{
    "sudo" => ~w(-u -g -C -D -h -p -r -t -U),
    "doas" => ~w(-u -C),
    "env" => ~w(-u -C -S),
    "nice" => ~w(-n),
    "timeout" => ~w(-s -k --signal --kill-after),
    "exec" => ~w(-a),
    "stdbuf" => ~w(-i -o -e),
    "caffeinate" => ~w(-t -w)
  }

  # FOO=bar cmd runs cmd. Keep the devbox overrides past wrappers for the
  # lane check and the digest. Substitutions are expanded by expand_cmd.
  defp command_words([%{text: text} | rest] = words, env) do
    cond do
      text =~ ~r/\ADEVBOX_(NAME|CONFIG|CONFIG_DIR)=/ ->
        env = Map.update(env, :devbox_overrides, [text], &[text | &1])
        command_words(rest, env)

      text =~ ~r/^[A-Za-z_][A-Za-z0-9_]*=/ ->
        command_words(rest, env)

      true ->
        unwrap(words, env)
    end
  end

  defp command_words([], env), do: {[], env}

  defp unwrap([%{text: name, dynamic?: false} | rest] = words, env) do
    name = Path.basename(name)

    if name in @wrappers do
      rest
      |> skip_options(Map.get(@wrapper_values, name, []))
      |> then(fn rest -> if name == "timeout", do: Enum.drop(rest, 1), else: rest end)
      |> command_words(env)
    else
      {words, env}
    end
  end

  defp unwrap(words, env), do: {words, env}

  defp skip_options([%{text: "--"} | rest], _with_value), do: rest

  defp skip_options([%{text: "-" <> _ = flag} | rest], with_value) do
    if flag in with_value,
      do: skip_options(Enum.drop(rest, 1), with_value),
      else: skip_options(rest, with_value)
  end

  defp skip_options(rest, _with_value), do: rest

  defp cd([], _cwd, env), do: resolve(Map.get(env, "HOME", "/"), "/", env)
  defp cd([%{text: "-"} | _], _cwd, _env), do: nil
  defp cd([%{text: "-" <> _} | rest], cwd, env), do: cd(rest, cwd, env)
  defp cd([%{dynamic?: true} | _], _cwd, _env), do: nil
  defp cd([%{text: dir} | _], cwd, env), do: resolve(dir, cwd, env)

  ## apply_patch

  defp patch(call, body, env) do
    deletes =
      for line <- String.split(body, "\n"),
          "*** Delete File: " <> path <- [String.trim_trailing(line, "\r")],
          path = String.trim(path),
          path != "",
          do: resolve(path, call.cwd, env)

    %{
      call
      | command: body,
        deletes: deletes,
        words: [String.split(body)],
        paths: Enum.sort(deletes)
    }
  end

  ## Paths

  @doc """
  Returns an absolute path for comparison, resolving `..` and symlinks
  against `cwd`. It gives `/tmp`, `/var`, and `/etc` a `/private` prefix on
  every platform. Use the original filesystem path for reads and writes.
  A relative path with an unknown cwd (nil), or a path with a stalled
  symlink lookup, resolves to nil.
  """
  @spec resolve(String.t() | nil, String.t() | nil, map()) :: String.t() | nil
  def resolve(path, cwd, env \\ %{})
  def resolve(nil, _cwd, _env), do: nil

  def resolve(path, cwd, env) do
    case Paths.expand_home(path, Map.get(env, "HOME", "/")) do
      "/" <> _ = absolute -> real(absolute)
      _relative when is_nil(cwd) -> nil
      relative -> resolve(Path.join(cwd, relative), "/", env)
    end
  end

  defp real(path) do
    case Disk.realpath(path, timeout: @lookup_timeout) do
      {:ok, real} -> private(real)
      {:error, _reason} -> nil
    end
  end

  defp private(path) do
    Enum.find_value(["/tmp", "/var", "/etc"], path, fn dir ->
      if path == dir or String.starts_with?(path, dir <> "/"), do: "/private" <> path
    end)
  end

  @doc "Whether resolved `path` is `root` or inside it."
  @spec inside?(String.t() | nil, String.t()) :: boolean()
  def inside?(nil, _root), do: false
  def inside?(path, "/"), do: String.starts_with?(path, "/")
  def inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  ## The digest's parts

  defp digest_words(%{unreadable: text}), do: [String.split(text)]

  defp digest_words(%{devbox_overrides: [_ | _] = overrides, argv: argv, stdin: stdin}),
    do: [Enum.reverse(overrides) ++ Enum.map(argv, & &1.text), stdin]

  defp digest_words(%{argv: argv, stdin: stdin}), do: [Enum.map(argv, & &1.text), stdin]

  defp paths(cmds) do
    cmds
    |> Enum.flat_map(fn
      %{argv: argv} -> for %{path: path} <- argv, path != nil, do: path
      _unreadable -> []
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "Canonical JSON: keys sorted at every level, so equal inputs give one string."
  @spec canonical(term()) :: String.t()
  def canonical(map) when is_map(map) do
    pairs =
      map
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {k, v} -> Jason.encode!(k) <> ":" <> canonical(v) end)

    "{" <> pairs <> "}"
  end

  def canonical(list) when is_list(list), do: "[" <> Enum.map_join(list, ",", &canonical/1) <> "]"
  def canonical(value), do: Jason.encode!(value)

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil
end
