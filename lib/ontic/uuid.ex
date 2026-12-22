defmodule Ontic.UUID do
  @moduledoc "UUIDs in text that can also name a slug or ticket."

  # Ecto also casts any 16 bytes as a raw database UUID.
  @spec cast_text(term()) :: {:ok, Ecto.UUID.t()} | :error
  def cast_text(value) when byte_size(value) == 36, do: Ecto.UUID.cast(value)
  def cast_text(_value), do: :error
end
