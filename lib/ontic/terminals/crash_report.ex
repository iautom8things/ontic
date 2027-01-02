defmodule Ontic.Terminals.CrashReport do
  @moduledoc """
  What the log may say when a process that carries the owner's typing breaks. What they type can be
  a password, and agents read the log. So a report says which terminal it was and where the code
  broke, and nothing of what the process held or was asked.

  The reason counts too. An error can quote the term it broke on, and a stack trace can have the
  arguments of its last call. OTP adds that trace after `c:GenServer.format_status/1`, so a
  translator of Logger takes the arguments out of it. It does so for every process whose
  `format_status/1` puts `:left_out` in the place of the message, as sessions and sign-ins do.
  """

  @doc "Registers `translate/4`, which Logger then asks before its own one."
  @spec attach() :: :ok
  def attach, do: Logger.add_translator({__MODULE__, :translate})

  @doc "Lets Logger write the report of a process whose message was left out, without arguments."
  def translate(
        level,
        :error,
        :report,
        {:logger,
         %{
           label: {:gen_server, :terminate},
           last_message: :left_out,
           reason: {why, [_ | _] = stack}
         } = report}
      ) do
    report = %{report | reason: {why, Enum.map(stack, &call/1)}}
    Logger.Translator.translate(level, :error, :report, {:logger, report})
  end

  def translate(_level, _kind, _type, _message), do: :none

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

  # What else a list after the reason holds is no trace, and may be anything.
  defp call(_other), do: :left_out

  defp kind(why) when is_atom(why), do: why
  defp kind(%{__exception__: true, __struct__: name}), do: name
  defp kind(why) when is_tuple(why) and tuple_size(why) > 0, do: kind(elem(why, 0))
  defp kind(_why), do: :left_out
end
