defmodule Ontic.MacosAppTest do
  use ExUnit.Case, async: true

  @moduletag :ops

  @root Path.expand("../..", __DIR__)
  @src Path.join(@root, "macos/OnticApp")
  @installer Path.join(@root, "bin/ontic-app-install")
  @darwin? :os.type() == {:unix, :darwin}

  describe "on any host" do
    test "Info.plist, menu bar, and installer keep bundle identity, keybindings, and valid shell syntax" do
      plist = File.read!(Path.join(@src, "Info.plist"))

      assert plist_string(plist, "CFBundleIdentifier") == "io.ontic.desktop"
      assert plist_string(plist, "CFBundleExecutable") == "Ontic"
      assert plist_string(plist, "CFBundleIconFile") == "Ontic"
      assert plist_string(plist, "CFBundlePackageType") == "APPL"
      assert plist =~ ~r{<key>NSAllowsLocalNetworking</key>\s*<true/>}
      refute plist =~ "LSBackgroundOnly"
      refute plist =~ "NSAllowsArbitraryLoads"

      assert {_, 0} = System.cmd("bash", ["-n", @installer], stderr_to_stdout: true)

      menus = File.read!(Path.join(@src, "MenuBuilder.swift"))
      refute menus =~ ~r/key: "k"/i
      refute menus =~ ~r/LeftArrow|RightArrow|\\u\{F702\}|\\u\{F703\}/
    end
  end

  describe "on macOS" do
    if not @darwin? do
      @describetag skip: "requires macOS swiftc"
    end

    test "Core's rules pass their Swift checks" do
      base = Ontic.TestTmp.dir!("macos-core")
      binary = Path.join(base, "core-tests")

      assert {_, 0} =
               System.cmd(
                 "/usr/bin/swiftc",
                 [
                   "-swift-version",
                   "6",
                   "-parse-as-library",
                   "-o",
                   binary,
                   Path.join(@src, "Core.swift"),
                   Path.join(@src, "Tests/CoreTests.swift")
                 ],
                 stderr_to_stdout: true
               )

      {out, code} = System.cmd(binary, [], stderr_to_stdout: true)
      assert code == 0, out
      assert out =~ "checks passed"
    end
  end

  defp plist_string(plist, key) do
    case Regex.run(~r{<key>#{key}</key>\s*<string>([^<]*)</string>}, plist) do
      [_, value] -> value
      nil -> nil
    end
  end
end
