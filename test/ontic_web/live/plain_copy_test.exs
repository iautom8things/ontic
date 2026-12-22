defmodule OnticWeb.PlainCopyTest do
  # Plain copy, part 1 (ontic.web.shell.req.plain_copy): a page title stands
  # alone, and the look's History says what happened in their words.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.Look
  alias Ontic.Look.Cache

  setup :register_and_log_in_owner

  setup do
    # The cache is global; put back the committed look once the sandbox is gone.
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.unboxed_run(Ontic.Repo, &Cache.refresh/0) end)
    :ok
  end

  @tag spec: ["ontic.web.shell.req.plain_copy", "ontic.look.req.look_page"]
  test "page titles stand alone without explainers, and Look history uses plain copy", %{
    conn: conn
  } do
    for path <- ["/look", "/projects", "/sessions", "/workers", "/agents", "/agents/new"] do
      {:ok, view, _html} = live(conn, path)

      assert has_element?(view, "#page-head h1"), path
      refute has_element?(view, "#page-head h1 + p"), path

      if path in ["/agents", "/agents/new"] do
        refute view |> element("#page-head") |> render() =~ ~r/definition|version/i
      end
    end

    {:ok, view, _html} = live(conn, ~p"/look")
    v1 = view |> element("#version-1") |> render()

    assert v1 =~ "Starting look"
    refute v1 =~ ~r/seed/i
    refute v1 =~ "tokens.json"
    refute v1 =~ "From "

    {:ok, _} =
      Look.set(:owner, [%{token: "kind-note", light: "oklch(0.56 0.09 348)"}], "Warmer note", 1)

    {:ok, %{version: v3}} =
      Look.set(
        :owner,
        [%{token: "kind-person", light: "oklch(0.56 0.12 303)"}],
        "Cooler person",
        2
      )

    {:ok, _} = Look.undo(v3.n, Look.version())
    {:ok, _} = Look.restore(1, Look.version())

    {:ok, view, _html} = live(conn, ~p"/look")

    assert has_element?(view, "#version-4-what", "Undid v3")
    refute has_element?(view, "#version-4-what", "Cooler person")
    assert has_element?(view, "#version-5-what", "Restored the starting look")
    assert has_element?(view, "#undo-5", "Undo v5")
    assert Look.get_version(4).what == "Undid v3"
    assert Look.get_version(5).what == "Restored the starting look"
  end
end
