defmodule OnticWeb.LinkedMemoryTest do
  # /memory with a linked machine picked: its facts, and the taps that go there.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_memory"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Ontology}

  @id "0197a000-0000-7000-8000-00000000000a"
  @seen "2026-12-30T09:00:00.000001Z"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    :ok
  end

  defp row(attrs \\ %{}) do
    Map.merge(
      %{
        "id" => @id,
        "ref" => "f-annex1",
        "statement" => "Harbor gate opens at six",
        "value" => "six",
        "kind" => "note",
        "project" => "Harbor",
        "domain" => "work",
        "status" => "current",
        "review" => "unreviewed",
        "inserted_at" => @seen,
        "predicate" => "opens_at",
        "acts" => ["confirm", "correct", "retire"],
        "seen" => @seen
      },
      attrs
    )
  end

  # Answers each read with the rows, and gives each request to the test.
  defp annex!(rows, tap \\ {200, %{"change" => "c-1"}}, can \\ %{}) do
    test = self()

    FleetStub.online!("annex", %{"capabilities" => Map.put(can, "memory", true)}, fn
      %{method: "GET", request_path: "/peer/v1/operator/memory"} = conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        send(test, {:asked, conn.query_params})
        Req.Test.json(conn, %{"rows" => rows, "next" => nil})

      %{method: "POST", request_path: "/peer/v1/operator/memory"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:tapped, Jason.decode!(body)})
        {status, json} = tap
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)
    end)
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp press(view, id) do
    view |> element(id) |> render_click()
    render_async(view)
  end

  # After a tap the page reads the list again, and takes no other tap until it has it.
  defp read_again(view) do
    assert_receive {:asked, _params}
    render_async(view)
  end

  test "the machine is picked at the top, and the filters go to it", %{conn: conn} do
    annex!([row()])
    view = open(conn, "/memory")
    refute has_element?(view, "#linked-memory")
    view |> element("#memory-machine button", "annex") |> render_click()
    assert_patch(view, "/memory?instance=annex")
    render_async(view)
    assert has_element?(view, "#linked-memory-rows", "Harbor gate opens at six")

    assert has_element?(
             view,
             "#memory-not-listed",
             "People and kinds on annex are not listed here."
           )

    refute has_element?(view, "#memory-add-fact")
    assert_receive {:asked, asked}
    assert asked == %{"tab" => "facts"}

    view
    |> form("#memory-filters", filters: %{q: "gate", review: "needs_review"})
    |> render_change()

    render_async(view)
    assert_receive {:asked, %{"q" => "gate", "review" => "needs_review"}}
    view |> element("#memory-tabs button", "Decisions") |> render_click()
    render_async(view)
    assert_receive {:asked, %{"tab" => "decisions", "q" => "gate"}}

    # People stand on their own machine, so an address with both shows the facts.
    view = open(conn, "/memory?instance=annex&tab=people")
    assert has_element?(view, "#linked-memory-rows")
  end

  test "a row opens with its taps, each goes there with the version it saw", %{conn: conn} do
    annex!([row()])
    view = open(conn, "/memory?instance=annex")
    assert_receive {:asked, _first}
    press(view, "#linked-memory-rows button")
    press(view, "#linked-fact-confirm")
    assert_receive {:tapped, %{"id" => @id, "ask" => "confirm", "seen" => @seen}}
    read_again(view)
    assert has_element?(view, "#linked-memory-said", "Confirmed on annex.")
    press(view, "#linked-memory-undo")
    assert_receive {:tapped, %{"id" => @id, "ask" => "undo", "change" => "c-1"}}
    read_again(view)
    assert has_element?(view, "#linked-memory-said", "Undone on annex.")
    refute has_element?(view, "#linked-memory-undo")

    press(view, "#linked-memory-rows button")
    press(view, "#linked-fact-correct")
    assert has_element?(view, "#linked-correct-value[value=six]")
    view |> form("#linked-correct", linked: %{value: "seven"}) |> render_submit()
    render_async(view)
    assert_receive {:tapped, %{"ask" => "correct", "value" => "seven", "seen" => @seen}}
    read_again(view)

    press(view, "#linked-memory-rows button")
    press(view, "#linked-fact-retire")
    assert_receive {:tapped, %{"ask" => "retire", "seen" => @seen}}
    assert has_element?(view, "#linked-memory-said", "Retracted on annex.")
  end

  test "Undo goes out while the list is still read, once", %{conn: conn} do
    test = self()
    held = :counters.new(1, [])

    FleetStub.online!("annex", %{"capabilities" => %{"memory" => true}}, fn
      %{method: "GET", request_path: "/peer/v1/operator/memory"} = conn ->
        :counters.add(held, 1, 1)
        n = :counters.get(held, 1)
        send(test, {:asked, n, self()})
        # The read after Confirm.
        if n == 2, do: receive(do: (:go -> :ok))
        Req.Test.json(conn, %{"rows" => [row()], "next" => nil})

      %{method: "POST", request_path: "/peer/v1/operator/memory"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        tapped = Jason.decode!(body)
        send(test, {:tapped, tapped, self()})
        if tapped["ask"] == "undo", do: receive(do: (:go -> :ok))
        Req.Test.json(conn, %{"change" => "c-1"})
    end)

    view = open(conn, "/memory?instance=annex")
    press(view, "#linked-memory-rows button")
    view |> element("#linked-fact-confirm") |> render_click()
    assert_receive {:asked, 2, reading}
    view |> element("#linked-memory-undo") |> render_click()
    assert_receive {:tapped, %{"ask" => "undo", "change" => "c-1"}, undoing}

    # The list comes while the Undo is on its way, and the rows take no tap until it is done.
    send(reading, :go)
    view |> element("#linked-memory-rows button") |> render_click()
    assert has_element?(view, "#linked-fact-confirm[disabled]")

    send(undoing, :go)
    assert_receive {:asked, 3, _reading}
    render_async(view)
    assert has_element?(view, "#linked-memory-said", "Undone on annex.")
    refute_received {:tapped, %{"ask" => "undo"}, _pid}
  end

  test "an open row merges its thing with another where that machine takes it", %{conn: conn} do
    ok = {200, %{"change" => "c-1"}}
    annex!([row(%{"subject" => @id})], ok, %{"memory_things" => true})
    view = open(conn, "/memory?instance=annex")
    press(view, "#linked-memory-rows button")
    to = "/memory?instance=annex&subject=#{@id}&merge=1"
    assert has_element?(view, "#linked-fact-merge[href='#{to}']", "Merge with another")
  end

  test "a refusal is said in its words, and the list is read again", %{conn: conn} do
    why = "That fact changed since. Look at it again."
    annex!([row()], {422, %{"error" => why}})
    view = open(conn, "/memory?instance=annex")
    assert_receive {:asked, _first}
    press(view, "#linked-memory-rows button")
    press(view, "#linked-fact-retire")
    assert has_element?(view, "#linked-memory-said", why)
    refute has_element?(view, "#linked-memory-undo")
    assert_receive {:asked, _again}
  end

  test "a fact that this machine has too opens here, and a hidden domain draws nothing", %{
    conn: conn
  } do
    {:ok, node} = Ontology.create_node(:owner, %{kind: "note", name: "Gate", domain: :work})

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{subject_id: node.id, predicate: "note", value: "Open"})

    other = row(%{"domain" => "garden", "statement" => "Of no domain here"})
    annex!([row(%{"id" => fact.id, "statement" => "Gate note: Open"}), other])
    view = open(conn, "/memory?instance=annex")
    assert has_element?(view, "#fact-row-#{fact.ref}", "Also on this machine")
    refute has_element?(view, "#linked-memory-rows button")
    refute render(view) =~ "Of no domain here"
    view |> element("#fact-row-#{fact.ref}") |> render_click()
    render_async(view)
    assert has_element?(view, "#fact-panel", "Open")
    refute has_element?(view, "#linked-memory")
  end

  test "an older Ontic and one out of reach say so", %{conn: conn} do
    FleetStub.peer!("annex", %{status: :online, snapshot: %{"capabilities" => %{}}})
    FleetStub.older!("annex")
    FleetStub.peer!("birch", %{status: :offline, snapshot: %{}})

    older =
      "annex runs an older Ontic, so its facts are not shown. Update it there."

    assert conn |> open("/memory?instance=annex") |> has_element?("#linked-memory-away", older)
    away = "birch is out of reach, so its facts are not shown."
    assert conn |> open("/memory?instance=birch") |> has_element?("#linked-memory-away", away)
    # A name that is no linked machine shows this one.
    refute conn |> open("/memory?instance=cedar") |> has_element?("#linked-memory")
  end
end
