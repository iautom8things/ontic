defmodule Ontic.Artifacts.VersionsTest do
  # What is one artifact made again, and what a page an agent wrote for itself
  # (ontic.artifacts.versions, ontic.artifacts.scratch).
  use ExUnit.Case, async: true

  @moduletag :context

  alias Ontic.Artifacts.Versions

  # Items made a minute apart, in order, each by its id.
  defp fold(items) do
    items =
      for {{id, facts}, i} <- Enum.with_index(items) do
        at = DateTime.add(~U[2026-12-28 10:00:00.000000Z], i, :minute)

        Map.merge(
          %{
            id: id,
            name: id,
            domain: :work,
            conversation: :a,
            provider: "widget",
            born: at,
            at: at
          },
          facts
        )
      end

    folded = Versions.fold(items)
    {Enum.sort(folded.hidden), folded.versions |> Map.values() |> Enum.uniq() |> Enum.sort()}
  end

  @tag spec: "ontic.artifacts.scratch"
  test "a page in a temporary, scratch or fixture folder is scratch until it is shown or linked" do
    page = &%{provider: "file", content_type: "html", path: &1}

    for path <- ~w(/tmp/shot/dark.html /private/tmp/a.html /var/folders/x/T/p0.html
                   /srv/dev/app-tmp/walk/sheet.html /srv/dev/.eval-tmp/a.html
                   /home/me/scratch/form.html /srv/app/test/fixtures/golden/row.html),
        do: assert(Versions.scratch?(page.(path)), path)

    for path <- ~w(/srv/app/docs/report.html /srv/app/priv/plans/tmp.html
                   /srv/templates/a.html /srv/contemporary/a.html /srv/app/test/report.html),
        do: refute(Versions.scratch?(page.(path)), path)

    refute Versions.scratch?(Map.put(page.("/tmp/a.html"), :linked, true))
    refute Versions.scratch?(%{page.("/tmp/a.html") | provider: "widget"})
    refute Versions.scratch?(%{page.("/tmp/a.html") | provider: "exoterm"})
  end

  @tag spec: "ontic.artifacts.versions"
  test "a corrected title is the next version, and the newest stands for them" do
    assert fold([
             {"one", %{title: "The review"}},
             {"other", %{title: "The plan"}},
             {"two", %{title: "The review (corrected)"}},
             {"three", %{title: "The Review (totals corrected)"}}
           ]) == {["one", "two"], [["three", "two", "one"]]}
  end

  @tag spec: "ontic.artifacts.versions"
  test "a numbered file beside the first is its next version, whatever the titles" do
    path = &%{path: "/srv/shared/" <> &1}

    assert fold([
             {"one", Map.put(path.("rings.html"), :title, "Rings")},
             {"two", Map.put(path.("rings-v2.html"), :title, "Rings with states")},
             {"three", path.("rings-v3.html")},
             {"elsewhere", %{path: "/srv/other/rings-v2.html"}},
             {"note", path.("rings-v2.md")},
             {"part", path.("rings-2.html")}
           ]) == {["one", "two"], [["three", "two", "one"]]}
  end

  @tag spec: "ontic.artifacts.versions"
  test "one title alone joins nothing, nor does another conversation or domain" do
    assert fold([
             {"a", %{title: "Report"}},
             {"b", %{title: "Report"}},
             {"c", %{title: "Report (corrected)", conversation: :b}},
             {"d", %{title: "Report (corrected)", domain: :personal}},
             {"e", %{title: "Report (corrected)", conversation: nil}},
             {"f", %{title: "Report (dark)"}}
           ]) == {[], []}

    # A correction is of the last one with its title.
    assert fold([
             {"a", %{title: "Report"}},
             {"b", %{title: "Report"}},
             {"c", %{title: "Report (final)"}}
           ]) == {["b"], [["c", "b"]]}
  end

  @tag spec: "ontic.artifacts.versions"
  test "the same bytes and a published page's own file fold away and count as no version" do
    bytes = %{sha256: "aa"}
    assert fold([{"a", bytes}, {"b", Map.put(bytes, :title, "Again")}]) == {["a"], []}

    # Costs and Sales, drawn from one data file, and one of them corrected.
    chart = &Map.merge(bytes, %{provider: "chart", title: &1})

    assert fold([
             {"costs", chart.("Costs")},
             {"sales", chart.("Sales")},
             {"again", chart.("Sales (corrected)")}
           ]) == {["sales"], [["again", "sales"]]}

    file = &%{provider: "file", path: &1}

    published = %{
      provider: "exoterm",
      url: "https://exoterm.dev/artifacts/1",
      title: "report.html"
    }

    assert fold([{"file", file.("/srv/a/report.html")}, {"page", published}]) == {["file"], []}

    # Once an update names its file, they are still one.
    named = Map.merge(published, %{title: "Week two", version: 2, path: "/srv/a/report.html"})
    assert fold([{"file", file.("/srv/a/report.html")}, {"page", named}]) == {["file"], []}

    # Only the command line leaves a page with the file's name and nothing else, and a file
    # written after it is another one.
    for page <- [
          %{provider: "codex_site", url: "https://x.example", title: "report.html"},
          Map.put(published, :version, 1),
          %{published | title: "Report"}
        ] do
      assert fold([{"file", file.("/srv/a/report.html")}, {"page", page}]) == {[], []}
    end

    assert fold([{"page", published}, {"file", file.("/srv/b/report.html")}]) == {[], []}

    # Which of two files it came from is unknown.
    assert fold([
             {"file", file.("/srv/a/report.html")},
             {"twin", file.("/srv/b/report.html")},
             {"page", published}
           ]) == {[], []}
  end

  @tag spec: "ontic.artifacts.versions"
  test "the candidates hold everything that can fold, whichever a reader may not see" do
    item = &%{id: &1, name: &1, domain: :work, conversation: :a, provider: "widget", title: &2}

    items = [
      item.("a", "Plan"),
      item.("b", "Plan"),
      item.("c", "Plan (corrected)"),
      item.("d", "Map")
    ]

    assert items |> Versions.candidates() |> Enum.map(& &1.id) == ~w(a b c)

    assert Versions.candidates([item.("a", "Plan"), %{item.("b", "Plan") | conversation: :b}]) ==
             []
  end

  @tag spec: "ontic.artifacts.versions"
  test "a later plain file never stands for a published page" do
    assert fold([
             {"page", %{provider: "exoterm", path: "/srv/a/plan.html", url: "https://x.dev/1"}},
             {"file", %{provider: "file", path: "/srv/a/plan-v2.html"}}
           ]) == {["file"], [["page", "file"]]}
  end
end
