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
      ref: handle,
      mark: :template,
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

  defp board(swarm, fields) do
    board =
      Map.merge(
        %{
          id: "s1",
          tab: "board",
          posts: [],
          earlier?: false,
          found: nil,
          opened: %{},
          say: nil,
          asks: nil,
          refused: nil
        },
        fields
      )

    render_component(&SwarmComponents.board/1, swarm: swarm, board: board, close: "/")
    |> LazyHTML.from_fragment()
  end

  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()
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
    draw = &board(swarm([]), %{tab: "artifacts", found: &1})

    file = %{path: "lib/rates.ex", old: nil, status: :modified, added: 3, deleted: 1, hold: nil}
    change = %{handle: "rates", branch: "feat/daily-rates", files: [file]}
    html = draw.(%{changes: [change], unread: [], failed: [], images: []})
    assert text(html, "#swarm-changes-rates") =~ "feat/daily-rates"
    assert text(html, "#swarm-changes-rates") =~ "lib/rates.ex"
    assert text(html, "#swarm-changes-rates") =~ "+3"

    html =
      draw.(%{changes: [], unread: [%{handle: "api", unread: "cedar"}], failed: [], images: []})

    assert text(html, "#swarm-unread-api") =~ "cedar does not answer now"
    assert text(html, "#swarm-artifacts-none") == ""
    assert count(html, "#swarm-artifacts-retry[phx-value-tab=artifacts]") == 1

    failed =
      for {handle, why} <- [{"api", :crash}, {"docs", :slow}, {"tax", "Git could not read it."}],
          do: %{
            handle: handle,
            why: why,
            failure: OnticWeb.ThreadLive.Swarm.unread("s1", why).failure
          }

    html = draw.(%{changes: [change], unread: [], failed: failed, images: []})
    assert text(html, "#swarm-changes-rates") =~ "lib/rates.ex"
    assert text(html, "#swarm-failed-api") =~ "could not read what @api changed"
    assert text(html, "#swarm-failed-docs") =~ "Reading what @docs changed took too long."
    assert text(html, "#swarm-failed-tax") =~ "Git could not read it."
    assert count(html, "#swarm-failed-api #swarm-retry-api[phx-value-tab=artifacts]") == 1
    assert count(html, "#swarm-failed-api-diagnose") == 1

    assert text(
             draw.(%{changes: [], unread: [], failed: failed, images: []}),
             "#swarm-artifacts-none"
           ) == ""

    html = draw.(OnticWeb.ThreadLive.Swarm.unread("s1", :killed))
    assert text(html, "#swarm-artifacts-failure") =~ "could not read what the members changed"
    assert count(html, "#swarm-artifacts-failure #swarm-artifacts-retry") == 1
    assert count(html, "#swarm-artifacts-failure-diagnose") == 1
    assert text(html, "#swarm-artifacts-none") == ""

    html = draw.(nil)
    assert count(html, "#swarm-artifacts-loading") == 1
    assert text(html, "#swarm-artifacts-none") == ""

    html = draw.(%{changes: [], unread: [], failed: [], images: []})
    assert count(html, "#swarm-artifacts-none #swarm-see-members") == 1
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  test "an empty board asks for a post only while its swarm runs" do
    html = board(swarm([]), %{})
    assert text(html, "#swarm-empty") =~ "Write the first one below"
    assert count(html, "#swarm-form") == 1

    html = board(swarm([], %{status: :finished}), %{})
    assert text(html, "#swarm-empty") =~ "ended without a post"
    refute text(html, "#swarm-empty") =~ "Write"
    assert count(html, "#swarm-form") == 0
  end

  @tag spec: "ontic.web.threads.req.swarm_board"
  test "a member's row leads with its title, wears its state and opens one place" do
    members = [
      member("tax", :waiting),
      member("import", :stuck),
      member("rates", :working),
      member("docs", :idle),
      %{member("far", :unknown) | machine: "cedar"},
      %{member("next", :idle) | path: nil, ref: nil}
    ]

    html = board(swarm(members), %{tab: "members"})

    # Every count reads on the phone, on as many lines as it needs.
    assert text(html, "#swarm-room header [data-lamp].whitespace-normal\\!") =~
             "1 working, 1 waiting on you, 1 stuck, 2 idle, 1 with no state"

    for {handle, state, ink} <- [
          {"tax", "waiting", "text-turn-ink"},
          {"import", "stuck", "text-stuck-ink"},
          {"rates", "working", "text-live-ink"}
        ] do
      row = "#swarm-member-" <> handle
      assert count(html, "#{row} [data-ring=#{state}]") == 1
      assert count(html, "#{row} .#{ink}") == 1
      assert text(html, row) =~ ~r/Work of #{handle}\s+@#{handle}/
      assert count(html, "#{row} a[href='/chat/#{handle}']") == 1
      assert count(html, "#{row} a") == 1
      assert count(html, "#swarm-peek-" <> handle) == 1
    end

    assert count(html, "#swarm-member-docs [data-ring]") == 0
    assert count(html, "#swarm-member-far [data-ring]") == 0
    assert count(html, "#swarm-peek-far") == 0
    assert count(html, "#swarm-member-next a[href='/workers']") == 1
    assert count(html, "#swarm-peek-next") == 0
  end
end
