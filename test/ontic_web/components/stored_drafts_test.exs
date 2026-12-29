defmodule OnticWeb.StoredDraftsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias OnticWeb.Components.Surfaces
  alias OnticWeb.HookSource

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.draft_copies"

  @node System.find_executable("node")

  @tag skip: is_nil(@node) && "needs node"
  test "drafts outlive writes that localStorage loses, and nothing sent comes back" do
    {out, status} =
      System.cmd(@node, ["--test", "test/browser/stored_drafts.mjs"], stderr_to_stdout: true)

    assert status == 0, out
  end

  test "every reader and writer of a draft goes through stored_drafts.js" do
    for {path, hook} <- [
          {"lib/ontic_web/components/thread_components.ex", ".Composer"},
          {"lib/ontic_web/components/rail.ex", ".Drafts"}
        ] do
      source = HookSource.read!(path, hook)
      assert source =~ ~s|from "@/js/stored_drafts.js"|
      refute source =~ ~r/localStorage\.\w+\((?!this\.historyKey)/
    end

    refute File.read!("assets/js/app.js") =~ ~s|localStorage.getItem("ontic:chips|
  end

  test "the warning waits hidden among the toasts, with Dismiss" do
    toasts = render_component(&Surfaces.toasts/1, flash: %{}) |> LazyHTML.from_fragment()
    warning = LazyHTML.query(toasts, "#toasts > #drafts-failing[hidden][phx-update=ignore]")

    assert warning
           |> LazyHTML.query("#drafts-failing-toast-text")
           |> LazyHTML.text()
           |> String.trim() ==
             "This app cannot save drafts right now. Copy unsent text, then quit and reopen it."

    assert warning |> LazyHTML.query("#drafts-failing-toast-dismiss") |> Enum.count() == 1
  end
end
