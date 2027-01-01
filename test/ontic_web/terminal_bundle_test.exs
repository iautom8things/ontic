defmodule OnticWeb.TerminalBundleTest do
  @moduledoc """
  xterm.js adds more than half again to the script of every page, so it stands in a bundle
  of its own that only a terminal loads.
  """
  use ExUnit.Case, async: true

  @moduletag :web_platform

  @import ~r/(?:from|import)\s*\(?\s*"(\.{1,2}\/[^"]+)"/

  test "the scripts of every page reach neither the terminal nor xterm.js" do
    for entry <- ~w(assets/js/app.js assets/js/boot.js) do
      assert [] = for(path <- reached(entry), path =~ ~r/xterm|js\/terminal\.js/, do: path)
    end

    refute File.read!("lib/ontic_web/components/layouts/root.html.heex") =~ "terminal"
  end

  test "the terminal's bundle has all of xterm.js" do
    files = reached("assets/js/terminal.js")

    for name <- ~w(xterm.mjs xterm.css addon-fit.mjs addon-web-links.mjs) do
      assert Path.expand("assets/vendor/xterm/#{name}") in files
    end

    assert "js/terminal.js" in Application.fetch_env!(:esbuild, :ontic)[:args]
  end

  defp reached(entry), do: entry |> Path.expand() |> reach([])

  defp reach(path, seen) do
    if path in seen or not File.regular?(path) do
      seen
    else
      for [_, name] <- Regex.scan(@import, File.read!(path)), reduce: [path | seen] do
        seen -> name |> Path.expand(Path.dirname(path)) |> reach(seen)
      end
    end
  end
end
