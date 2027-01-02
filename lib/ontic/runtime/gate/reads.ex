defmodule Ontic.Runtime.Gate.Reads do
  @moduledoc """
  Tells whether a shell command only reads, so that Ask me asks nothing for it
  (ontic.runtime.floor.plain_reads). Each command in it is one of a short list, no
  output goes to a file, nothing in it runs another command, and no word names a file
  that can hold a secret. Nor does a search go through a folder that is known to hold one:
  one above the home or Ontic's keys, or one with such a file right in it. Whatever it cannot
  read is no plain read.
  """

  alias Ontic.Ops.Disk
  alias Ontic.Paths
  alias Ontic.Runtime.Gate.{Call, Normalize, Options, Shell}
  alias Ontic.Tools.Thread

  @reads ~w(cd pwd ls cat head tail wc nl tac cut tr grep egrep fgrep zgrep rg jq diff cmp comm
            stat file du df tree basename dirname realpath readlink which type
            echo printf true test [ whoami id uname sleep)
  @git ~w(status log diff show rev-parse ls-files ls-tree blame describe shortlog rev-list
          merge-base cat-file show-ref)
  @greps ~w(grep egrep fgrep zgrep)
  @shells ~w(sh bash zsh)
  # A gate has to answer fast, so a folder that does not answer asks.
  @timeout 1_000
  @most_folders 8

  @doc "Whether `call` runs nothing but plain reads, in the session of `context`."
  @spec plain?(Call.t(), map()) :: boolean()
  def plain?(%Call{tool: "Bash", command: "" <> command, unreadable: nil} = call, context),
    do: plain_text?(command, call.cwd, Map.get(context, :env, %{}))

  def plain?(_call, _context), do: false

  defp plain_text?(command, cwd, env) do
    # Output that goes nowhere, or to the other output, writes no file.
    text = Regex.replace(~r{(?<![\w>])[12&]?>\s*(?:/dev/null|&[12])(?![\w/.])}, command, " ")

    # The target of a redirect is no word of the command, so nothing here could check it.
    with false <- String.contains?(text, [">", "<"]),
         {:ok, [_ | _] = commands} <- Shell.parse(text, env) do
      plain_all?(commands, [cwd], env, moves_surely?(text))
    else
      _other -> false
    end
  end

  # Paths go by the folder a cd before them leads to. Where it may not have run, or not in this
  # shell, they go by the one before it too.
  defp plain_all?([], _cwds, _env, _surely?), do: true

  defp plain_all?([%{words: [_ | _] = words} = cmd | rest], cwds, env, surely?) do
    if Enum.all?(words, &(not &1.dynamic?)) and length(cwds) <= @most_folders do
      [name | args] = Enum.map(words, & &1.text)

      Enum.all?(cwds, &plain_in?(name, args, &1, env, cmd.piped?)) and
        plain_all?(rest, next(name, args, cwds, env, surely?), env, surely?)
    else
      false
    end
  end

  defp plain_all?(_no_words, _cwds, _env, _surely?), do: false

  defp plain_in?(name, args, cwd, env, piped?) do
    reads?(name, args, cwd, env) and not Enum.any?(files(name, args), &secret?(&1, cwd, env)) and
      not Enum.any?(searched(name, args, piped?), fn {path, hidden?} ->
        holds_secret?(path, cwd, env, hidden?)
      end)
  end

  defp next("cd", args, cwds, env, surely?) do
    moved = Enum.map(cwds, &cd(args, &1, env))
    if surely?, do: moved, else: Enum.uniq(cwds ++ moved)
  end

  defp next(_name, _args, cwds, _env, _surely?), do: cwds

  # With && alone nothing runs in the old folder after a cd that failed, and a pipe gives the
  # commands before it a shell of their own.
  defp moves_surely?(text) do
    text = String.replace(text, "&&", "\0")
    not (text =~ ~r/[;&()\n]|\|\||(?:\A|\s)!\s|\bcd\b[^\0]*\|/)
  end

  # The first word of jq is its filter, no file.
  defp files("jq", args) do
    {flags, rest} = Enum.split_while(args, &String.starts_with?(&1, "-"))
    flags ++ Enum.drop(rest, 1)
  end

  # A value right behind its letter, as in -f.env, is a word too.
  defp files(name, args) when name in ["rg" | @greps] do
    case Options.parse(if(name == "rg", do: "rg", else: "grep"), args) do
      {:ok, %{values: values}} -> args ++ Enum.map(values, &elem(&1, 1))
      :error -> args
    end
  end

  defp files(_name, args), do: args

  # The folders that a command reads the files of, each with whether hidden ones count.
  defp searched("rg", args, piped?) do
    {:ok, %{flags: flags, values: values} = parsed} = Options.parse("rg", args)
    listed? = Enum.any?(flags, &(&1 in ~w(files type-list)))

    hidden? =
      Enum.any?(flags, &(&1 in ~w(hidden . unrestricted u))) or
        Enum.any?(values, fn {name, glob} -> name in ~w(g glob iglob) and shows_hidden?(glob) end)

    case paths(parsed, listed?) do
      [] when piped? -> []
      [] -> [{".", hidden?}]
      paths -> Enum.map(paths, &{&1, hidden?})
    end
  end

  defp searched(name, args, _piped?) when name in @greps do
    with true <- Enum.any?(args, &(&1 =~ ~r/\A-[a-zA-Z0-9]*[rRd]|\A--[rd]/)),
         {:ok, parsed} <- Options.parse("grep", args) do
      case paths(parsed, false) do
        [] -> [{".", true}]
        paths -> Enum.map(paths, &{&1, true})
      end
    else
      false -> []
      :error -> Enum.map(["." | args], &{&1, true})
    end
  end

  defp searched("diff", args, _piped?), do: Enum.map(args, &{&1, true})

  # git diff reads any two folders, also outside its own.
  defp searched("git", args, _piped?) do
    if "diff" in args,
      do: for(arg <- args, arg =~ ~r{\A(?:/|~|\.\.(?:/|\z))|/\.\.(?:/|\z)}, do: {arg, true}),
      else: []
  end

  defp searched(_name, _args, _piped?), do: []

  # The first word is the pattern, where no option gives one.
  defp paths(%{values: values, words: words}, no_pattern?) do
    if no_pattern? or Enum.any?(values, &(elem(&1, 0) in ~w(e f regexp file))),
      do: words,
      else: Enum.drop(words, 1)
  end

  # A glob makes rg read the hidden files it matches. One that ends in an extension names it.
  defp shows_hidden?("!" <> _), do: false
  defp shows_hidden?(glob), do: not (glob =~ ~r/\.(?:\w+|\{[\w,]+\})\z/)

  defp holds_secret?(path, cwd, env, hidden?) do
    case Normalize.resolve(path, on_disk(cwd), env) do
      nil -> true
      dir -> above_secrets?(dir, env) or lists_secret?(dir, hidden?)
    end
  end

  defp above_secrets?(dir, env) do
    dir = String.downcase(dir)

    Normalize.inside?(dir, "/proc") or
      Enum.any?(["~", Paths.home(), Paths.config_dir()], fn path ->
        case Normalize.resolve(path, "/", env) do
          nil -> true
          path -> path |> String.downcase() |> Normalize.inside?(dir)
        end
      end)
  end

  defp lists_secret?(dir, hidden?) do
    case Disk.ls(on_disk(dir), timeout: @timeout) do
      {:ok, names} ->
        Enum.any?(names, fn name ->
          (hidden? or not String.starts_with?(name, ".")) and
            Thread.secret_name?(Path.join(dir, name))
        end)

      {:error, reason} ->
        reason not in [:enoent, :enotdir, :eacces]
    end
  end

  defp cd([], cwd, env), do: cd(["~"], cwd, env)
  defp cd([dir | _], cwd, env), do: Normalize.resolve(dir, on_disk(cwd), env)

  # cd - and cd -P lead to a folder that is not known here.
  defp reads?("cd", args, _cwd, _env),
    do: args == [] or match?([<<c, _::binary>>] when c != ?-, args)

  defp reads?("git", args, cwd, env), do: git?(args, cwd, env)

  # These set a variable, or work out one that can hold a command.
  defp reads?(name, args, _cwd, _env) when name in ~w(printf test [),
    do: not Enum.any?(args, &String.starts_with?(&1, "-v"))

  defp reads?("sed", ["-n", lines | _files], _cwd, _env), do: lines =~ ~r/\A[\d,$]+p\z/
  defp reads?("sort", args, _cwd, _env), do: Enum.all?(args, &(&1 =~ ~r/\A(?!-.*o|--)/))

  # A jq program can print the environment or read another file, and one in a file is not read here.
  defp reads?("jq", args, _cwd, _env) do
    Options.read?("jq", args) and
      not Enum.any?(args, &(&1 =~ ~r/\benv\b|\$ENV|\b(?:import|include)\s*["#]/))
  end

  defp reads?(name, args, _cwd, _env) when name in ~w(rg find tree), do: Options.read?(name, args)

  defp reads?("file", args, _cwd, _env),
    do: not Enum.any?(args, &(&1 =~ ~r/\A(-[a-zA-Z]*C|--compile)/))

  defp reads?(name, [flags, script], cwd, env) when name in @shells and flags in ["-c", "-lc"],
    do: plain_text?(script, cwd, env)

  defp reads?(name, _args, _cwd, _env), do: name in @reads

  defp git?(["-C", dir | rest], cwd, env),
    do: git?(rest, Normalize.resolve(dir, on_disk(cwd), env), env)

  defp git?(["--no-pager" | rest], cwd, env), do: git?(rest, cwd, env)

  # Outside a repo, git diff reads any two folders.
  defp git?(args, cwd, _env) do
    case cwd && repo(on_disk(cwd)) do
      :normal -> git?(args)
      :none -> git?(args) and hd(args) != "diff"
      _unknown -> false
    end
  end

  # Git runs commands that the settings in its directory name. Nobody can commit a .git, but the
  # files of a git directory can lie in a repo as plain files, and git takes a folder with them
  # for one.
  defp repo(dir) do
    case {Disk.lstat(Path.join(dir, "HEAD"), timeout: @timeout),
          Disk.lstat(Path.join(dir, ".git"), timeout: @timeout)} do
      {{:error, none}, {:ok, _stat}} when none in [:enoent, :enotdir] ->
        :normal

      {{:error, none}, {:error, nor}}
      when none in [:enoent, :enotdir] and nor in [:enoent, :enotdir] ->
        if dir == "/", do: :none, else: repo(Path.dirname(dir))

      _its_own_or_no_answer ->
        :odd
    end
  end

  defp git?(["branch" | args]),
    do: Enum.all?(args, &(&1 in ~w(-a -r -v -vv --all --remotes --list --show-current)))

  defp git?(["remote" | args]), do: args in [[], ["-v"]]

  defp git?(["grep" | args]), do: Options.read?("git grep", args)
  defp git?([sub | args]) when sub in @git, do: Options.read?("git", args)

  defp git?(_args), do: false

  # Normalize writes /tmp, /var and /etc below /private, which Linux does not have.
  defp on_disk("/private/" <> path), do: "/" <> path
  defp on_disk(cwd), do: cwd

  # A pattern could match such a file, so a hidden name with one asks too.
  defp secret?("-" <> _ = flag, cwd, env) do
    case String.split(flag, "=", parts: 2) do
      [_flag, value] -> secret?(value, cwd, env)
      _none -> false
    end
  end

  defp secret?(word, cwd, env) do
    # git show main:config/.env names a file behind the colon.
    path = word |> String.split(":") |> List.last()

    path =~ ~r{(\A|/)\.[^/]*[*?\[\{]} or path =~ ~r{(\A|/)[*?\[][^/]*(env|key|pem|secret)}i or
      Thread.secret_name?(path) or pattern_finds_secret?(word, cwd, env) or
      case Normalize.resolve(word, on_disk(cwd), env) do
        nil -> true
        real -> Thread.secret?(real)
      end
  end

  # ~/.config/*/hosts.yml names no secret, and the folder before the pattern has one.
  defp pattern_finds_secret?(word, cwd, env) do
    with [before, _] <- String.split(word, ~r/[*?\[]/, parts: 2),
         [_, dir] <- Regex.run(~r{\A(.*/)[^/]*\z}s, before),
         "" <> _ = dir <- Normalize.resolve(dir, on_disk(cwd), env) do
      Normalize.inside?(dir, "/proc") or lists_secret?(dir, false)
    else
      _no_folder -> false
    end
  end
end
