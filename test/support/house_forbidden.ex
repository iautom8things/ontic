defmodule Ontic.House.Forbidden do
  @moduledoc """
  The runner `config/test.exs` gives Ontic's own model: a test that reaches
  a real harness without stubbing it fails here instead.
  """
  @behaviour Ontic.House.Runner

  @impl Ontic.House.Runner
  def run(_pick, _system, _prompt),
    do: raise("a test ran Ontic's own model without stubbing its runner")
end
