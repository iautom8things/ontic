defmodule Ontic.Parts.PageBrowserStub do
  @moduledoc """
  A page capture that starts no browser, set with
  `Ontic.TestEnv.put(:page_browser, Ontic.Parts.PageBrowserStub)`. It hands
  the URL and the shot to `:page_browser_fun`, so a test stands in for the
  browser, or answers a 1×1 PNG.
  """
  @behaviour Ontic.Parts.Snap.Browser

  @impl Ontic.Parts.Snap.Browser
  def capture(_exe, url, shot) do
    case Ontic.Env.get(:page_browser_fun) do
      nil -> {:ok, %{png: Ontic.Parts.SnapStub.png(), rect: nil}}
      fun -> fun.(url, shot)
    end
  end
end
