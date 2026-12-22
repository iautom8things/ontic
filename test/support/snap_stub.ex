defmodule Ontic.Parts.SnapStub do
  @moduledoc """
  A capture that starts no browser, set with
  `Ontic.TestEnv.put(:part_snap, Ontic.Parts.SnapStub)`. It answers a 1×1
  PNG, or `Ontic.Env.get(:part_snap_result)` when a test sets one, such as
  `{:error, :busy}`.
  """
  @behaviour Ontic.Parts.Snap

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
       )

  def png, do: @png

  @impl Ontic.Parts.Snap
  def capture(doc, opts) when is_binary(doc) and is_list(opts),
    do: Ontic.Env.get(:part_snap_result, {:ok, @png})
end
