defmodule Ontic.Runtime.Gate.Reads do
  @moduledoc """
  Tells whether a shell command only reads, so that Ask me asks nothing for it
  (ontic.runtime.floor.plain_reads). Each command in it is one of a short list, no
  output goes to a file, nothing in it runs another command, and no word names a file
  that can hold a secret. Whatever it cannot read is no plain read.
  """

  alias Ontic.Runtime.Gate.{Call, Normalize, Shell}
  alias Ontic.Tools.Thread

  @reads ~w(cd pwd ls cat head tail wc nl tac cut tr grep egrep fgrep zgrep rg jq diff cmp comm
            stat file du df tree basename dirname realpath readlink which type
            echo printf true test [ whoami id uname sleep)
  @git ~w(status log diff show rev-parse ls-files ls-tree blame describe shortlog rev-list
          merge-base cat-file show-ref grep)
  @find_acts ~w(-exec -execdir -ok -okdir -delete -fprint -fprint0 -fprintf -fls)
  @shells ~w(sh bash zsh)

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
      plain_all?(commands, cwd, env)
    else
      _other -> false
    end
  end

  # Paths go by the folder a cd before them leads to.
  defp plain_all?([], _cwd, _env), do: true

  defp plain_all?([%{words: words} | rest], cwd, env) do
    if Enum.all?(words, &(not &1.dynamic?)) do
      [name | args] = Enum.map(words, & &1.text)

      reads?(name, args, cwd, env) and not Enum.any?(files(name, args), &secret?(&1, cwd, env)) and
        plain_all?(rest, if(name == "cd", do: cd(args, cwd, env), else: cwd), env)
    else
      false
    end
  end

  # The first word of jq is its filter, no file.
  defp files("jq", args) do
    {flags, rest} = Enum.split_while(args, &String.starts_with?(&1, "-"))
    flags ++ Enum.drop(rest, 1)
  end

  defp files(_name, args), do: args

  defp cd([], cwd, _env), do: cwd
  defp cd([dir | _], cwd, env), do: Normalize.resolve(dir, on_disk(cwd), env)

  defp reads?("git", args, _cwd, _env), do: git?(args)
  defp reads?("find", args, _cwd, _env), do: not Enum.any?(args, &(&1 in @find_acts))
  defp reads?("sed", ["-n", lines | _files], _cwd, _env), do: lines =~ ~r/\A[\d,$]+p\z/
  defp reads?("sort", args, _cwd, _env), do: Enum.all?(args, &(&1 =~ ~r/\A(?!-.*o|--)/))
  # A jq program can print the environment, and one in a file is not read here.
  defp reads?("jq", args, _cwd, _env),
    do: not Enum.any?(args, &(&1 =~ ~r/\benv\b|\$ENV|\A-[a-zA-Z]*f|\A--from-file|\A-[a-zA-Z]*L/))

  defp reads?("rg", args, _cwd, _env), do: not Enum.any?(args, &String.starts_with?(&1, "--pre"))

  defp reads?("tree", args, _cwd, _env),
    do: not Enum.any?(args, &(&1 =~ ~r/\A(-[a-zA-Z]*o|--output)/))

  defp reads?("file", args, _cwd, _env),
    do: not Enum.any?(args, &(&1 =~ ~r/\A(-[a-zA-Z]*C|--compile)/))

  defp reads?(name, [flags, script], cwd, env) when name in @shells and flags in ["-c", "-lc"],
    do: plain_text?(script, cwd, env)

  defp reads?(name, _args, _cwd, _env), do: name in @reads

  defp git?(["-C", _dir | rest]), do: git?(rest)
  defp git?(["--no-pager" | rest]), do: git?(rest)

  defp git?(["branch" | args]),
    do: Enum.all?(args, &(&1 in ~w(-a -r -v -vv --all --remotes --list --show-current)))

  defp git?(["remote" | args]), do: args in [[], ["-v"]]

  defp git?([sub | args]) when sub in @git do
    not Enum.any?(args, fn arg ->
      String.starts_with?(arg, ["--output", "--ext-diff", "--textconv", "--open-files", "-O"])
    end)
  end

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

    path =~ ~r{(\A|/)\.[^/]*[*?\[]} or path =~ ~r{(\A|/)[*?\[][^/]*(env|key|pem|secret)}i or
      Thread.secret_name?(path) or
      case Normalize.resolve(word, on_disk(cwd), env) do
        nil -> true
        real -> Thread.secret?(real)
      end
  end
end
