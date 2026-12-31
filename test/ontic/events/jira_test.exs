defmodule Ontic.Events.JiraTest do
  # The Jira adapter (ontic.events.jira) against a made-up Jira behind a made-up mcpd.
  use Ontic.DataCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.events.jira"

  import Ontic.JiraStub,
    only: [comment: 2, comment: 3, issue: 2, issue: 3, move: 2, move: 3, put!: 1]

  import Ontic.ToolsHelpers

  alias Ontic.Events
  alias Ontic.Events.{Adf, Jira, Match, Record, Source}
  alias Ontic.{Threads, Watches}

  setup :clean_secrets

  setup do
    seeded = seed!()
    Ontic.TestEnv.put(Watches, ready: true)
    Ontic.TestEnv.put(Events, providers: %{"jira" => Jira})
    put!(%{})
    [account] = Jira.accounts(:work)
    {:ok, source} = Events.connect("jira", account, :work)
    {:ok, thread} = Threads.create(seeded.triage, %{title: "Release"}, by: :owner)
    session = session!(seeded.pm, %{thread_id: thread.id})
    {:ok, session: session, source: source, account: account}
  end

  @at ~U[2026-12-29 09:00:00Z]
  defp at(seconds), do: DateTime.add(@at, seconds)

  defp subscribe(session, filter),
    do: Events.subscribe(session, %{"provider" => "jira", "filter" => filter})

  # A subscription that has had its silent start.
  defp active!(session, places \\ ["HARB"], more \\ %{}) do
    {:ok, subscription} = subscribe(session, Map.put(more, "resources", places))
    :ok = Events.read(subscription.source_id)
    subscription = Repo.reload!(subscription)
    assert subscription.status == :active
    subscription
  end

  defp heard(subscription, issues, opts \\ []) do
    put!([issues: issues] ++ opts)
    Events.read(subscription.source_id)
    heard(subscription)
  end

  defp heard(subscription) do
    Repo.all(
      from m in Match,
        join: r in assoc(m, :record),
        where: m.subscription_id == ^subscription.id,
        order_by: r.at,
        select: {r.kind, r.subject, r.at}
    )
    |> Enum.map(fn {kind, key, at} -> {kind, key, DateTime.diff(at, @at)} end)
  end

  defp asked do
    receive do
      {:asked, operation, _params} -> [operation | asked()]
    after
      0 -> []
    end
  end

  test "a new issue, a move, a change and a comment are told once, and nothing from before",
       ctx do
    old = issue("HARB-1", at(0), changes: [move("1", at(10))], comments: [comment("1", at(20))])
    put!(issues: [old])
    subscription = active!(ctx.session, ["HARB"], %{"kinds" => Jira.kinds()})
    unasked = active!(ctx.session)
    assert heard(subscription, [old]) == []

    labels = %{
      "field" => "labels",
      "fieldId" => "labels",
      "fromString" => "",
      "toString" => "api"
    }

    old = %{
      old
      | changes: old.changes ++ [move("2", at(300)), move("3", at(310), items: [labels])],
        comments: old.comments ++ [comment("2", at(320))],
        updated: at(320)
    }

    told = [
      {"issue.moved", "HARB-1", 300},
      {"issue.changed", "HARB-1", 310},
      {"comment.created", "HARB-1", 320},
      {"issue.created", "HARB-2", 330}
    ]

    issues = [old, issue("HARB-2", at(330)), issue("OAK-1", at(400))]
    assert heard(subscription, issues) == told
    assert heard(subscription, issues) == told
    # A change that is no move is only for who names it.
    assert heard(unasked) == List.delete(told, {"issue.changed", "HARB-1", 310})

    assert Events.choices(ctx.source).asked_kinds == %{
             "issue.changed" => "other changes, such as a new assignee"
           }

    assert [moved, changed, comment, created] =
             Repo.all(from r in Record, where: not is_nil(r.kind), order_by: r.at)

    assert %{resource: "HARB", actor: "Sam Oak", outside: false} = moved
    assert moved.text == "Status: To do to In progress"
    assert moved.url == "https://pine.test/browse/HARB-1"
    assert changed.text == "Labels: none to api"
    assert comment.text == "Looks good"
    assert comment.url == "https://pine.test/browse/HARB-1?focusedCommentId=2"

    assert created.text == "checkout-api is slow\n\nSince noon."
  end

  test "an issue that stands as it did costs one search", ctx do
    now = DateTime.utc_now(:second)
    issues = [issue("HARB-1", DateTime.add(now, -30)), issue("HARB-2", now)]
    put!(issues: issues)
    subscription = active!(ctx.session)
    new = issue("HARB-3", DateTime.add(now, 5))
    assert [_new] = heard(subscription, [new | issues])
    asked()
    assert [_new] = heard(subscription, [new | issues])
    assert asked() == ["search"]
  end

  test "a place that was quiet for weeks tells the next change alone", ctx do
    old = issue("HARB-1", at(0), changes: [move("1", at(100))])
    subscription = active!(ctx.session)
    assert [_created, _moved] = heard(subscription, [old])
    Repo.delete_all(Record)

    late = %{old | changes: old.changes ++ [move("2", at(9000))], updated: at(9000)}
    assert heard(subscription, [late]) == [{"issue.moved", "HARB-1", 9000}]
  end

  test "a long night comes page by page, also with pauses Jira asks for", ctx do
    first = issue("HARB-1", at(0))
    put!(issues: [first])
    subscription = active!(ctx.session)
    changes = for i <- 1..7, do: move("#{i}", at(500 + i))
    comments = for i <- 1..5, do: comment("#{i}", at(600 + i), text: "harbor-words")
    first = %{first | changes: changes, comments: comments, updated: at(605)}
    issues = [first | for(i <- 2..6, do: issue("HARB-#{i}", at(1000 * i)))]

    Enum.reduce_while(1..60, nil, fn _try, _ ->
      Repo.update_all(Source, set: [wait_until: nil])
      seen = heard(subscription, issues, page: 2, cap: 3, limit: 2)
      if length(seen) == 17, do: {:halt, nil}, else: {:cont, nil}
    end)

    assert length(heard(subscription)) == 17
    refute inspect(Repo.reload!(ctx.source).cursor) =~ "harbor-words"
  end

  @tag spec: "ontic.events.home"
  test "another login goes on from the middle of a read and misses nothing", ctx do
    wanted = [%{"resources" => ["HARB"]}]
    put!(issues: [issue("HARB-1", at(0))])
    {:ok, %{cursor: before, more?: false}} = Jira.read(ctx.account, wanted, %{})

    issues =
      for i <- 1..4,
          do: issue("HARB-#{i}", at(1_000 * i), comments: [comment("#{i}", at(1_000 * i))])

    put!(issues: issues)
    whole = keys(ctx.account, wanted, before)
    assert length(whole) > 4

    put!(issues: issues, limit: 2)
    {told, cursor} = read_on(ctx.account, wanted, before, [])
    assert cursor["queue"] != []
    put!(issues: issues)
    rest = keys(ctx.account, wanted, Jira.restart(cursor))
    assert Enum.uniq(told ++ rest) |> Enum.sort() == whole
    # At the end of a read there is nothing to go back to.
    assert Jira.restart(before) == before
    assert Jira.principal(ctx.account) == {:ok, "acct-robin"}
  end

  defp keys(account, wanted, cursor) do
    {keys, _cursor} = read_on(account, wanted, cursor, [])
    Enum.sort(keys)
  end

  defp read_on(account, wanted, cursor, keys) do
    case Jira.read(account, wanted, cursor) do
      {:ok, page} ->
        keys = keys ++ Enum.map(page.events, & &1.key)
        if page.more?, do: read_on(account, wanted, page.cursor, keys), else: {keys, page.cursor}

      {:wait, _seconds, _words} ->
        {keys, cursor}
    end
  end

  test "an agent's own writes wake nobody, and what the owner typed does", ctx do
    put!(issues: [issue("HARB-1", at(0))])
    subscription = active!(ctx.session)

    issue =
      issue("HARB-1", at(0),
        changes: [move("1", at(300), by: "robin", sent?: true), move("2", at(400), by: "robin")],
        comments: [
          comment("1", at(500), by: "robin", sent?: true),
          comment("2", at(600), by: "robin")
        ]
      )

    made = issue("HARB-2", at(700), creator: "robin", sent?: true)
    typed = issue("HARB-3", at(800), creator: "robin")

    assert heard(subscription, [issue, made, typed]) == [
             {"issue.moved", "HARB-1", 400},
             {"comment.created", "HARB-1", 600},
             {"issue.created", "HARB-3", 800}
           ]

    assert Repo.reload!(subscription).echoes == 3
  end

  test "an older mcpd: Services says so, and all of the own login counts as an agent's", ctx do
    put!(issues: [issue("HARB-1", at(0))], old?: true)
    assert [%{logins: [%{note: "mcpd on this machine needs an update" <> _}]}] = Events.services()

    assert {:error, "Jira shows no issue in OAK." <> _} =
             subscribe(ctx.session, %{"resources" => ["OAK"]})

    subscription = active!(ctx.session)

    changes = [move("1", at(300), by: "robin"), move("2", at(400))]
    issue = issue("HARB-1", at(0), changes: changes)
    assert heard(subscription, [issue], old?: true) == [{"issue.moved", "HARB-1", 400}]

    assert [%{url: "https://northstar.test/browse/HARB-1"}] =
             Repo.all(from r in Record, where: not is_nil(r.kind))

    put!(%{})
    assert [%{logins: [%{note: nil}]}] = Events.services()
  end

  test "without a name for the login only what mcpd marks is an echo, and a name that comes counts",
       ctx do
    comments = fn marks ->
      for {{by, sent?}, n} <- Enum.with_index(marks, 1),
          do: comment("#{n}", at(100 * n), by: by, sent?: sent?)
    end

    harb = &issue("HARB-1", at(0), comments: comments.(&1))
    put!(issues: [harb.([])], nobody?: true)
    subscription = active!(ctx.session)

    said = [{"sam", false}, {"robin", true}, {"gale", false}, {"robin", false}]
    told = for n <- [1, 3, 4], do: {"comment.created", "HARB-1", 100 * n}
    assert heard(subscription, [harb.(said)], nobody?: true) == told

    # An older mcpd marks nothing either, and still nobody's comment is lost.
    said = said ++ [{"sam", false}]
    told = told ++ [{"comment.created", "HARB-1", 500}]
    assert heard(subscription, [harb.(said)], nobody?: true, old?: true) == told

    # Once mcpd says who is signed in, the next read knows it.
    said = said ++ [{"robin", false}, {"sam", false}]
    told = told ++ [{"comment.created", "HARB-1", 700}]
    assert heard(subscription, [harb.(said)], old?: true) == told
    assert Repo.reload!(ctx.source).cursor["me"] == "acct-robin"
  end

  test "a restricted comment and an internal note bring no text, and a customer is outside",
       ctx do
    put!(issues: [issue("HARB-1", at(0))])
    subscription = active!(ctx.session)
    words = active!(ctx.session, ["HARB"], %{"text_any" => ["secret plan"]})
    role = %{"visibility" => %{"type" => "role", "value" => "Developers"}}

    comments = [
      comment("1", at(300), text: "secret plan", more: role),
      comment("2", at(310), text: "secret plan", more: %{"jsdPublic" => false}),
      comment("3", at(320), text: "it is broken", by: "gale")
    ]

    assert length(heard(subscription, [issue("HARB-1", at(0), comments: comments)])) == 3
    # Nobody can look for words in a text that stays in Jira, so those two are told.
    assert heard(words) == [
             {"comment.created", "HARB-1", 300},
             {"comment.created", "HARB-1", 310}
           ]

    note = "internal note, text not read"

    assert [{"restricted comment, text not read", false}, {^note, false}, {"it is broken", true}] =
             Repo.all(
               from r in Record,
                 where: not is_nil(r.kind),
                 order_by: r.at,
                 select: {r.text, r.outside}
             )

    # The message says so, also of an author from outside, whose own words stay out.
    record = Repo.one!(from r in Record, where: r.text == ^note)
    message = &Ontic.Events.Message.text("s", :wake, [&1])
    assert message.(record) =~ "> " <> note
    assert message.(%{record | outside: true}) =~ "> " <> note
    refute message.(%{record | outside: true, text: "it is broken"}) =~ "broken"
  end

  test "an issue in a project and in a filter is one event, and both hear it", ctx do
    put!(issues: [issue("HARB-1", at(0))], filters: %{"101" => ["HARB-1"], "102" => []})
    project = active!(ctx.session)
    filter = active!(ctx.session, ["https://pine.test/issues/?filter=101"])
    assert filter.filter == %{"resources" => ["filter:101"]}
    other = active!(ctx.session, ["filter:102"])
    one = active!(ctx.session, ["harb-1"])

    issues = [issue("HARB-1", at(0), changes: [move("1", at(300))]), issue("HARB-2", at(400))]
    both = [{"issue.moved", "HARB-1", 300}, {"issue.created", "HARB-2", 400}]
    assert heard(project, issues, filters: %{"101" => ["HARB-1", "HARB-2"], "102" => []}) == both
    assert heard(filter) == both
    assert heard(other) == []
    assert heard(one) == [{"issue.moved", "HARB-1", 300}]
  end

  test "a filter whose own search shows a change late still hears it", ctx do
    put!(issues: [issue("HARB-1", at(0))], filters: %{"101" => ["HARB-1"]})
    project = active!(ctx.session)
    filter = active!(ctx.session, ["filter:101"])
    issues = [issue("HARB-1", at(0), changes: [move("1", at(300))])]

    told = [{"issue.moved", "HARB-1", 300}]
    assert heard(project, issues, filters: %{"101" => ["HARB-1"]}, late: ["HARB-1"]) == told
    assert heard(filter) == told
    assert heard(filter, issues, filters: %{"101" => ["HARB-1"]}) == told
  end

  test "a place that is gone is named while the others go on, and coming back tells no old news",
       ctx do
    put!(issues: [issue("HARB-1", at(0))])
    subscription = active!(ctx.session, ["HARB", "OAK"])
    issues = [issue("HARB-1", at(0)), issue("HARB-2", at(300))]

    Repo.update_all(Source,
      set: [cursor: %{"places" => %{"HARB" => Repo.reload!(ctx.source).cursor["places"]["HARB"]}}]
    )

    assert [_new] = heard(subscription, issues, projects: ["HARB"])
    assert Repo.reload!(ctx.source).error == "Jira shows no OAK to this login."

    assert [_new] = heard(subscription, [issue("OAK-1", at(100)) | issues])
    assert Repo.reload!(ctx.source).error == nil

    assert [_, _] =
             heard(subscription, [issue("OAK-1", at(100)), issue("OAK-2", at(500)) | issues])
  end

  test "actors match a whole name in any letter case", ctx do
    subscription = active!(ctx.session, ["HARB"], %{"actors" => ["sam oak"]})
    issues = [issue("HARB-1", at(0)), issue("HARB-2", at(10), creator: "gale")]
    assert heard(subscription, issues) == [{"issue.created", "HARB-1", 0}]
  end

  test "a wish names a place Jira shows, in the ways a person copies it", ctx do
    for {text, place} <- [
          {"harb", "HARB"},
          {"https://pine.test/browse/HARB", "HARB"},
          {"https://pine.test/jira/software/projects/HARB/boards/3", "HARB"},
          {"https://pine.test/browse/HARB-12?focusedCommentId=1", "HARB-12"},
          {"https://pine.test/jira/software/projects/HARB/boards/3?selectedIssue=HARB-12",
           "HARB-12"},
          {"101", "filter:101"},
          {"https://pine.test/issues/?filter=101&jql=x", "filter:101"}
        ],
        do: assert(Jira.tidy(%{"resources" => [text]}) == {:ok, %{"resources" => [place]}})

    assert Jira.tidy(%{"subjects" => ["harb-12"]}) == {:ok, %{"resources" => ["HARB-12"]}}

    for places <- [[], ["project = HARB"], ["HARB OR 1=1"], [~s(HARB" OR key = "OAK-1)]] do
      assert {:error, words} = Jira.tidy(%{"resources" => places})
      assert words =~ "Jira takes a project by its key"
    end

    assert {:error, "Jira shows no PINE to this login."} =
             subscribe(ctx.session, %{"resources" => ["PINE"]})

    assert {:error, "Jira shows no filter:9 to this login."} =
             subscribe(ctx.session, %{"resources" => ["9"]})

    assert Jira.resources(ctx.account) == {:ok, []}
    assert Jira.accounts(:personal) == []
  end

  test "the words of a document" do
    text = &%{"type" => "text", "text" => &1}

    item =
      &%{"type" => "listItem", "content" => [%{"type" => "paragraph", "content" => [text.(&1)]}]}

    mention = %{"type" => "mention", "attrs" => %{"id" => "acct-sam", "text" => "@Sam Oak"}}

    document = %{
      "type" => "doc",
      "content" => [
        %{
          "type" => "paragraph",
          "content" => [mention, text.(" see"), %{"type" => "hardBreak"}, text.("this")]
        },
        %{"type" => "orderedList", "content" => [item.("one"), item.("two")]},
        %{"type" => "mediaSingle", "content" => [%{"type" => "media", "attrs" => %{"id" => "x"}}]}
      ]
    }

    assert Adf.text(document) == "@Sam Oak see\nthis\n- one\n- two"
    assert Adf.text(nil) == nil
  end
end
