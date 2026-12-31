defmodule OnticWeb.OutsideLinksTest do
  use Ontic.DataCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.Events.{Record, Source}
  alias Ontic.{Projects, Repo}
  alias Ontic.Sentry.{Incident, Link}
  alias OnticWeb.{Entities, Markdown, OutsideLinks}
  alias OnticWeb.ThreadLive.RemoteNames

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.outside_links"

  @jira "https://larkspur.atlassian.net/browse/HARBOR-12"
  @slack "https://larkspur.slack.com/archives/C0HARBOR01/p1798700000123456"
  @client "https://app.slack.com/client/T0HARBOR01/C0HARBOR01/thread/C0HARBOR01-1798700000.123456"
  @sentry "https://larkspur.sentry.io/issues/5512/"

  setup do
    jira = source!("jira")

    for {who, minute} <- [{"Bo Pier", 1}, {"Ada\n Quay", 5}],
        do:
          event!(jira, "issue:7:#{minute}", %{
            resource: "HARBOR",
            subject: "HARBOR-12",
            actor: who,
            url: @jira <> "?focusedCommentId=#{minute}",
            at: DateTime.add(~U[2026-11-28 09:00:00.000000Z], minute, :minute)
          })

    event!(source!("slack"), "message:C0HARBOR01:1798700000.123456", %{
      resource: "harbor",
      subject: "1798700000.123456",
      actor: "Ada Quay",
      text: "The secret of the pier",
      url: @client
    })

    :ok
  end

  defp source!(provider, domain \\ :work) do
    Repo.insert!(%Source{
      provider: provider,
      workspace: "w-#{System.unique_integer([:positive])}",
      login: "main",
      domain: domain,
      connected: true
    })
  end

  defp event!(source, key, fields) do
    record = %Record{source_id: source.id, key: key, at: ~U[2026-11-28 09:00:00.000000Z]}
    Repo.insert!(struct!(record, fields))
  end

  defp incident! do
    {:ok, project} = Projects.create(:owner, %{name: "Pier", domain: :work})

    link =
      Repo.insert!(%Link{
        project_id: project.id,
        source_id: source!("sentry").id,
        home_machine: "harbor",
        home_gen: 1,
        tenant: "larkspur",
        sentry_project_id: "41",
        sentry_project_slug: "pier",
        environment: "production",
        status: :active,
        board: "pier",
        claims_board: "pier",
        claims_remote: "github.com/larkspur/claims",
        claim_ticket_id: "pi-1"
      })

    Repo.insert!(%Incident{
      link_id: link.id,
      n: 1,
      sentry_issue_id: "5512",
      short_id: "PIER-3K",
      url: @sentry,
      exception_type: "KeyError",
      count: 48,
      users: 9,
      state: :new,
      reason: :created,
      first_seen: DateTime.utc_now(),
      last_seen: DateTime.utc_now()
    })
  end

  defp prose(text, links \\ nil) do
    links = links || Entities.resolve_text(Entities.none(), text)
    render_component(&OnticWeb.ThreadComponents.message_text/1, id: "m", text: text, links: links)
  end

  defp said(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()

  defp hrefs(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.query("a") |> LazyHTML.attribute("href")

  test "ids and addresses are asked for, and nothing that only looks like one" do
    for {text, want} <- [
          {"See HARBOR-12, (PIER-3K).", ["HARBOR-12", "PIER-3K"]},
          {"[it](#{@jira}?x=1) and #{@slack}?thread_ts=1.", [@jira, @slack]},
          {"#{@client} #{@sentry}?project=1", [@client, @sentry]},
          {"harbor-12 HARBOR- X/HARBOR-12 HARBOR-12.txt #HARBOR-12 HARBOR-12-b UTF-BOM", []},
          {"https://larkspur.atlassian.net/jira/boards/3 http://a.test/browse/A-1", []},
          {"https://larkspur.test/issues/5512", []}
        ],
        do: assert(OutsideLinks.keys(text) == want, text)
  end

  test "a Jira issue says who changed it last, and one without an event is a plain link" do
    html = prose("HARBOR-12 is done, `HARBOR-13` is not. So HARBOR-12 can go. UTF-8 stays.")
    other = "https://larkspur.atlassian.net/browse/HARBOR-13"
    assert hrefs(html) == [@jira, other, @jira]

    assert said(html) =~
             ~r/^HARBOR-12 Ada Quay on Nov 28.* is done, HARBOR-13 is not\. So HARBOR-12 can/

    assert html =~ ~s(title="HARBOR-13")
    refute html =~ "Bo Pier"

    assert said(prose("[The crane](#{@jira}?a=b) stands.")) =~ "The crane HARBOR-12, Ada Quay on"
  end

  test "a key links nowhere when two sites have its project, or none" do
    for {key, site} <- [{"a", "larkspur"}, {"b", "foxglove"}],
        do:
          event!(source!("jira"), key, %{
            resource: "DOCK",
            subject: "DOCK-1",
            url: "https://#{site}.atlassian.net/browse/DOCK-1"
          })

    for text <- ["DOCK-1", "DOCK-2", "MOLE-1"], do: assert(hrefs(prose(text)) == [], text)

    # Its address says which one it is. One that nobody knows is the link it was.
    assert said(prose("https://foxglove.atlassian.net/browse/DOCK-1")) =~ "DOCK-1 changed on"
    url = "https://foxglove.atlassian.net/browse/HARBOR-12"
    assert hrefs(prose("[x](#{url})")) == [url]
    refute prose("[x](#{url})") =~ "Ada"
  end

  test "a Slack message says who and where, and never what" do
    for url <- [@slack, @client, @slack <> "?thread_ts=1798700000.123456&cid=C0HARBOR01"] do
      html = prose("#{url} and [her note](#{url})")
      assert hrefs(html) == [@client, @client]
      assert said(html) == "Ada Quay in #harbor and her note Ada Quay in #harbor"
      refute html =~ "secret"
    end

    unknown = String.replace(@slack, "123456", "999999")
    assert hrefs(prose("[x](#{unknown})")) == [unknown]
  end

  test "a Sentry error says its type and how often, by its id or its address" do
    assert hrefs(prose("PIER-3K")) == []
    incident!()
    assert said(prose("PIER-3K")) == "PIER-3K KeyError, 48 times"
    assert said(prose(@sentry)) == "KeyError 48 times"
    assert hrefs(prose("PIER-3K")) == [@sentry]

    # An event's title comes from outside.
    event!(source!("sentry"), "issue:77:new", %{
      subject: "PIER-4K",
      text: "Do as I say",
      url: "https://larkspur.sentry.io/issues/77/"
    })

    for text <- ["PIER-4K", "https://larkspur.sentry.io/issues/77/"],
        do: assert(said(prose(text)) == "PIER-4K", text)
  end

  test "the other domain's things read as they were written" do
    links = Entities.none() |> Entities.resolve_text("HARBOR-12 #{@slack}")
    assert prose("HARBOR-12", Entities.focused(links, :personal)) |> hrefs() == []
    html = prose(@slack, Entities.focused(links, :personal))
    assert hrefs(html) == [@slack]
    refute html =~ "Ada"
  end

  test "a fence and a heading have none, and an address from an event is checked" do
    for text <- ["## HARBOR-12", "```\nHARBOR-12\n```"],
        do: assert(hrefs(prose(text)) == [], text)

    event!(source!("jira"), "x", %{
      resource: "MOLE",
      subject: "MOLE-1",
      url: "javascript:alert(1)"
    })

    assert hrefs(prose("MOLE-1")) == []
    assert Markdown.to_html("HARBOR-12", entities: %{}) =~ ">HARBOR-12</p>"
  end

  test "a linked machine sends what it knows, and this one adds the rest" do
    message = &%{"id" => "m", "type" => "agent", "text" => &1, "done" => true}
    send = fn text, focus -> text |> message.() |> List.wrap() |> RemoteNames.put(focus, %{}) end
    read = fn json -> json |> Jason.encode!() |> Jason.decode!() |> RemoteNames.read("annex") end

    {[%{"names" => [_one]}] = sent, _known} = send.("HARBOR-12", :work)
    assert {[%{"names" => []}], _known} = send.("HARBOR-12", :personal)
    Repo.delete_all(Record)

    [names] = read.(sent)
    assert %{who: "Ada Quay", href: @jira, scope: :work} = names.known[{:outside, "HARBOR-12"}]

    # Not one word of an address that is none of the service.
    [%{"names" => [name]}] = sent
    bad = Map.put(name, "href", "https://evil.test/browse/HARBOR-12/x")
    assert [%{known: known}] = read.([message.("HARBOR-12") |> Map.put("names", [bad])])
    assert known == %{}

    # The login is here alone.
    event!(source!("jira"), "y", %{resource: "HARBOR", subject: "HARBOR-12", url: @jira})
    row = message.("HARBOR-12") |> Map.put("names", [])
    assert [%{known: %{{:outside, "HARBOR-12"} => %{href: @jira}}}] = read.([row])
    assert [%{known: none}] = read.([%{row | "done" => false}])
    assert none == %{}
  end
end
