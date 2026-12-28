defmodule Mix.Tasks.Ontic.Tailwind.FetchTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  @moduletag :lint

  alias Mix.Tasks.Ontic.Tailwind.Fetch

  test "a file GitHub did not publish is refused and leaves nothing, and a file that is there stays" do
    dir = Ontic.TestTmp.dir!("tailwind-fetch")
    path = Path.join(dir, "tailwind-linux-x64-4.1.12")
    answer = fn conn -> Plug.Conn.send_resp(conn, 200, "something else") end

    capture_io(fn ->
      assert_raise Mix.Error, ~r/does not have the expected SHA-256/, fn ->
        Fetch.fetch(path, plug: answer)
      end
    end)

    assert File.ls!(dir) == []

    File.write!(path, "here")
    assert Fetch.fetch(path, plug: answer) == :ok
    assert File.read!(path) == "here"
  end

  test "every machine Ontic builds on has a digest of the configured version" do
    version = Application.fetch_env!(:tailwind, :version)
    missing = fn conn -> Plug.Conn.send_resp(conn, 404, "") end

    for target <- ~w(linux-arm64 linux-x64 macos-arm64 macos-x64) do
      path = Path.join(Ontic.TestTmp.dir!("tailwind-target"), "tailwind-#{target}-#{version}")

      capture_io(fn ->
        assert_raise Mix.Error, ~r/GitHub answered 404/, fn ->
          Fetch.fetch(path, plug: missing)
        end
      end)
    end
  end
end
