defmodule Ontic.UUID do
  @moduledoc "UUIDs in text that can also name a slug or ticket."

  # Ecto also casts any 16 bytes as a raw database UUID.
  @spec cast_text(term()) :: {:ok, Ecto.UUID.t()} | :error
  def cast_text(value) when byte_size(value) == 36, do: Ecto.UUID.cast(value)
  def cast_text(_value), do: :error

  @doc """
  The smallest version 7 id that can be made at `time`. Rows with such ids lie in the order of
  their time, so `id < floor` finds the older ones by the key alone.
  """
  @spec floor(DateTime.t()) :: Ecto.UUID.t()
  def floor(time) do
    <<high::binary-size(8), low::binary>> =
      time
      |> DateTime.to_unix(:millisecond)
      |> Integer.to_string(16)
      |> String.downcase()
      |> String.pad_leading(12, "0")

    "#{high}-#{low}-7000-8000-000000000000"
  end
end
