defmodule Ontic.TestHost do
  @moduledoc """
  Where the `:host` and e2e tests find the real machine's tools. The
  defaults suit a plain install. `ops/host-tests.mk`, when the checkout has
  one, exports this host's own paths and the Makefile includes it.
  """

  @doc "The folder with the agent CLIs or their shims."
  def shim_dir do
    System.get_env("ONTIC_TEST_SHIM_DIR") ||
      Path.join(Ontic.TestTripwire.real_home(), ".local/bin")
  end

  @doc "The work login's profile name in the real registries."
  def work_profile, do: System.get_env("ONTIC_TEST_WORK_PROFILE", "work")

  @doc "The shared worktree make module, which has no default."
  def worktree_mk, do: System.fetch_env!("ONTIC_TEST_WORKTREE_MK")
end
