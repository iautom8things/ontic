defmodule Ontic.Reason do
  @moduledoc """
  Why something failed, as a sentence a person can read (ontic.web.shell.req.plain_copy).

  A reason comes from Erlang, Ecto or a program as an atom, a tuple or an exception. The
  text on a page or in an answer to an agent takes `words/2`, and the raw reason goes to
  the log. The log gets its names only: a launch that raised can carry the session's
  bearer in its arguments, and a changeset holds what somebody wrote.
  """
  require Logger

  @no_way [:ehostunreach, :enetunreach, :enetdown, :ehostdown, :nxdomain]

  @doc """
  `reason` as a sentence. `what` failed, for the log, which gets every reason that was not
  text already.
  """
  @spec words(term(), String.t()) :: String.t()
  def words(reason, _what) when is_binary(reason), do: sentence(reason)
  def words({:refused, text}, _what) when is_binary(text), do: sentence(text)

  def words(reason, what) do
    log(reason, what)
    said(reason)
  end

  @doc "That Ontic could not reach the machine `name`. The raw reason goes to the log."
  @spec unreachable(String.t(), term()) :: String.t()
  def unreachable(name, reason) do
    log(reason, "Reaching #{name}")

    "Ontic could not reach #{name}. " <>
      case root(reason) do
        :timeout -> "It did not answer in time."
        root when root in [:econnrefused | @no_way] -> "It is off or away."
        _other -> "The connection failed."
      end
  end

  @doc """
  For an `error` that `program` sent without a message, as the end of a sentence. The log
  gets the code and the keys of the error, never its values.
  """
  @spec wordless(term(), String.t()) :: String.t()
  def wordless(error, program) do
    Logger.warning("#{program} sent an error without a message: #{shape(error)}")
    "it gave no reason in words"
  end

  defp shape(%{} = error) do
    code = if is_integer(error["code"]), do: "code #{error["code"]}, ", else: ""
    code <> "keys #{error |> Map.keys() |> Enum.map_join(", ", &to_string/1)}"
  end

  defp shape(error), do: name(error)

  @doc "Why a connection failed, as the end of a sentence. It logs nothing."
  @spec connection(term()) :: String.t()
  def connection(reason) do
    case root(reason) do
      :timeout -> "it did not answer within the time limit"
      :econnrefused -> "nothing answers there"
      :closed -> "the connection ended early"
      root when root in @no_way -> "the network finds no way to it"
      _other -> "the connection failed"
    end
  end

  defp said(%Ecto.Changeset{errors: [{field, {message, opts}} | _]}) do
    message =
      Enum.reduce(opts, message, fn
        {key, value}, text when is_binary(value) or is_number(value) ->
          String.replace(text, "%{#{key}}", to_string(value))

        _opt, text ->
          text
      end)

    field = field |> to_string() |> String.replace("_", " ") |> String.capitalize()
    sentence("#{field} #{message}")
  end

  defp said(reason), do: reason |> root() |> known()

  defp known(:timeout), do: "It took too long."
  defp known(:quota), do: "The login is at its usage limit."
  defp known(:login_expired), do: "The login has expired."
  defp known(:archived), do: "The thread is archived."
  defp known(:not_live), do: "The session has ended."
  defp known(:not_found), do: "It is not there any more."
  defp known(:gone), do: "It is not there any more."
  defp known(:stopped), do: "It was stopped."
  defp known(:not_resumable), do: "Its earlier conversation is not there any more."

  defp known(reason) when is_atom(reason) do
    case :file.format_error(reason) do
      ~c"unknown POSIX error" ++ _ -> unknown()
      text -> text |> to_string() |> :string.titlecase() |> sentence()
    end
  end

  defp known(_reason), do: unknown()

  defp unknown, do: "Ontic's log has the details."

  defp sentence(text) do
    text = String.trim(text)
    if text =~ ~r/[.!?]\z/, do: text, else: text <> "."
  end

  # The atom inside: of a transport error, an exit with its stack, or {:error, why}.
  defp root(%{__exception__: true, reason: reason}), do: root(reason)
  defp root({:error, reason}), do: root(reason)
  defp root({reason, stack}) when is_list(stack), do: root(reason)
  defp root({:timeout, _call}), do: :timeout
  defp root(reason), do: reason

  defp log(reason, what), do: Logger.warning("#{what} failed: #{name(reason)}")

  defp name(%Ecto.Changeset{errors: errors}),
    do: "a changeset with errors on #{inspect(Keyword.keys(errors))}"

  defp name(%{__exception__: true, reason: reason} = error),
    do: "#{inspect(error.__struct__)} #{name(reason)}"

  defp name(%module{}), do: inspect(module)
  defp name(reason) when is_atom(reason) or is_number(reason), do: inspect(reason)

  defp name({reason, [{module, function, _arity, _where} | _]})
       when is_atom(module) and is_atom(function),
       do: "#{name(reason)} in #{inspect(module)}.#{function}"

  defp name(reason) when is_tuple(reason),
    do: "{" <> (reason |> Tuple.to_list() |> Enum.map_join(", ", &name/1)) <> "}"

  defp name(reason) when is_binary(reason), do: "a text"
  defp name(reason) when is_list(reason), do: "a list"
  defp name(_reason), do: "a term"
end
