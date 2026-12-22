defmodule OnticWeb.GlyphsTest do
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias OnticWeb.Glyphs

  @fixture "test/fixtures/icons.json"

  @tag spec: "ontic.web.shell.req.glyph_pick"
  test "replaying icon-picks.json gives the recorded shape, hue and dup for all 1,000 adds" do
    fixture = @fixture |> File.read!() |> Jason.decode!()

    {_live, adds} =
      Enum.reduce(fixture["ops"], {%{}, []}, fn
        %{"op" => "archive", "id" => id}, {live, adds} ->
          {Map.delete(live, id), adds}

        %{"op" => "add", "id" => id} = op, {live, adds} ->
          pick = Glyphs.pick(id, Map.values(live))

          assert {pick.shape, pick.hue, pick.dup} == {op["shape"], op["hue"], op["dup"]},
                 "pick for #{id}"

          {Map.put(live, id, pick), [op | adds]}
      end)

    assert length(adds) == 1000
    assert Enum.count(fixture["ops"], &(&1["op"] == "archive")) == 914
    assert Enum.count(adds, & &1["dup"]) == 24
    assert fixture["shapes"] == Enum.map(Glyphs.shapes(), & &1.id)

    assert [
             %{"id" => "chief", "shape" => 2, "hue" => 3, "dup" => false},
             %{"id" => "triage-pm", "shape" => 7, "hue" => 5, "dup" => false},
             %{"id" => "bw-3m8", "shape" => 3, "hue" => 0, "dup" => false}
             | _rest
           ] = Enum.reverse(adds)
  end

  @tag spec: "ontic.web.shell.req.glyph_drawing"
  test "an icon is one svg on a 24 unit viewBox with no text and no literal color" do
    for {shape, hue} <- [{2, 3}, {8, 0}], size <- [20, 24, 32, 40, 56] do
      html = render_component(&Glyphs.agent_icon/1, shape: shape, hue: hue, size: size)
      svgs = html |> LazyHTML.from_fragment() |> LazyHTML.query("svg")

      assert Enum.count(svgs) == 1
      assert LazyHTML.attribute(svgs, "viewBox") == ["0 0 24 24"]
      assert svgs |> LazyHTML.text() |> String.trim() == ""
      assert html =~ "size-(--o-av-#{size})"
      refute html =~ ~r/#[0-9a-fA-F]{3,8}\b|rgba?\(|oklch\(/
    end

    chief = render_component(&Glyphs.agent_icon/1, shape: 2, hue: 3, size: 20)
    assert chief =~ ~s(data-shape="cloud")
    assert chief =~ ~s|fill="var(--o-agent-4)"|
    assert chief =~ ~s|stroke="var(--o-agent-edge)"|
    assert chief =~ ~s|fill="var(--o-agent-mark)"|

    ring = render_component(&Glyphs.agent_icon/1, shape: 8, hue: 0, size: 56)
    assert ring =~ ~s(fill-rule="evenodd")
    refute ring =~ "--o-agent-mark"
  end
end
