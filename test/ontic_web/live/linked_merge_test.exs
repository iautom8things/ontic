defmodule OnticWeb.LinkedMergeTest do
  # The people of a linked machine on /memory, and two things made one there. That machine is this
  # Ontic, so the same people stand here and over the link.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_merge"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Ontology, Repo}

  @can %{"memory" => true, "memory_things" => true}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ada = person!("Ada Marlow")
    short = person!("Ada M.")
    fact!(ada, "Keeps the tide table")
    fact!(short, "Keeps the tide table")
    fact!(short, "Moors at the north pier")
    {:ok, ada: ada, short: short}
  end

  defp person!(name) do
    {:ok, node} = Ontology.create_node(:owner, %{kind: "person", name: name, domain: :work})
    node
  end

  defp fact!(node, value) do
    attrs = %{subject_id: node.id, predicate: "note", value: value}
    {:ok, %{fact: fact}} = Ontology.assert(:owner, attrs)
    fact
  end

  defp annex!(capabilities \\ @can) do
    FleetStub.online!("annex", %{"capabilities" => capabilities}, &there/1)
    FleetStub.link!("homebox")
    # The page asks with the key it has for annex, and annex knows it as homebox's.
    FleetStub.write_key!("homebox", "key-for-annex")
  end

  defp there(conn) do
    conn
    |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
    |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 5_000)
    view
  end

  # What it asks of the machine, and what it reads after the answer.
  defp settle(view) do
    render_async(view, 5_000)
    render_async(view, 5_000)
    view
  end

  defp press(view, id) do
    view |> element(id) |> render_click()
    settle(view)
  end

  defp pick!(view, id) do
    view |> element("#merge-find") |> render_change(%{words: "Ada"})
    settle(view)
    press(view, "#merge-pick-#{id}")
  end

  defp into(node), do: Repo.reload!(node).merged_into_id

  defp text(view, id) do
    html = view |> element(id) |> render()
    html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end

  test "people read the same here and over the link, and one opens the facts about them", c do
    annex!()
    here = open(c.conn, "/memory?tab=people&q=Ada")
    there = open(c.conn, "/memory?tab=people&q=Ada&instance=annex")

    for node <- [c.ada, c.short],
        do: assert(text(here, "#person-row-#{node.id}") == text(there, "#person-row-#{node.id}"))

    assert has_element?(there, "#memory-not-listed", "Kinds on annex are not listed here.")

    press(there, "#person-row-#{c.short.id}")
    assert has_element?(there, "#memory-subject-chip", "About Ada M.")
    assert has_element?(there, "#linked-memory-rows", "Moors at the north pier")
    assert there |> element("#linked-memory-rows") |> render() =~ "Ada M."
    refute has_element?(there, "#linked-memory-rows", "Ada Marlow")
    assert has_element?(there, "#memory-merge")
  end

  test "a merge shows there what it does, happens there, and Undo takes it back", c do
    annex!()
    view = open(c.conn, "/memory?instance=annex&subject=#{c.short.id}")
    press(view, "#memory-merge")
    pick!(view, c.ada.id)
    press(view, "#merge-another")
    pick!(view, c.ada.id)

    # The older one stays unless the owner says otherwise.
    assert has_element?(view, "#merge-stays-#{c.ada.id}-input[checked]")
    assert has_element?(view, "#merge-preview", "2 facts move to Ada Marlow.")
    assert has_element?(view, "#merge-preview", "1 of them is there already")
    view |> element("#merge-stays") |> render_change(%{stays: c.short.id})
    settle(view)
    assert has_element?(view, "#merge-preview", "1 fact moves to Ada M..")
    view |> element("#merge-stays") |> render_change(%{stays: c.ada.id})
    settle(view)

    assert has_element?(view, "#merge-submit", "Merge on annex")
    view |> form("#merge-stays") |> render_submit()
    settle(view)
    refute has_element?(view, "#merge-sheet")
    assert into(c.short) == c.ada.id
    assert has_element?(view, "#memory-fact-toast", "Merged Ada M. into Ada Marlow.")
    assert has_element?(view, "#memory-subject-chip", "About Ada Marlow")
    assert has_element?(view, "#linked-memory-rows", "Moors at the north pier")

    view |> element("#memory-fact-toast button", "Undo") |> render_click()
    settle(view)
    assert into(c.short) == nil
    refute has_element?(view, "#linked-memory-rows", "Moors at the north pier")
  end

  test "an earlier merge is taken back in the sheet", c do
    annex!(Map.put(@can, "memory_kinds", true))
    {:ok, _merge} = Ontology.merge_nodes(:owner, c.ada.id, c.short.id)
    view = open(c.conn, "/memory?instance=annex&subject=#{c.ada.id}&merge=1")
    press(view, "#merge-take-back-#{c.short.id}")
    assert into(c.short) == nil
    refute has_element?(view, "#merge-sheet")
    # That machine sends its kinds too, so nothing of it is left out.
    refute has_element?(view, "#memory-not-listed")
  end

  test "a merge that would now do something else is refused, and the preview is read again", c do
    annex!()
    view = open(c.conn, "/memory?instance=annex&subject=#{c.short.id}&merge=1")
    pick!(view, c.ada.id)
    fact!(c.short, "Paints the buoys")
    view |> form("#merge-stays") |> render_submit()
    settle(view)
    assert into(c.short) == nil
    assert has_element?(view, "#merge-sheet-error", "Nothing was merged.")
    assert has_element?(view, "#merge-preview", "3 facts move to Ada Marlow.")
  end

  test "an older Ontic keeps the page it had", c do
    annex!(%{"memory" => true})
    view = open(c.conn, "/memory?instance=annex&tab=people&subject=#{c.ada.id}&merge=1")
    assert has_element?(view, "#linked-memory-rows")
    refute has_element?(view, "#memory-tabs button", "People")
    refute has_element?(view, "#memory-merge")
    refute has_element?(view, "#merge-sheet")
    line = "People and kinds on annex are not listed here."
    assert has_element?(view, "#memory-not-listed", line)
  end
end
