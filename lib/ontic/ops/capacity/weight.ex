defmodule Ontic.Ops.Capacity.Weight do
  @moduledoc """
  How strong the owner says this machine is, light, standard or beefy
  (ontic.platform.machine_weight). It takes the place of the measured speed of a
  core. The word stands in `machine_weight` in the config directory, and with no
  such file Ontic goes by what it measured.
  """

  alias Ontic.HostFiles

  # In the units of Ontic.Ops.Capacity.Speed. First guesses, each twice the one before.
  @speeds [light: 500.0, standard: 1_000.0, beefy: 2_000.0]
  @names Map.new(Keyword.keys(@speeds), &{Atom.to_string(&1), &1})

  @type t :: :light | :standard | :beefy

  @doc "The weights, the lightest first."
  @spec all() :: [t()]
  def all, do: Keyword.keys(@speeds)

  @doc "The speed of a core a weight stands for, or nil with none."
  @spec speed(t() | nil) :: float() | nil
  def speed(nil), do: nil
  def speed(weight), do: Keyword.fetch!(@speeds, weight)

  @doc "The weight that `name` names, or nil."
  @spec parse(term()) :: t() | nil
  def parse(name), do: @names[name]

  @doc "The weight the owner set, or nil."
  @spec saved() :: t() | nil
  def saved do
    case File.read(path()) do
      {:ok, text} -> text |> String.trim() |> parse()
      {:error, _none} -> nil
    end
  end

  @doc "Keeps the owner's `weight`. Nil goes back to what Ontic measured."
  @spec save(t() | nil) :: :ok | {:error, String.t()}
  def save(nil), do: HostFiles.remove(path())
  def save(weight), do: HostFiles.write(path(), Atom.to_string(weight))

  defp path, do: Path.join(Ontic.Paths.config_dir(), "machine_weight")
end
