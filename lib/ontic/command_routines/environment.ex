defmodule Ontic.CommandRoutines.Environment do
  @moduledoc """
  The environment a command gets (ontic.command_routines.req.environment). It
  starts empty and holds four layers, where a later one wins: a small base, a PATH
  of folders that exist, the routine's own lines, and Ontic's ONTIC_ variables.
  So a run by day and one at night see the same variables, and none of Ontic's own.

  A routine's environment is text with one NAME=value per line. A line that starts
  with `#` is a comment. `$HOME` and `$PATH`, also with braces, stand for the value
  so far, and everything else is taken as written, quotes included.
  """
  alias Ontic.CommandRoutines.Run
  alias Ontic.Paths
  alias Ontic.Runtime.ChildEnv

  @name ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @reference ~r/\$\{(HOME|PATH)\}|\$(HOME|PATH)(?![A-Za-z0-9_])/
  @inherited ~w(USER LOGNAME TMPDIR LANG LC_ALL LC_CTYPE)
  @taken "Names that start with ONTIC_ are taken."

  @type pair :: {name :: String.t(), value :: String.t()}

  @doc "Reads a routine's lines. An error holds the number of the first bad line and a sentence for the form."
  @spec parse(String.t()) :: {:ok, [pair()]} | {:error, pos_integer(), String.t()}
  def parse(text) do
    lines = read(text)

    case Enum.find(lines, &match?({:error, _line, _why}, &1)) do
      nil -> {:ok, lines}
      error -> error
    end
  end

  @doc "The names of a routine's lines, one per line, without their values."
  @spec names(String.t()) :: String.t()
  def names(text), do: text |> pairs() |> Enum.map_join("\n", &elem(&1, 0))

  @doc "What every command starts with, before the routine's own lines."
  @spec base(%{optional(String.t()) => String.t()}) :: [pair()]
  def base(os_env \\ System.get_env()) do
    home = Paths.home()
    user = Path.basename(home)

    defaults = [
      {"HOME", home},
      {"USER", user},
      {"LOGNAME", user},
      {"SHELL", "/bin/sh"},
      {"TMPDIR", "/tmp"},
      {"LANG", utf8()}
    ]

    inherited =
      for name <- @inherited ++ ChildEnv.owner_tools(),
          value = os_env[name],
          value != "",
          do: {name, value}

    merge(defaults, inherited ++ [{"TERM", "dumb"}, {"PATH", path(home, os_env["RELEASE_ROOT"])}])
  end

  @doc """
  All a try of `run` gets, with its folder `dir` and the start of the routine's
  last good run.
  """
  @spec build(Run.t(), Path.t(), DateTime.t() | nil) :: [pair()]
  def build(%Run{} = run, dir, last_success_at) do
    base()
    |> add(pairs(run.environment))
    |> merge([
      {"ONTIC_RESULT", Path.join(dir, "result.md")},
      {"ONTIC_ROUTINE", run.name},
      {"ONTIC_RUN_ID", run.id},
      {"ONTIC_TRIGGER", run.trigger},
      {"ONTIC_ATTEMPT", to_string(run.attempt)},
      {"ONTIC_SCHEDULED_FOR", iso(run.scheduled_for)},
      {"ONTIC_LAST_SUCCESS_AT", iso(last_success_at)}
    ])
  end

  # A saved routine has no bad line. Should a later release read one differently,
  # its other lines still count.
  defp pairs(text), do: for({_name, _value} = pair <- read(text), do: pair)

  defp read(text) do
    for {line, number} <- text |> String.split(["\r\n", "\n"]) |> Enum.with_index(1),
        line = String.trim_leading(line),
        line != "" and not String.starts_with?(line, "#"),
        do: read_line(line, number)
  end

  defp read_line(line, number) do
    with [name, value] <- String.split(line, "=", parts: 2),
         true <- name =~ @name and not String.contains?(value, <<0>>) do
      # The runner's own shell variables start with ontic_, in lower case.
      if name |> String.downcase() |> String.starts_with?("ontic_"),
        do: {:error, number, @taken},
        else: {name, value}
    else
      _not_a_pair -> {:error, number, "Line #{number} is not NAME=value."}
    end
  end

  defp add(env, pairs) do
    Enum.reduce(pairs, env, fn {name, value}, env ->
      merge(env, [{name, expand(value, env)}])
    end)
  end

  defp expand(value, env) do
    Regex.replace(@reference, value, fn _all, braced, bare ->
      {_name, value} = List.keyfind!(env, braced <> bare, 0)
      value
    end)
  end

  defp merge(env, pairs),
    do: Enum.reduce(pairs, env, &List.keystore(&2, elem(&1, 0), 0, &1))

  # Homebrew stands before the version managers, whose shims pick the version of
  # whatever project the folder belongs to.
  defp path(home, release_root) do
    service = Ontic.Env.get(:service_path, "") |> ChildEnv.strip_release_path(release_root)

    [
      Path.join(home, ".local/bin"),
      "/opt/homebrew/bin",
      "/usr/local/bin",
      Path.join(home, ".asdf/shims"),
      Path.join(home, ".mise/shims"),
      Path.join(home, ".local/share/mise/shims"),
      Path.join(home, ".orbstack/bin")
    ]
    |> Enum.concat(String.split(service, ":", trim: true))
    |> Enum.concat(~w(/usr/bin /bin /usr/sbin /sbin))
    |> Enum.uniq()
    |> Enum.filter(&File.dir?/1)
    |> Enum.join(":")
  end

  defp utf8, do: if(match?({:unix, :darwin}, :os.type()), do: "en_US.UTF-8", else: "C.UTF-8")

  defp iso(nil), do: ""
  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
end
