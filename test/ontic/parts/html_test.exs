defmodule Ontic.Parts.HtmlTest do
  use Ontic.DataCase, async: true

  @moduletag :tools

  alias Ontic.{Parts, Tools, ToolsHelpers}
  alias Ontic.Parts.{Html, SnapStub, Source}

  @csp "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; " <>
         "img-src data: blob:; font-src data:; media-src data: blob:; connect-src 'none'; " <>
         "frame-src 'none'; worker-src 'none'; object-src 'none'; manifest-src 'none'; " <>
         "form-action 'none'; base-uri 'none'"

  setup do
    s = ToolsHelpers.seed!()
    %{ctx: ToolsHelpers.ctx(ToolsHelpers.session!(s.pm))}
  end

  defp widget(spec \\ %{}, top \\ %{}) do
    Map.merge(
      %{
        "kind" => "html",
        "spec" => Map.merge(%{"title" => "Pricing", "html" => "<p>Hi</p>"}, spec)
      },
      top
    )
  end

  defp pop_html(input, path),
    do: update_in(input, ["spec"], &(&1 |> Map.delete("html") |> Map.put("path", path)))

  @tag spec: "ontic.tools.show_part_html"
  test "refuses what it cannot show safely, with code, path and message", %{ctx: ctx} do
    dir = Ontic.TestTmp.dir!("widget-refusals")
    aws = Path.join(dir, ".aws")
    File.mkdir_p!(aws)
    File.write!(Path.join(aws, "page.html"), "<p>secret</p>")
    File.ln_s!(Path.join(aws, "page.html"), Path.join(dir, "linked.html"))
    File.write!(Path.join(dir, "notes.txt"), "<p>x</p>")
    File.write!(Path.join(dir, "big.html"), String.duplicate("a", 8 * 1024 * 1024 + 1))
    File.write!(Path.join(dir, "latin1.html"), <<0xFF, 0xFE, 0x41>>)

    cases = [
      {widget(%{"html" => String.duplicate("a", 8 * 1024 * 1024 + 1)}), "too_large",
       "/spec/html"},
      {widget(%{"html" => "<p>a\0b</p>"}), "invalid_html", "/spec/html"},
      {widget(%{"html" => <<0xFF, 0xFE>>}), "invalid_html", "/spec/html"},
      {pop_html(widget(), Path.join(aws, "page.html")), "secret_path", "/spec/path"},
      {pop_html(widget(), Path.join(dir, "linked.html")), "secret_path", "/spec/path"},
      {pop_html(widget(), Path.join(dir, "notes.txt")), "invalid_path", "/spec/path"},
      {pop_html(widget(), Path.join(dir, "big.html")), "too_large", "/spec/path"},
      {pop_html(widget(), Path.join(dir, "latin1.html")), "invalid_html", "/spec/path"},
      {widget(%{"extra" => 1}), "unknown_field", "/spec/extra"},
      {widget(%{}, %{"extra" => 1}), "unknown_field", "/extra"},
      {widget(%{"height" => 4000}), "wrong_type", "/spec/height"},
      {widget(%{}, %{"themes" => ["sepia"]}), "unsupported_value", "/themes"},
      {widget(%{"path" => "x.html"}), "invalid_html", "/spec"}
    ]

    guard = [exts: [".html"], kind: "an .html file", max: 64, field: "/f", too_large: "Too big."]
    linked = Path.join(dir, "linked.html")
    assert {:error, %{code: "secret_path", path: "/f"}} = Source.read(linked, [], guard)

    assert {:error, %{code: "too_large", message: "Too big."}} =
             Source.read(Path.join(dir, "big.html"), [], guard)

    for {args, code, path} <- cases do
      assert {:error, %{code: ^code, path: ^path, message: message}} =
               Tools.call(ctx, "thread.show_part", args),
             "#{code} at #{path}"

      assert is_binary(message)
    end
  end

  @tag spec: "ontic.tools.show_part_html"
  @tag spec: "ontic.web.threads.req.widget_comments"
  test "the document puts the byte-exact CSP first, the bridge and safe tokens before body, and agent head in body" do
    agent =
      ~s(<html><head><meta http-equiv="Content-Security-Policy" content="default-src *"></head>) <>
        ~s|<body><script>fetch("https://example.com")</script></body></html>|

    {:ok, part} = Parts.validate(widget(%{"html" => agent}))
    doc = Html.document(part)
    assert Html.csp() == @csp

    assert String.starts_with?(
             doc,
             ~s(<!doctype html><html><head><meta charset="utf-8">) <>
               ~s(<meta http-equiv="Content-Security-Policy" content="#{@csp}">)
           )

    [head, body] = String.split(doc, "</head><body>", parts: 2)
    assert head =~ "ontic:hello"
    assert head =~ "delete window.RTCPeerConnection;"
    assert head =~ "function picker("
    assert head =~ "function keyOf("
    refute head =~ "export function"
    assert head =~ ~s(<style id="ontic-safe">) <> Ontic.Look.CSS.safe_block() <> "</style>"
    assert head =~ "outline:2px solid var(--o-safe-ink)"
    refute head =~ "Highlight"
    assert body =~ ~s(content="default-src *")
    refute head =~ "default-src *"
    refute head =~ ~s(id="ontic-look")

    assert Html.document(part, theme: "dark", snap: true) =~
             ~s(<html data-theme="dark" style="color-scheme:dark" data-ontic-snap><head>)
  end

  @tag spec: "ontic.tools.show_part_html"
  test "a draft shows nothing and screenshots ride back for the agent alone", %{ctx: ctx} do
    Ontic.TestEnv.put(:part_snap, SnapStub)

    assert {:ok, result} = Tools.call(ctx, "thread.show_part", widget(%{}, %{"draft" => true}))
    refute Map.has_key?(result, :part_ref)
    assert result.shown =~ "Draft only"
    assert [%{width: 768, theme: "light"}, %{width: 390, theme: "dark"}] = result.screenshots
    assert Enum.all?(result.screenshots, &(Base.decode64!(&1.png) == SnapStub.png()))
    assert result.shown =~ "Screenshots attached: 768 px light, 390 px dark."

    assert {:ok, %{part_ref: "p-" <> _, screenshots: [%{width: 390, theme: "light"}]}} =
             Tools.call(
               ctx,
               "thread.show_part",
               widget(%{}, %{
                 "screenshot" => true,
                 "viewports" => ["phone"],
                 "themes" => ["light"]
               })
             )

    assert {:ok, shown} = Tools.call(ctx, "thread.show_part", widget())
    refute Map.has_key?(shown, :screenshots)
  end

  @tag spec: "ontic.tools.part_snap"
  test "a capture with no browser says so, and the widget still shows", %{ctx: ctx} do
    Ontic.TestEnv.put(:snap_browser, Path.join(Ontic.TestTmp.dir!("no-browser"), "missing"))

    assert {:error, :no_browser} =
             Ontic.Parts.Snap.capture("<p>x</p>", width: 768)

    assert {:ok, %{part_ref: "p-" <> _, shown: shown} = result} =
             Tools.call(ctx, "thread.show_part", widget(%{}, %{"screenshot" => true}))

    refute Map.has_key?(result, :screenshots)
    assert shown =~ "Could not take the 768 px light screenshot: no headless Chromium"
  end
end
