defmodule Ontic.Terminals.CrashReport do
  @moduledoc """
  What the log may say when a process that carries the owner's typing breaks. What they type can be
  a password, and agents read the log. So a report says which terminal it was and where the code
  broke, and nothing of what the process held or was asked.

  The reason counts too. An error can quote the term it broke on, and a stack trace can have the
  arguments of its last call. OTP adds that trace after `c:GenServer.format_status/1`, so a
  translator of Logger takes the arguments out of it.

  It does so for every process, since any can hold a secret: a page's socket has the login token of
  who opened it. Of the last message only its name stays, and the state goes. A process whose
  `format_status/1` puts `:left_out` in the place of the message has chosen what its state may say,
  as sessions and sign-ins do, and keeps that.
  """

  alias Ontic.Accounts.UserToken

  # What Logger prints of a process beside the reason.
  @held [:state, :queue, :postponed, :args]

  @doc "Registers `translate/4`, which Logger then asks before its own one, and `without_login/2`."
  @spec attach() :: :ok
  def attach do
    :ok = Logger.add_translator({__MODULE__, :translate})

    # Last, so that it reads what the translators wrote. `:logger.add_primary_filter/2` puts it first.
    %{filters: filters} = :logger.get_primary_config()
    login = {__MODULE__, {&__MODULE__.without_login/2, []}}
    :logger.set_primary_config(:filters, List.keystore(filters, __MODULE__, 0, login))
  end

  @doc "Lets Logger write the report of a process that broke, without what the process held."
  def translate(level, :error, :report, {label, %{reason: reason} = report}) do
    report = %{without_held(report) | reason: without_arguments(reason)}
    Logger.Translator.translate(level, :error, :report, {label, report})
  end

  def translate(_level, _kind, _type, _message), do: :none

  @doc "Takes login tokens out of an error. Its words can quote a socket, and Phoenix logs some itself."
  @spec without_login(:logger.log_event(), term()) :: :logger.log_event()
  def without_login(%{level: :error, msg: {:string, text}} = event, _extra),
    do: %{event | msg: {:string, without_login(text)}}

  # So Logger keeps what a translator wrote.
  def without_login(%{level: :error, msg: {:report, %{elixir_translation: text} = r}} = event, _),
    do: %{event | msg: {:report, %{r | elixir_translation: without_login(text)}}}

  def without_login(event, _extra), do: event

  defp without_login(text) when is_binary(text), do: UserToken.redact(text)

  # Logger drops a filter that raises, so odd text goes on as it is.
  defp without_login(chardata) do
    case :unicode.characters_to_binary(chardata) do
      text when is_binary(text) -> UserToken.redact(text)
      _invalid -> chardata
    end
  end

  defp without_held(%{last_message: :left_out} = report), do: report

  defp without_held(report) do
    @held
    |> Enum.reduce(report, &Map.replace(&2, &1, :left_out))
    |> Map.replace_lazy(:last_message, &kind/1)
  end

  defp without_arguments({:EXIT, reason}), do: {:EXIT, without_arguments(reason)}
  defp without_arguments({why, [_ | _] = stack}), do: {why, Enum.map(stack, &call/1)}

  # A `:gen_statem` says how it broke first.
  defp without_arguments({class, why, stack}) when is_list(stack),
    do: {class, why, Enum.map(stack, &call/1)}

  defp without_arguments(reason), do: reason

  @doc "For `c:GenServer.format_status/1`. Only the `keep` keys of the state stay."
  @spec format(:gen_server.format_status(), [atom()]) :: :gen_server.format_status()
  def format(status, keep) do
    status
    |> Map.replace_lazy(:state, &Map.take(&1, keep))
    |> Map.replace(:message, :left_out)
    |> Map.replace(:log, [])
    |> Map.replace_lazy(:reason, &reason/1)
  end

  defp reason({why, [{_module, _name, _args, _at} | _] = stack}),
    do: {kind(why), Enum.map(stack, &call/1)}

  # The exit of a call to another process quotes the call.
  defp reason({why, {module, name, args}}) when is_list(args),
    do: {kind(why), {module, name, length(args)}}

  defp reason(why), do: kind(why)

  defp call({module, name, args, at}) when is_list(at) do
    arity = if is_list(args), do: length(args), else: args
    {module, name, arity, Keyword.take(at, [:file, :line])}
  end

  defp call({function, args, at}) when is_function(function) and is_list(at) do
    arity = if is_list(args), do: length(args), else: args
    {function, arity, Keyword.take(at, [:file, :line])}
  end

  # What else a list after the reason holds is no trace, and may be anything.
  defp call(_other), do: :left_out

  defp kind(why) when is_atom(why), do: why
  defp kind({:"$gen_cast", message}), do: kind(message)
  defp kind(%{__exception__: true, __struct__: name}), do: name
  defp kind(why) when is_tuple(why) and tuple_size(why) > 0, do: kind(elem(why, 0))
  defp kind(_why), do: :left_out
end
