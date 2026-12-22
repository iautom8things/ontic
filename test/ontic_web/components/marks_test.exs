defmodule OnticWeb.Components.MarksTest do
  # The identity marks (docs/design/STYLE.md, Identity marks): each state of
  # agent_mark/1, who/1, the harness marks, runs_on/1 and the profile and
  # domain tags, rendered through the shared components.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.Agents.{Agent, Icon, Presence}
  alias Ontic.Sessions.Session
  alias OnticWeb.Components.Marks

  @pick %{shape: 2, hue: 3, dup: false}

  defp doc(fun, assigns), do: fun |> render_component(assigns) |> LazyHTML.from_fragment()
  defp q(doc, selector), do: LazyHTML.query(doc, selector)
  defp text(doc), do: doc |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()

  @tag spec: "ontic.web.threads.req.harness_marks"
  test "each harness has its own mark and its own color, and app.css defines every color" do
    css = File.read!("assets/css/app.css")
    sprite = render_component(&Marks.harness_sprite/1, %{}) |> LazyHTML.from_fragment()

    marks =
      for h <- Marks.harness_keys() do
        html = render_component(&Marks.harness_mark/1, harness: h)
        svg = html |> LazyHTML.from_fragment() |> LazyHTML.query("svg")

        assert LazyHTML.attribute(svg, "viewBox") == ["0 0 24 24"]
        assert LazyHTML.attribute(svg, "fill") == ["currentColor"]
        assert LazyHTML.attribute(svg, "data-harness") == [to_string(h)]
        assert LazyHTML.attribute(LazyHTML.query(svg, "use"), "href") == ["#o-harness-#{h}"]
        assert html =~ Marks.harness_color(h)
        assert css =~ "--color-harness-#{h}: var(--o-harness-#{h});"

        name = render_component(&Marks.harness_name/1, harness: h)
        assert name =~ Ontic.Harness.label(h)
        assert name =~ ~s(data-harness="#{h}")

        path = sprite |> LazyHTML.query("symbol#o-harness-#{h} path") |> LazyHTML.attribute("d")
        assert [d] = path
        assert byte_size(d) > 20
        d
      end

    assert length(Enum.uniq(marks)) == 4

    assert Marks.harness_keys() |> Enum.map(&Marks.harness_color/1) |> Enum.uniq() |> length() ==
             4
  end

  @tag spec: ["ontic.web.shell.req.agent_marks", "ontic.web.shell.req.presence_ring"]
  test "working, waiting and stuck ring the mark in green, orange and red; idle and off draw no ring" do
    rings = %{working: "border-live", waiting: "border-turn-ink", stuck: "border-stuck"}

    for presence <- Presence.values() do
      d = doc(&Marks.agent_mark/1, mark: @pick, size: 40, presence: presence)
      assert LazyHTML.attribute(q(d, "[data-mark]"), "data-presence") == [to_string(presence)]
      ring = q(d, "[data-ring]")

      case rings[presence] do
        nil ->
          assert Enum.count(ring) == 0

        color ->
          assert LazyHTML.attribute(ring, "data-ring") == [to_string(presence)]
          assert [class] = LazyHTML.attribute(ring, "class")
          assert class =~ color
          assert class =~ "-inset-1"
      end
    end

    # A small mark draws a thinner ring, closer in; a history row passes no presence.
    small = doc(&Marks.agent_mark/1, mark: :template, size: 20, presence: :stuck)
    assert [class] = q(small, "[data-ring]") |> LazyHTML.attribute("class")
    assert class =~ "border-[1.5px]"
    assert Enum.count(q(doc(&Marks.agent_mark/1, mark: @pick), "[data-ring]")) == 0
  end

  @tag spec: ["ontic.web.shell.req.agent_marks", "ontic.web.shell.req.worker_pick"]
  test "mark_for gives a chat agent and a worker their stored picks, and a worker row without one the template tile" do
    chat = %Agent{kind: :chat, slug: "triage-pm", icon_shape: "dome", icon_hue: "navy"}
    assert Icon.mark_for(chat) == %{shape: 7, hue: 5, dup: false}
    assert Icon.mark_for(%Agent{kind: :worker_template, slug: "worker"}) == :template
    assert Icon.mark_for(%Agent{kind: :system, slug: "backfill-extractor"}) == :system
    assert Icon.mark_for(%Session{kind: :worker, ticket_ref: "bw-ev4"}) == :template

    worker = %Ontic.Workers.Worker{ticket_ref: "bw-ev4", icon_shape: "star", icon_hue: "rose"}
    assert Icon.mark_for(worker) == %{shape: 3, hue: 4, dup: false}
    assert Icon.mark_for(%Ontic.Workers.Worker{ticket_ref: "bw-ev4"}) == :template
    assert Icon.mark_for({:worker, "bw-ev4"}) == :template
    assert Icon.mark_for(nil) == :unknown
    assert Icon.mark_for(%{shape: 1, hue: 2}) == %{shape: 1, hue: 2, dup: false}
  end

  @tag spec: "ontic.web.shell.req.agent_marks"
  test "runs_on reads harness, model and effort, profile and permission, in that order, as a line or tags" do
    facts = [
      harness: :codex,
      model: "gpt-5.5-codex",
      profile: "work",
      domain: :work,
      permission: :ask
    ]

    line = doc(&Marks.runs_on/1, facts)
    assert text(line) == "Codex, GPT-5.5 Codex on work, asks you first"
    assert Enum.count(q(line, ".text-harness-codex svg[data-harness=codex]")) == 1
    assert Enum.count(q(line, "[data-profile=work][data-domain=work].text-domain-work")) == 1

    run_free = doc(&Marks.runs_on/1, Keyword.replace!(facts, :permission, :run_free))
    assert text(run_free) == "Codex, GPT-5.5 Codex on work, runs free"

    # The comma rides with the profile tag, so a wrap never leads with it.
    assert run_free |> q("span.whitespace-nowrap") |> text() == "work,"

    effort = doc(&Marks.runs_on/1, harness: :grok, model: "grok-5", effort: "high")
    assert text(effort) == "Grok, Grok 5, High"

    # The model reads as the composer's switch reads it, without the
    # harness's name again: never a raw slug like "opus".
    claude = doc(&Marks.runs_on/1, harness: :claude, model: "opus", effort: "xhigh")
    assert text(claude) == "Claude, Opus, Extra high"

    tags = doc(&Marks.runs_on/1, [{:variant, :tags} | facts])

    assert LazyHTML.attribute(q(tags, "[data-slot]"), "data-slot") ==
             ~w(harness model profile permission)

    assert tags |> q("[data-slot=permission]") |> text() == "Ask me"

    # Where a picker shows the pair, the tags leave the harness out.
    picked = doc(&Marks.runs_on/1, variant: :tags, harness: nil, model: "opus")
    assert LazyHTML.attribute(q(picked, "[data-slot]"), "data-slot") == ["model"]
    assert picked |> q("[data-slot=model]") |> text() == "Claude Opus"
  end

  @tag spec: "ontic.web.threads.req.activity_runs_on"
  test "model_word gives a row the model's one word, keeping a number the harness names it by" do
    assert Marks.model_word(:claude, "claude-opus-5-5") == "Opus"
    assert Marks.model_word(:codex, "gpt-6.3-astra") == "Astra"
    assert Marks.model_word(:antigravity, "gemini-4-neon") == "Neon"
    assert Marks.model_word(:grok, "grok-4.7") == "Grok 4.7"
  end
end
