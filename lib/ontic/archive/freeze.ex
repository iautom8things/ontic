defmodule Ontic.Archive.Freeze do
  @moduledoc """
  Protects an archived copy (ontic.backfill.archive_import_frozen).
  Linux verifies copies by SHA-256 through `Verified`. On Darwin,
  `Chflags` sets the user immutable flag, which neither Ontic nor an agent can write through.
  Tests choose another implementation with
  `config :ontic, Ontic.Archive.Freeze, <module>`: the immutable flag would
  outlive the test's tmp dir, and Linux CI has no chflags (04b T18).

  `thaw/1` clears the flag on a copy an import gives up on, so a failed
  import leaves no frozen file behind.
  """

  @doc "Applies the storage protection at `path`."
  @callback freeze(Path.t()) :: :ok | {:error, term()}

  @doc "Clears what `freeze/1` set, for a copy an import gives up on."
  @callback thaw(Path.t()) :: :ok | {:error, term()}

  @doc "The configured implementation."
  @spec impl() :: module()
  def impl, do: Ontic.Env.get(__MODULE__, default(:os.type()))

  def default({:unix, :darwin}), do: __MODULE__.Chflags
  def default(_), do: __MODULE__.Verified

  def label(__MODULE__.Chflags), do: "immutable"
  def label(__MODULE__.Verified), do: "tamper-evident"

  def filename(__MODULE__.Verified, file), do: file.sha256
  def filename(_, file), do: file.name
end
