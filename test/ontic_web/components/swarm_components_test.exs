defmodule OnticWeb.SwarmComponentsTest do
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias OnticWeb.{ShellComponents, SwarmComponents}

  defp member(handle, presence) do
    %{
      handle: handle,
      title: "Work of " <> handle,
      path: "/chat/" <> handle,
      harness: :claude,
      machine: nil,
      presence: presence
    }
  end

  defp swarm(members, fields \\ %{}) do
    Map.merge(
      %{
        id: "s1",
        goal: "prices in francs",
        status: :running,
        members: members,
        newest: nil,
        home: nil
      },
      fields
    )
  end

  defp card(swarm, opts \\ []),
    do:
      render_component(&SwarmComponents.card/1, [swarm: swarm, href: "/?swarm=s1"] ++ opts)
      |> LazyHTML.from_fragment()

  defp text(html, selector), do: html |> LazyHTML.query(selector) |> LazyHTML.text()

  @tag spec: "ontic.web.threads.req.swarm_card"
  test "the card shows the five most urgent members, then how many more" do
    idle = for n <- 1..6, do: member("idle#{n}", :idle)
    swarm = swarm(idle ++ [member("rates", :working), member("tax", :waiting)])

    html = card(swarm)
    rows = html |> LazyHTML.query("li") |> Enum.map(&LazyHTML.text/1)
    assert length(rows) == 5
    assert [first, second | _idle] = rows
    assert first =~ "@tax" and first =~ "Waiting on you"
    assert second =~ "@rates"
    assert text(html, "#swarm-s1-more") =~ "3 more"
    assert text(html, "header") =~ "Waiting on you"

    html = card(swarm, all?: true)
    assert html |> LazyHTML.query("li") |> Enum.count() == 8
    assert text(html, "#swarm-s1-more") == ""
  end

  @tag spec: "ontic.web.threads.req.swarm_card"
  test "the card says the newest post and that it ended" do
    html =
      card(
        swarm([member("import", :working)], %{
          newest: %{from: "import", text: "Rates arrive at six."}
        })
      )

    assert text(html, "#swarm-s1-newest") =~ "@import"
    assert text(html, "#swarm-s1-newest") =~ "Rates arrive at six."

    assert text(card(swarm([member("tax", :off)], %{status: :stopped})), "header") =~ "Stopped"
  end

  @tag spec: "ontic.web.threads.req.swarm_card"
  test "Activity counts who does what" do
    members = [member("a", :working), member("b", :working), member("c", :waiting)]

    html =
      render_component(&SwarmComponents.activity/1,
        swarms: [Map.put(swarm(members), :href, "/?swarm=s1")]
      )

    assert html =~ "Prices in francs"
    assert html =~ "2 working, 1 waiting on you"
  end

  @tag spec: "ontic.web.shell.req.swarm_rows"
  test "a member's row has its handle before its name" do
    assert ShellComponents.row_name(%{label: "Daily rates", handle: "rates"}) ==
             "@rates Daily rates"

    assert ShellComponents.row_name(%{label: "Daily rates", handle: nil}) == "Daily rates"
    assert ShellComponents.row_name(%{label: "Daily rates"}) == "Daily rates"
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  test "Artifacts lists each member's files, and says when it could not read them" do
    board =
      &%{
        id: "s1",
        tab: "artifacts",
        posts: [],
        earlier?: false,
        found: &1,
        opened: %{},
        say: nil,
        asks: nil,
        refused: nil
      }

    draw = fn found ->
      render_component(&SwarmComponents.board/1,
        swarm: swarm([]),
        board: board.(found),
        close: "/"
      )
      |> LazyHTML.from_fragment()
    end

    file = %{path: "lib/rates.ex", old: nil, status: :modified, added: 3, deleted: 1, hold: nil}
    change = %{handle: "rates", branch: "feat/daily-rates", files: [file]}
    html = draw.(%{changes: [change], unread: [], images: []})
    assert text(html, "#swarm-changes-rates") =~ "feat/daily-rates"
    assert text(html, "#swarm-changes-rates") =~ "lib/rates.ex"
    assert text(html, "#swarm-changes-rates") =~ "+3"

    html = draw.(%{changes: [], unread: [%{handle: "api", unread: "cedar"}], images: []})
    assert text(html, "#swarm-unread-api") =~ "cedar does not answer now"
    assert text(html, "#swarm-artifacts-none") == ""

    html = draw.(OnticWeb.ThreadLive.Swarm.unread("s1", :killed))
    assert text(html, "#swarm-artifacts-failure") =~ "could not read what the members changed"
    assert text(html, "#swarm-artifacts-none") == ""
  end
end
