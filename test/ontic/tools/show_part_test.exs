defmodule Ontic.Tools.ShowPartTest do
  use Ontic.DataCase, async: true

  @moduletag :tools

  alias Ontic.{Tools, ToolsHelpers}
  alias OnticWeb.ThreadCost

  setup do
    s = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(s.pm)
    %{ctx: ToolsHelpers.ctx(session)}
  end

  @tag spec: "ontic.tools.show_part"
  test "valid charts return part refs, truncation counts, and resolve file path fingerprints", %{
    ctx: ctx
  } do
    for mark <- ["bar", "line"] do
      input = ThreadCost.chart(mark, ThreadCost.points(4, 3), true)

      assert {:ok, %{shown: shown, part_ref: "p-" <> _ = ref, source: nil, link: link}} =
               Tools.call(ctx, "thread_show_part", input)

      assert OnticWeb.PageLinks.href(link) == "/artifacts?item=" <> ref

      assert shown ==
               "Shown to Owner as #{ref}: a chart, 3 series, 12 points. Do not describe what it shows."
    end

    rows = ThreadCost.points(1001)

    assert {:ok, %{shown: bar}} =
             Tools.call(ctx, "thread_show_part", ThreadCost.chart("bar", rows))

    assert bar =~ "Chart shows the first 12 of 1001 bars."
    assert bar =~ "Table shows the first 20 of 1001 rows."

    folder = Ontic.TestTmp.dir!("chart-path")
    file = Path.join(folder, "points.json")
    bytes = Jason.encode!(ThreadCost.points(2))
    File.write!(file, bytes)
    input = ThreadCost.chart("bar", []) |> put_in(["spec", "data"], %{"path" => "points.json"})

    assert {:ok, %{source: %{path: ^file, sha256: sha}, points: [_, _]} = chart} =
             Ontic.Parts.validate(input, workdir: folder)

    assert sha == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    assert Ontic.Parts.height(chart) > 0
  end

  @tag spec: "ontic.tools.show_part"
  test "bad charts and secret paths give structured errors through the registry and MCP text", %{
    ctx: ctx
  } do
    input = ThreadCost.chart("bar", ThreadCost.points(2))
    dir = Ontic.TestTmp.dir!("chart-refs")
    secret = Path.join(dir, "credentials.json")
    File.write!(secret, "[]")
    via_link = Path.join(dir, "sample.json")
    File.ln_s!(secret, via_link)

    cases = [
      {put_in(input, ["spec", "extra"], 1), "unknown_field", "/spec/extra"},
      {put_in(input, ["spec", "data"], %{"values" => [%{"Turn" => 1, "Tokens" => "2"}]}),
       "wrong_type", "/spec/data/0/Tokens"},
      {ThreadCost.chart("line", ThreadCost.points(2, 5), true), "too_many_series",
       "/spec/encoding/color"},
      {put_in(input, ["spec", "data"], %{"path" => Path.join(dir, "missing.json")}),
       "unreadable_path", "/spec/data/path"},
      {put_in(input, ["spec", "data"], %{"path" => via_link}), "secret_path", "/spec/data/path"},
      {put_in(input, ["spec", "mark"], "area"), "unsupported_value", "/spec/mark"},
      {put_in(input, ["spec", "title"], String.duplicate("x", 64_000)), "too_large", "/spec"},
      {Map.put(input, "kind", "card"), "unsupported_kind", "/kind"}
    ]

    for {args, code, path} <- cases do
      assert {:error, %{code: ^code, path: ^path, message: message} = error} =
               Tools.call(ctx, "thread.show_part", args)

      assert %{"code" => ^code, "path" => ^path, "message" => ^message} =
               error |> Tools.wire_text() |> Jason.decode!()
    end
  end
end
