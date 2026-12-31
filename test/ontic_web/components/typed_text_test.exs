defmodule OnticWeb.TypedTextTest do
  use ExUnit.Case, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.typed_text_stays"

  @node System.find_executable("node")

  @tag skip: is_nil(@node) && "needs node"
  test "typed text goes back into a form that comes after a reconnect" do
    {out, status} =
      System.cmd(@node, ["--test", "test/browser/typed_text.mjs"], stderr_to_stdout: true)

    assert status == 0, out
  end

  test "a drop, each patch and a reload for new assets ask for it" do
    app = File.read!("assets/js/app.js")
    assert app =~ ~r/disconnected\(\) \{\s+connectionLost\(\)/
    assert app =~ ~r/reconnected\(\) \{\s+connectionBack\(\)/
    assert app =~ ~r/onPatchEnd\(\) \{ setTimeout\(putBack\) \}/

    assert app =~
             ~r/canReloadCleanly = \(\) => \{\s+if \(leaveGuard\?\.dirty\(\) \|\| typedTextOpen\(\)\) return false/
  end
end
