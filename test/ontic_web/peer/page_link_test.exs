defmodule OnticWeb.Peer.PageLinkTest do
  use ExUnit.Case, async: true

  alias OnticWeb.Peer.PageLink

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.setup_page_there"

  @node System.find_executable("node")

  test "a pass counts for its link and its time" do
    now = System.system_time(:second)
    assert PageLink.valid?(%{"page_link" => "annex", "page_until" => now + 60}, "annex")
    refute PageLink.valid?(%{"page_link" => "annex", "page_until" => now + 60}, "attic")
    refute PageLink.valid?(%{"page_link" => "annex", "page_until" => now - 1}, "annex")
    refute PageLink.valid?(%{}, "annex")

    # One that ran out can still be given more time by its own link.
    assert PageLink.of?(%{"page_link" => "annex", "page_until" => now - 1}, "annex")
    refute PageLink.of?(%{"page_link" => "annex", "page_until" => now + 60}, "attic")
  end

  @tag skip: is_nil(@node) && "needs node"
  test "a question kept in the browser never goes to the machine whose page is in the frame" do
    {out, status} =
      System.cmd(@node, ["--test", "test/browser/connect_params.mjs"], stderr_to_stdout: true)

    assert status == 0, out
  end
end
