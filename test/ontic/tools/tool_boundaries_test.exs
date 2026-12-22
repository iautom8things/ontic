defmodule Ontic.Tools.ToolBoundariesTest do
  use Ontic.DataCase, async: true

  @moduletag :tools
  @behaviour Ontic.Bw

  @impl Ontic.Bw
  def run(["-C", board, "create", title, "--json"]) do
    File.write!(Path.join(board, "recorded"), title)
    {:ok, ~s({"id":"example-1"})}
  end

  @impl Ontic.Bw
  def url(_, _), do: :bare

  @tag spec: "ontic.platform.boundaries_behind_behaviours"
  @tag spec: "ontic.tools.same_tools_every_harness"
  test "tool calls dispatch through configured behaviours, schemas are harness-portable, and only boundary modules launch binaries or name port 7425" do
    for spec <- Ontic.Tools.all() do
      assert String.length(spec.description) > 20, "#{spec.name} needs a description"
      assert typed?(spec.input_schema), "#{spec.name} has an untyped or union schema"
    end

    board = Ontic.TestTmp.dir!("dispatch")
    log = Path.join(board, "cli")
    bin = Path.expand("../../support/bin", __DIR__)
    Ontic.TestEnv.put(Ontic.Bw, boards: [{board, :work}], impl: __MODULE__)
    Ontic.TestEnv.put(Ontic.Bw.CLI, env: [{"PATH", bin}, {"FAKE_BW_LOG", log}])

    assert {:ok, %{"id" => "example-1"}} =
             Ontic.Bw.create(:owner, board, %{title: "Record me"}, links: false)

    assert File.read!(Path.join(board, "recorded")) == "Record me"
    refute File.exists?(log)

    for {tool, file} <- [
          {"bw", "bw/cli"},
          {"secret-scan", "secrets/cli"},
          {"agent-usage", "usage"}
        ] do
      assert [] ==
               Ancora.SourceScan.scan(
                 dirs_or_globs: ["lib/**/*.ex"],
                 tokens: [~r/(?:System\.cmd|:exec\.run(?:_link)?|Cmd\.run)\(.*["']#{tool}["' ]/],
                 allowlist: ["lib/ontic/#{file}.ex"]
               )
    end

    assert [] ==
             Ancora.SourceScan.scan(
               dirs_or_globs: ["lib/**/*.ex"],
               tokens: [~r/\b7425\b/],
               allowlist: ~w(
                 lib/ontic/mcpd/http.ex
                 lib/ontic/harness/antigravity.ex
                 lib/ontic/harness/claude.ex
                 lib/ontic/harness/codex.ex
                 lib/ontic/harness/grok.ex
               )
             )
  end

  test "routines.propose description reflects routines_auto immediate activation and owner-approval fallback" do
    spec = Enum.find(Ontic.Tools.all(), &(&1.name == "routines.propose"))
    assert spec != nil
    assert spec.description =~ "routines_auto"
    assert spec.description =~ "activates the routine immediately"
    assert spec.description =~ "approval"
    refute spec.description =~ "Nothing runs until approved"
  end

  defp typed?(%{"type" => "array", "items" => items}), do: typed?(items)

  defp typed?(%{"type" => "object"} = schema),
    do: schema |> Map.get("properties", %{}) |> Map.values() |> Enum.all?(&typed?/1)

  defp typed?(%{"type" => type} = schema) when type in ~w(string integer boolean),
    do: not Map.has_key?(schema, "oneOf") and not Map.has_key?(schema, "anyOf")

  defp typed?(_schema), do: false
end
