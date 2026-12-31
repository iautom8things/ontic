defmodule Ontic.Sentry.Known do
  @moduledoc """
  Which names out of Sentry may stand in Ontic's own words (ontic.sentry.known). Whoever has a
  site's public key can send any name, also a sentence without spaces that tells an agent what to
  do. So a name counts only when the project's own repo has it too, on its default branch as last
  fetched. What cannot be found is left out, and the link to Sentry stays.

  It runs git, so it is called outside of a transaction.
  """
  alias Ontic.Worktrees
  alias Ontic.Worktrees.Diff

  @type_name ~r/\A(?=.{1,64}\z)[A-Z][A-Za-z0-9]*([.:]{1,2}[A-Z][A-Za-z0-9]*){0,5}\z/
  @file_name ~r/\A[A-Za-z0-9_.\/-]{1,200}\z/
  @git ~w(--no-pager --no-optional-locks -c core.fsmonitor=false)
  @timeout to_timeout(second: 10)
  @most_bytes 16 * 1024 * 1024

  # Errors that no repo has to name, since the language or a common library raises them.
  @common ~w(
    ArgumentError ArithmeticError BadArityError BadBooleanError BadFunctionError BadMapError
    BadStructError CaseClauseError CondClauseError CompileError Enum.EmptyError
    Enum.OutOfBoundsError ErlangError File.Error FunctionClauseError Jason.DecodeError
    Jason.EncodeError KeyError MatchError Protocol.UndefinedError RuntimeError SyntaxError
    SystemLimitError TokenMissingError TryClauseError UndefinedFunctionError UnicodeConversionError
    WithClauseError DBConnection.ConnectionError DBConnection.OwnershipError Ecto.CastError
    Ecto.ChangeError Ecto.ConstraintError Ecto.InvalidChangesetError Ecto.MultipleResultsError
    Ecto.NoPrimaryKeyFieldError Ecto.NoResultsError Ecto.Query.CastError Ecto.QueryError
    Ecto.StaleEntryError Finch.Error Mint.HTTPError Mint.TransportError Oban.CrashError
    Oban.PerformError Oban.TimeoutError Phoenix.ActionClauseError Phoenix.NotAcceptableError
    Phoenix.Router.NoRouteError Phoenix.Template.UndefinedError Plug.CSRFProtection.InvalidCSRFTokenError
    Plug.Conn.InvalidQueryError Plug.Parsers.BadEncodingError Plug.Parsers.ParseError
    Plug.Parsers.RequestTooLargeError Plug.TimeoutError Postgrex.Error Req.HTTPError
    Req.TransportError
    AbortError AggregateError DataCloneError Error EvalError NetworkError NotAllowedError
    NotFoundError QuotaExceededError RangeError ReferenceError SecurityError TimeoutError TypeError
    URIError
    AssertionError AttributeError ConnectionError EOFError IOError ImportError IndexError
    LookupError MemoryError ModuleNotFoundError NameError NotImplementedError OSError OverflowError
    PermissionError RecursionError StopIteration UnboundLocalError UnicodeDecodeError ValueError
    ZeroDivisionError
  )

  @doc """
  The `type` and the `file` of an error as they may be shown: the type when the repo at `root` has
  the whole of it as one word, or it is a common one, and the file as the repo's own path when
  exactly one file ends in the same two parts or more. Each is nil when it is not found.
  """
  @spec names(Path.t(), String.t() | nil, String.t() | nil) ::
          %{exception_type: String.t() | nil, file: String.t() | nil}
  def names(root, type, file), do: %{exception_type: type(root, type), file: file(root, file)}

  @doc """
  The `version` of a release without the `name@` that Sentry puts before it, when the repo at `root`
  has a tag of that name, also with a v. Else nil: a version without a tag proves nothing.
  """
  @spec release(Path.t(), String.t()) :: String.t() | nil
  def release(root, version) do
    version = version |> String.split("@") |> List.last()

    if version =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._+-]{0,99}\z/ and
         Enum.any?([version, "v" <> version], &tag?(root, &1)),
       do: version
  end

  defp tag?(root, tag),
    do: match?({:ok, _}, git(root, ["show-ref", "--verify", "--quiet", "refs/tags/" <> tag]))

  defp type(_root, type) when type in @common, do: type

  defp type(root, type) when is_binary(type) do
    with true <- type =~ @type_name,
         {:ok, _} <- git(root, ["grep", "-qwF", "-e", type, Diff.base(root), "--"]) do
      type
    else
      _not_found -> nil
    end
  end

  defp type(_root, nil), do: nil

  defp file(root, file) when is_binary(file) do
    with true <- file =~ @file_name,
         [_, _ | _] = parts <- String.split(file, "/", trim: true),
         {:ok, out} <- git(root, ["ls-tree", "-r", "-z", "--name-only", Diff.base(root)]) do
      only(Enum.reverse(parts), String.split(out, <<0>>, trim: true))
    else
      _not_found -> nil
    end
  end

  defp file(_root, nil), do: nil

  # The files that end in the most parts of the name. One is an answer, several are none.
  defp only(parts, paths) do
    {best, found} =
      Enum.reduce(paths, {2, []}, fn path, {best, found} ->
        case same(parts, path |> String.split("/") |> Enum.reverse()) do
          n when n > best -> {n, [path]}
          ^best -> {best, [path | found]}
          _fewer -> {best, found}
        end
      end)

    if best >= 2 and match?([_one], found), do: hd(found)
  end

  defp same([part | parts], [part | others]), do: 1 + same(parts, others)
  defp same(_parts, _others), do: 0

  defp git(root, args),
    do:
      Worktrees.run("git #{hd(args)}", "git", @git ++ args, root, @timeout,
        max_bytes: @most_bytes
      )
end
