defmodule OnticWeb.DiffComponentsTest do
  # A changed file's row (ontic.git_diff.drawer): its name first, its folder under it.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias OnticWeb.DiffComponents

  @moduletag :web_threads

  @file_row %{path: "mix.exs", old: nil, status: :modified, hold: nil, added: 17, deleted: 7}

  defp row(attrs) do
    file = Map.merge(@file_row, attrs)

    (&DiffComponents.file_row/1)
    |> render_component(file: file, index: 0, target: nil)
    |> LazyHTML.from_fragment()
  end

  # Text as it reads, with | where a line may break.
  defp shown(row, selector) do
    row
    |> LazyHTML.query(selector)
    |> LazyHTML.to_html()
    |> String.replace(~r"<wbr ?/?>", "|")
    |> LazyHTML.from_fragment()
    |> words()
  end

  defp words(html), do: html |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  defp spoken(row), do: row |> LazyHTML.query(".sr-only") |> words()

  test "the name comes first and the folder under it, each with its own break points" do
    path = "lib/ontic_web/components/thread_trust_components.ex"
    row = row(%{path: path})

    assert shown(row, "[data-file-name]") == "thread_|trust_|components.ex|"
    assert shown(row, "[data-file-dir]") == "lib/|ontic_web/|components/|"
    assert Enum.count(LazyHTML.query(row, ~s([title="#{path}"]))) == 1
    assert spoken(row) == path <> " Edited"
  end

  test "a file at the root has no folder, and a dotted name never breaks before its extension" do
    assert shown(row(%{}), "[data-file-name]") == "mix.exs|"
    assert shown(row(%{}), "[data-file-dir]") == ""
    assert shown(row(%{path: "a/web.spec.md"}), "[data-file-name]") == "web.|spec.md|"
    assert shown(row(%{path: "js/FileRow.tsx"}), "[data-file-name]") == "File|Row.tsx|"
    assert shown(row(%{path: "vendor/lib/"}), "[data-file-name]") == "lib/|"
  end

  test "a name never breaks before its extension or after the _ or dot it starts with" do
    name = &shown(row(&1), "[data-file-name]")

    assert name.(%{path: "lib/__init__.py"}) == "__init__.py|"
    assert name.(%{path: "a/my__long_.py"}) == "my__|long_.py|"
    assert name.(%{path: ".formatter.exs"}) == ".formatter.exs|"
    assert name.(%{path: ".credo.local.exs"}) == ".credo.|local.exs|"

    renamed = %{old: "lib/package_exports.py", path: "lib/__init__.py", status: :renamed}
    assert name.(renamed) == "package_|exports.py| → __init__.py|"
  end

  test "the counts stand in one group that never wraps" do
    counts = LazyHTML.query(row(%{added: 12_480, deleted: 9_731}), "[data-file-counts]")

    assert words(counts) == "+12480 -9731"
    assert [class] = LazyHTML.attribute(counts, "class")
    assert class =~ "whitespace-nowrap" and class =~ "shrink-0"
    assert Enum.empty?(LazyHTML.query(row(%{hold: :binary}), "[data-file-counts]"))
  end

  test "a rename names only what changed, old then new" do
    renamed = row(%{old: "lib/a.ex", path: "lib/b.ex", status: :renamed})
    assert shown(renamed, "[data-file-name]") == "a.ex| → b.ex|"
    assert shown(renamed, "[data-file-dir]") == "lib/|"
    assert spoken(renamed) == "lib/a.ex → lib/b.ex"

    moved = row(%{old: "a.ex", path: "lib/a.ex", status: :renamed})
    assert shown(moved, "[data-file-name]") == "a.ex|"
    assert shown(moved, "[data-file-dir]") == "./| → lib/|"
  end

  test "the status word shows unless the counts or the hold already say edited" do
    seen? = &(Enum.count(LazyHTML.query(row(&1), "[data-status]:not(.sr-only)")) == 1)

    refute seen?.(%{})
    refute seen?.(%{hold: :binary, added: nil, deleted: nil})
    assert seen?.(%{added: nil, deleted: nil})

    for status <- [:added, :deleted, :renamed, :copied, :untracked, :conflict] do
      assert seen?.(%{status: status}), "#{status} has no word"
    end
  end
end
