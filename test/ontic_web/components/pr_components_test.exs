defmodule OnticWeb.Components.PrComponentsTest do
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.PrWatcher.Watch
  alias OnticWeb.Components.PrComponents
  alias OnticWeb.PrWatchView

  test "both review diagrams distinguish a required review from requested changes and approval" do
    for {review, kind, label, color, glyph} <- [
          {:review_required, "quiet", "Review required", "graphite", "polygon"},
          {:changes_requested, "turn", "Changes requested", "turn-ink", "polygon"},
          {:approved, "live", "Approved", "live-ink", "path"}
        ] do
      group =
        PrWatchView.single_watch(%Watch{
          id: "watch",
          repo_slug: "fern/trails",
          pr_number: 41,
          target_kind: :agent,
          target_ref: "fern",
          checks_state: :success,
          last_succeeded_at: DateTime.utc_now(),
          review_state: review,
          mergeable: :mergeable,
          details: %{"merge_state" => "clean", "is_draft" => false}
        })

      assert group.lamp.kind == kind
      mini = render_component(&PrComponents.mini_flow_svg/1, mini: PrWatchView.mini_flow(group))
      pipeline = render_component(&PrComponents.pr_pipeline/1, id: "pipeline", group: group)
      doc = LazyHTML.from_fragment(mini <> pipeline)

      for gate <- ["[data-flow-gate=review]", "[data-pipeline-gate=review]"] do
        assert LazyHTML.attribute(LazyHTML.query(doc, "#{gate} #{glyph}"), "stroke") == [
                 "var(--o-#{color})"
               ]
      end

      assert LazyHTML.text(LazyHTML.query(doc, "[data-pipeline-gate=review] .text-#{color}")) =~
               label
    end
  end
end
