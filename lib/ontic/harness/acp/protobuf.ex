defmodule Ontic.Harness.ACP.Protobuf do
  @moduledoc """
  A protobuf wire-format reader with no schema, for agy's conversation store
  (`Ontic.Harness.ACP.AgyStore`). `decode/1` splits a message into its
  fields; a length-delimited field is left as bytes, and `message/2` or
  `string/2` reads it as a nested message or as text when the caller knows
  which it is. Groups and malformed input give `:error`, never a raise.
  """

  @type field :: {pos_integer(), 0 | 1 | 2 | 5, non_neg_integer() | binary()}

  @doc "The fields of `bin`, in order: `{:ok, fields}` or `:error`."
  @spec decode(binary()) :: {:ok, [field()]} | :error
  def decode(bin) when is_binary(bin), do: fields(bin, [])

  defp fields(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp fields(bin, acc) do
    with {:ok, key, rest} <- varint(bin),
         number when number > 0 <- Bitwise.bsr(key, 3),
         {:ok, value, rest} <- value(Bitwise.band(key, 7), rest) do
      fields(rest, [{number, Bitwise.band(key, 7), value} | acc])
    else
      _ -> :error
    end
  end

  defp value(0, bin), do: varint(bin)
  defp value(1, <<v::binary-size(8), rest::binary>>), do: {:ok, v, rest}
  defp value(5, <<v::binary-size(4), rest::binary>>), do: {:ok, v, rest}

  defp value(2, bin) do
    with {:ok, size, rest} <- varint(bin),
         <<v::binary-size(size), rest::binary>> <- rest do
      {:ok, v, rest}
    else
      _ -> :error
    end
  end

  defp value(_wire, _bin), do: :error

  defp varint(bin, shift \\ 0, acc \\ 0)

  defp varint(<<1::1, b::7, rest::binary>>, shift, acc) when shift < 64,
    do: varint(rest, shift + 7, acc + Bitwise.bsl(b, shift))

  defp varint(<<0::1, b::7, rest::binary>>, shift, acc),
    do: {:ok, acc + Bitwise.bsl(b, shift), rest}

  defp varint(_bin, _shift, _acc), do: :error

  @doc "The first field `number` of `fields` read as a nested message, or nil."
  @spec message([field()] | nil, pos_integer()) :: [field()] | nil
  def message(nil, _number), do: nil

  def message(fields, number) do
    Enum.find_value(fields, fn
      {^number, 2, bytes} ->
        case decode(bytes) do
          {:ok, nested} -> nested
          :error -> nil
        end

      _field ->
        nil
    end)
  end

  @doc "The nested message at `path`, one field number per level, or nil."
  @spec path([field()] | nil, [pos_integer()]) :: [field()] | nil
  def path(fields, numbers), do: Enum.reduce(numbers, fields, &message(&2, &1))

  @doc "The first field `number` of `fields` read as UTF-8 text, or nil."
  @spec string([field()] | nil, pos_integer()) :: String.t() | nil
  def string(nil, _number), do: nil

  def string(fields, number) do
    Enum.find_value(fields, fn
      {^number, 2, bytes} -> if String.valid?(bytes), do: bytes
      _field -> nil
    end)
  end

  @doc "The first varint field `number` of `fields`, or nil."
  @spec integer([field()] | nil, pos_integer()) :: non_neg_integer() | nil
  def integer(nil, _number), do: nil

  def integer(fields, number) do
    Enum.find_value(fields, fn
      {^number, 0, value} -> value
      _field -> nil
    end)
  end
end
