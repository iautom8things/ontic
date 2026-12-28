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
      presence: presence
    }
  end

  defp swarm(members, fields \\ %{}) do
    Map.merge(
      %{id: "s1", goal: "prices in francs", status: :running, members: members, newest: nil},
      fields
    )
  end

  defp card(swarm, opts \\ []),
    do:
      render_component(&SwarmComponents.card/1, [swarm: swarm] ++ opts)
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
    html = render_component(&SwarmComponents.activity/1, swarms: [swarm(members)])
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
end
