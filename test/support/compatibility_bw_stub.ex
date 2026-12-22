defmodule Ontic.CompatibilityBwStub do
  @moduledoc """
  Deterministic `Ontic.Bw` stub for compatibility fixture tests.

  Avoids forking `bw` or `bw-url` while exercising real `Ontic.Bw.list/3`
  dispatch, allowlist enforcement, and `{:ok, link}` vs `:bare` attachment in
  `Ontic.CompatibilityFixtures`.
  """
  @behaviour Ontic.Bw

  @impl Ontic.Bw
  def run(["-C", _board, "list" | _rest]) do
    {:ok,
     Jason.encode!([
       %{"id" => "ont-pushed-1", "title" => "Pushed compatibility ticket", "status" => "open"},
       %{"id" => "ont-unpushed-9", "title" => "Local unpushed ticket", "status" => "open"}
     ])}
  end

  def run(_args), do: {:ok, "[]"}

  @impl Ontic.Bw
  def url(_board, "ont-pushed-1"),
    do: {:ok, "https://github.com/example/ontic/blob/beadwork/issues/ont-pushed-1.json"}

  def url(_board, _id), do: :bare
end
