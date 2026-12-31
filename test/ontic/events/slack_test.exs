defmodule Ontic.Events.SlackTest do
  # The Slack adapter (ontic.events.slack) against a made-up Slack behind a made-up mcpd.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools

  import Ontic.SlackStub, only: [message: 1, message: 2, put!: 1, ts: 1]
  import Ontic.ToolsHelpers

  alias Ontic.Events
  alias Ontic.Events.{Match, Message, Record, Slack, Source}
  alias Ontic.{Threads, Watches}

  @release "C0RELEASE"
  @billing "C0BILLING"

  setup :clean_secrets

  setup do
    seeded = seed!()
    Ontic.TestEnv.put(Watches, ready: true)
    Ontic.TestEnv.put(Events, providers: %{"slack" => Slack})
    put!(messages: %{})
    [account] = Slack.accounts(:work)
    {:ok, source} = Events.connect("slack", account, :work)
    {:ok, thread} = Threads.create(seeded.triage, %{title: "Release"}, by: :owner)
    session = session!(seeded.pm, %{thread_id: thread.id})
    {:ok, session: session, target: {:thread, thread.id}, source: source, account: account}
  end

  @at ~U[2026-12-29 09:00:00Z]
  defp at(seconds), do: DateTime.add(@at, seconds)
  defp reply(at, to, attrs \\ %{}), do: message(at, Map.put(attrs, "thread_ts", ts(to)))

  defp wish(filter), do: %{"provider" => "slack", "filter" => filter}

  # A subscription that has had its silent start.
  defp active!(session, filter \\ %{"resources" => ["release-ops"]}) do
    {:ok, subscription} = Events.subscribe(session, wish(filter))
    :ok = Events.read(subscription.source_id)
    subscription = Repo.reload!(subscription)
    assert subscription.status == :active
    subscription
  end

  defp heard(subscription, messages, opts \\ []) do
    messages = if is_map(messages), do: messages, else: %{@release => messages}
    put!([messages: messages] ++ opts)
    Events.read(subscription.source_id)
    heard(subscription)
  end

  defp heard(subscription) do
    Repo.all(
      from m in Match,
        join: r in assoc(m, :record),
        where: m.subscription_id == ^subscription.id,
        order_by: r.at,
        select: {r.kind, r.at}
    )
    |> Enum.map(fn {kind, at} -> {kind, DateTime.diff(at, @at)} end)
  end

  defp asked(operation) do
    receive do
      {:asked, ^operation, params} -> [params | asked(operation)]
    after
      0 -> []
    end
  end

  @tag spec: "ontic.events.slack"
  test "a new message and a new reply are told once, and nothing from before", ctx do
    old = [message(at(0)), reply(at(10), at(0))]
    put!(messages: %{@release => old})
    subscription = active!(ctx.session)
    assert heard(subscription, old) == []

    new = [message(at(300)), reply(at(310), at(300)), reply(at(320), at(0)) | old]
    told = [{"message.created", 300}, {"reply.created", 310}, {"reply.created", 320}]
    assert heard(subscription, new) == told
    assert heard(subscription, new) == told

    record = Repo.get_by!(Record, kind: "reply.created", at: ~U[2026-12-29 09:05:20.000100Z])
    first = ts(at(0))
    assert %{resource: "release-ops", subject: ^first, actor: "sam", outside: false} = record
    assert record.text == "checkout-api is slow"

    assert record.url ==
             "https://app.slack.com/client/T0NORTHSTAR/C0RELEASE/thread/C0RELEASE-#{first}"
  end

  # Whatever Slack's clock says against ours.
  for hours <- [-5, 0, 5] do
    @tag spec: "ontic.events.slack"
    test "the first read is silent and the next misses nothing, #{hours} hours off", ctx do
      now = DateTime.add(DateTime.utc_now(:second), unquote(hours), :hour)
      ago = &DateTime.add(now, -&1)
      old = [message(ago.(20)), reply(ago.(30), ago.(400)), message(ago.(90)), message(ago.(400))]
      put!(messages: %{@release => old})
      subscription = active!(ctx.session)
      assert heard(subscription, old) == []
      new = [message(ago.(0)), reply(ago.(5), ago.(400))]
      assert length(heard(subscription, new ++ old)) == 2
      assert length(heard(subscription, new ++ old)) == 2
    end
  end

  @tag spec: "ontic.events.home"
  test "another login goes on from a cursor in the middle of a read, with nothing told twice",
       ctx do
    old = for n <- 1..5, do: message(at(n))
    put!(messages: %{@release => old})
    subscription = active!(ctx.session)

    new = for n <- 101..350, do: message(at(n))
    put!(messages: %{@release => old ++ new})
    source = Repo.reload!(ctx.source)
    wanted = [%{"resources" => ["release-ops"]}]

    assert {:ok, %{cursor: %{"queue" => [_ | _]} = middle}} =
             Slack.read(ctx.account, wanted, source.cursor)

    again = Slack.restart(middle)
    # Nothing in it says which channel a name stands for, or who is a member.
    assert Map.keys(again) == ["edits", "since", "threads"]
    Repo.update_all(from(s in Source, where: s.id == ^source.id), set: [cursor: again])
    Events.read(source.id)
    assert subscription |> heard() |> Enum.map(&elem(&1, 1)) == Enum.to_list(101..350)
  end

  @tag spec: "ontic.events.slack"
  test "a channel that was empty or stayed quiet for weeks tells the next message alone", ctx do
    subscription = active!(ctx.session)
    first = message(at(0))
    late = message(at(7200))

    assert heard(subscription, [late, first]) == [
             {"message.created", 0},
             {"message.created", 7200}
           ]

    Repo.delete_all(Record)
    assert heard(subscription, [late, first]) == []
    assert heard(subscription, [message(at(9000)), late, first]) == [{"message.created", 9000}]
  end

  @tag spec: "ontic.events.slack"
  test "a night of messages comes page by page, also with pauses Slack asks for", ctx do
    put!(messages: %{@release => [message(at(0))]})
    subscription = active!(ctx.session)
    people = ["U0SAM", "U0GUEST", "U0OTHER", "U0BOT"]
    new = for i <- 1..9, do: message(at(i * 600), %{"user" => Enum.at(people, rem(i, 4))})
    new = [reply(at(9000), at(600)) | new]

    # Two answers, then a pause, again and again.
    Enum.reduce_while(1..40, nil, fn _try, _ ->
      Repo.update_all(Source, set: [wait_until: nil])
      seen = heard(subscription, [message(at(0)) | new], page: 2, limit: 2)
      if length(seen) == 10, do: {:halt, nil}, else: {:cont, nil}
    end)

    assert [{"message.created", 600} | _] = told = heard(subscription)
    assert length(told) == 10
    assert {"reply.created", 9000} in told
    refute inspect(Repo.reload!(ctx.source).cursor) =~ "checkout-api"
  end

  @tag spec: "ontic.events.slack"
  test "only a thread with a new reply is read, and an author is looked up once", ctx do
    old = [message(at(0)), reply(at(10), at(0)), message(at(20)), reply(at(30), at(20))]
    put!(messages: %{@release => old})
    subscription = active!(ctx.session)
    asked("conversations_replies")
    asked("user_info")

    heard(subscription, [reply(at(600), at(0), %{"user" => "U0OTHER"}) | old])
    first = ts(at(0))
    # Once for its author, once for its text.
    assert [%{"ts" => ^first}] = Enum.uniq(asked("conversations_replies"))
    heard(subscription, [reply(at(600), at(0), %{"user" => "U0OTHER"}) | old])
    assert asked("conversations_replies") == []
    assert Enum.count(asked("user_info"), &(&1["user"] == "U0OTHER")) == 1
    assert [_, _ | _] = asked("conversations_history")
  end

  @tag spec: "ontic.events.slack"
  test "a named thread is heard also under messages older than a page", ctx do
    old = [message(at(0)) | for(i <- 1..5, do: message(at(i * 60)))]
    put!(messages: %{@release => old}, page: 2)
    filter = %{"resources" => ["release-ops"], "subjects" => [ts(at(0))]}
    subscription = active!(ctx.session, filter)
    new = [reply(at(900), at(0)), message(at(910)) | old]
    assert heard(subscription, new, page: 2) == [{"reply.created", 900}]

    assert {:error, "A thread in subjects" <> _} =
             Events.subscribe(ctx.session, wish(%{filter | "subjects" => ["the release"]}))
  end

  @tag spec: "ontic.events.slack"
  test "a thread is followed for a week after its last reply, 25 at most, five in a read", ctx do
    day = 86_400
    # 27 threads, the last reply of each a minute after that of the one before.
    old = for i <- 1..27, do: message(at(i))
    replies = for i <- 1..27, do: reply(at(100 + i * 60), at(i))
    put!(messages: %{@release => old ++ replies})
    subscription = active!(ctx.session)
    cursor = fn -> Repo.reload!(ctx.source).cursor["threads"][@release] end
    assert length(cursor.()) == 25

    # Now they are older than a page.
    new = for i <- 1..4, do: message(at(day + i))
    news = [reply(at(day + 50), at(1)), reply(at(day + 60), at(20))]
    all = new ++ news ++ old ++ replies
    heard(subscription, all, page: 2)
    asked("conversations_replies")

    for _read <- 1..5 do
      heard(subscription, all, page: 2)
      assert length(Enum.uniq_by(asked("conversations_replies"), & &1["ts"])) == 5
    end

    # The first thread was the 26th by its last reply, so it is not followed.
    told = for {"reply.created", at} <- heard(subscription), do: at
    assert told == [day + 60]

    heard(subscription, [message(at(9 * day)) | all], page: 2)
    assert cursor.() == []
  end

  @tag spec: "ontic.events.slack"
  test "only a member's words are told, and what an agent posted with this login is left out",
       ctx do
    subscription = active!(ctx.session)

    messages = [
      message(at(1), %{"text" => "hello <@U0SAM> &amp; <#C1|lobby>, <https://a.test/x|a page>"}),
      message(at(2), %{"user" => "U0GUEST"}),
      message(at(3), %{"user" => "U0OTHER"}),
      message(at(4), %{"user" => "U0BOT", "bot_id" => "B1"}),
      message(at(5), %{"user" => nil, "bot_id" => "B2", "subtype" => "bot_message"}),
      message(at(6), %{"user" => "U0GONE"}),
      message(at(7), %{"user" => "U0ROBIN", "has_client_msg_id" => false}),
      message(at(8), %{"user" => "U0ROBIN"}),
      message(at(9), %{"user" => "U0ROBIN", "has_client_msg_id" => true, "bot_id" => "B3"}),
      message(at(10), %{"subtype" => "channel_join"})
    ]

    assert length(heard(subscription, messages)) == 6
    # Read again they are the same three.
    heard(subscription, messages)
    assert Repo.reload!(subscription).echoes == 3
    records = Repo.all(from r in Record, where: not is_nil(r.kind), order_by: r.at)
    assert Enum.map(records, & &1.outside) == [false, true, true, true, true, true]
    assert hd(records).text == "hello @sam & #lobby, a page (https://a.test/x)"

    text = Message.text("sub-1", :wake, records)
    assert text =~ "hello @sam & #lobby"
    refute text =~ "checkout-api is slow"
  end

  @tag spec: "ontic.events.slack"
  test "what the owner types with this login wakes, also in a thread an agent began", ctx do
    asked = message(at(0), %{"user" => "U0ROBIN", "has_client_msg_id" => false})
    put!(messages: %{@release => [asked]})
    subscription = active!(ctx.session)
    answer = reply(at(300), at(0), %{"user" => "U0ROBIN", "has_client_msg_id" => true})
    assert heard(subscription, [answer, asked]) == [{"reply.created", 300}]
    assert %{actor: "robin", outside: false} = Repo.get_by!(Record, kind: "reply.created")
  end

  @tag spec: "ontic.events.slack"
  test "an edit is told once, and only to who asked for edits", ctx do
    first = message(at(0))
    put!(messages: %{@release => [first, message(at(-60))]})
    all = active!(ctx.session)

    {:ok, edits} =
      Events.subscribe(
        ctx.target,
        :owner,
        wish(%{"resources" => ["release-ops"], "kinds" => ["message.edited"]})
      )

    :ok = Events.read(edits.source_id)
    change = &%{"text" => &1, "edited" => %{"user" => "U0SAM", "ts" => ts(at(&2))}}
    fixed = Map.merge(first, change.("fixed now", 300))
    assert heard(edits, [fixed]) == [{"message.edited", 300}]
    assert heard(all) == []
    assert %{text: "fixed now", actor: "sam"} = Repo.get_by!(Record, kind: "message.edited")

    # The same edit is known, also once Ontic has forgotten its key. One of a new message is no
    # event of its own.
    Repo.delete_all(Record)
    new = Map.merge(message(at(400)), change.("typo gone", 420))
    assert heard(edits, [new, fixed]) == []
    assert heard(all) == [{"message.created", 400}]

    again = Map.merge(first, change.("fixed twice", 500))
    assert heard(edits, [new, again]) == [{"message.edited", 500}]
    assert Events.choices(ctx.source).asked_kinds == %{"message.edited" => "edits"}
  end

  @tag spec: "ontic.events.slack"
  test "a subscription names its channels, by name or by Slack's link", ctx do
    ask = &Events.subscribe(ctx.session, wish(&1))
    assert ask.(%{}) == {:error, "Name the channels to listen to, such as release-ops."}
    assert {:error, words} = ask.(%{"resources" => ["release-ops", "nowhere"]})
    assert words == "Slack shows no channel nowhere to this login."

    link = "https://northstar.slack.com/archives/C0BILLING/p1735556400000100"
    {:ok, subscription} = ask.(%{"resources" => ["#Release-Ops", link], "actors" => ["@Sam"]})

    assert subscription.filter == %{
             "resources" => ["billing", "release-ops"],
             "actors" => ["sam"]
           }

    {:ok, again} = ask.(%{"resources" => ["billing", "release-ops"], "actors" => ["sam"]})
    assert again.id == subscription.id
    assert Slack.resources(ctx.account) == {:ok, ["billing", "release-ops"]}

    assert %{places_help: "Name at least one channel. A message you send with a file" <> _} =
             Events.choices(ctx.source)

    # Slack's pages can be shorter than what was asked for.
    put!(messages: %{}, page: 1)
    assert Slack.resources(ctx.account) == {:ok, ["billing", "release-ops"]}
    assert ask.(%{"resources" => ["mpdm-robin--sam-1"]}) |> elem(1) =~ "direct messages"
    assert {:error, "Slack shows no channel" <> _} = ask.(%{"resources" => ["nowhere"]})
    for kind <- Slack.kinds(), do: assert(Slack.kind_words(kind))

    asked("conversations_list")
    Events.disconnect(ctx.source.id)
    assert {:error, "Slack is not connected" <> _} = ask.(%{"resources" => ["release-ops"]})
    assert asked("conversations_list") == []
  end

  @tag spec: "ontic.events.slack_direct"
  test "direct messages are heard only where the owner named them", ctx do
    mine = active!(ctx.session)
    link = "https://northstar.slack.com/archives/D0SAMROBIN"

    for place <- [link, "D0SAMROBIN", "mpdm-robin--sam-1", "G0GROUP"] do
      assert {:error, "An agent cannot subscribe to direct" <> _} =
               Events.subscribe(ctx.session, wish(%{"resources" => ["release-ops", place]}))
    end

    {:ok, direct} = Events.subscribe(ctx.target, :owner, wish(%{"resources" => [link]}))
    :ok = Events.read(direct.source_id)
    messages = %{"D0SAMROBIN" => [message(at(60))], @release => [message(at(90))]}
    assert heard(direct, messages) == [{"message.created", 60}]
    assert heard(mine) == [{"message.created", 90}]
  end

  @direct %{"resources" => ["@direct"]}

  # Seconds from now, since the first read of all direct messages notes the time.
  defp from_now(seconds), do: DateTime.add(DateTime.utc_now(:second), seconds)

  @tag spec: "ontic.events.slack_direct"
  test "all direct messages need the owner and their switch, and stand alone", ctx do
    assert {:error, "Include DMs is off for Slack." <> _} =
             Events.subscribe(ctx.target, :owner, wish(@direct))

    :ok = Events.include_direct(ctx.source.id, true)
    assert {:error, "An agent cannot" <> _} = Events.subscribe(ctx.session, wish(@direct))
    both = wish(%{"resources" => ["@direct", "release-ops"]})

    assert {:error, "All direct messages are a watch" <> _} =
             Events.subscribe(ctx.target, :owner, both)

    assert {:ok, %{filter: @direct}} = Events.subscribe(ctx.target, :owner, wish(@direct))
    assert Events.choices(Repo.reload!(ctx.source)).direct?
  end

  @tag spec: "ontic.events.slack_direct"
  test "of 200 conversations a quiet one is heard within 20 reads, a lively one in the next",
       ctx do
    ids = for n <- 1..199, do: "D0" <> String.pad_leading(to_string(n), 6, "0")
    old = Map.new(ids, &{&1, [message(from_now(-90_000))]})
    slack = &put!(messages: &1, direct: ids)
    slack.(old)
    :ok = Events.include_direct(ctx.source.id, true)
    {:ok, all} = Events.subscribe(ctx.target, :owner, wish(@direct))
    :ok = Events.read(all.source_id)
    assert Repo.reload!(all).status == :active
    asked("conversations_history")
    asked("conversations_list")

    # One in each conversation that no read has reached yet, the group too.
    slack.(
      old
      |> Map.new(fn {id, was} -> {id, [message(from_now(2)) | was]} end)
      |> Map.put("G0GROUP", [message(from_now(2))])
    )

    counts =
      for _minute <- 1..20 do
        :ok = Events.read(all.source_id)
        length(asked("conversations_history"))
      end

    assert Enum.max(counts) <= 20
    assert length(asked("conversations_list")) <= 1
    assert length(heard(all)) == 200
    assert Repo.get_by!(Record, resource: "mpdm-robin--sam-1").subject

    # One that spoke last is asked in each read from then on.
    slack.(%{"D0000007" => [message(from_now(60))]})
    for _minute <- 1..20, do: Events.read(all.source_id)
    assert length(heard(all)) == 201

    for n <- 1..3 do
      slack.(%{"D0000007" => [message(from_now(60 + n * 10))]})
      :ok = Events.read(all.source_id)
      assert length(heard(all)) == 201 + n
    end
  end

  @tag spec: "ontic.events.slack_direct"
  test "turned off nothing more comes and what waits goes, and on again it starts silent", ctx do
    slack = &put!(messages: %{"D0SAMROBIN" => &1}, direct: ["D0SAMROBIN"])
    # Each message has one time, however long the test takes. They lie ahead, so that no read of
    # this test begins after one.
    [first, meanwhile, last] = for minutes <- [10, 11, 20], do: message(from_now(minutes * 60))
    slack.([])
    :ok = Events.include_direct(ctx.source.id, true)
    {:ok, all} = Events.subscribe(ctx.target, :owner, wish(@direct))
    :ok = Events.read(all.source_id)
    slack.([first])
    :ok = Events.read(all.source_id)
    assert [_first] = heard(all)
    assert [%{status: :waiting}] = Repo.all(Ontic.Events.Delivery)

    :ok = Events.include_direct(ctx.source.id, false)
    assert [%{status: :dropped}] = Repo.all(Ontic.Events.Delivery)
    asked("conversations_history")
    slack.([meanwhile, first])
    :ok = Events.read(all.source_id)
    assert asked("conversations_history") == []
    assert Repo.reload!(all).status == :starting

    :ok = Events.include_direct(ctx.source.id, true)
    :ok = Events.read(all.source_id)
    assert Repo.reload!(all).status == :active
    assert [_first] = heard(all)
    slack.([last, meanwhile, first])
    :ok = Events.read(all.source_id)
    assert [first, last] == for({_kind, seconds} <- heard(all), do: message(at(seconds)))
  end

  @tag spec: "ontic.events.slack_direct"
  test "off and on at once starts silent too, while another watch keeps the login read", ctx do
    other = active!(ctx.session)
    quiet = "D0SAMROBIN"
    slack = &put!(messages: %{quiet => &1}, direct: [quiet])
    [first, meanwhile, last] = for minutes <- [-2, 10, 20], do: message(from_now(minutes * 60))
    slack.([first])
    :ok = Events.include_direct(ctx.source.id, true)
    {:ok, all} = Events.subscribe(ctx.target, :owner, wish(@direct))
    :ok = Events.read(all.source_id)
    assert %{"since" => %{^quiet => _}, "direct" => %{}} = Repo.reload!(ctx.source).cursor
    # No read comes between the two.
    :ok = Events.include_direct(ctx.source.id, false)
    cursor = Repo.reload!(ctx.source).cursor
    refute cursor["direct"]
    refute cursor["since"][quiet]
    assert map_size(cursor["since"]) > 0

    :ok = Events.include_direct(ctx.source.id, true)
    slack.([meanwhile, first])
    :ok = Events.read(all.source_id)
    assert heard(all) == []
    slack.([last, meanwhile, first])
    :ok = Events.read(all.source_id)
    assert [_last] = heard(all)
    assert Repo.reload!(other).status == :active
  end

  @tag spec: "ontic.events.slack"
  test "a channel that is gone is named, and the others are read on", ctx do
    subscription = active!(ctx.session, %{"resources" => ["billing", "release-ops"]})
    messages = %{@release => [message(at(60))], @billing => [message(at(70))]}
    assert heard(subscription, messages, gone: [@billing]) == [{"message.created", 60}]

    said = "Slack shows no channel billing to this login."
    assert Repo.reload!(ctx.source).error == said
    Phoenix.PubSub.subscribe(Ontic.PubSub, Events.topic())
    heard(subscription, messages, gone: [@billing])
    assert Repo.reload!(ctx.source).error == said
    refute_received {:events_changed, _id}

    # Its first message after it is back is told with those from the time between.
    assert {"message.created", 70} in heard(subscription, messages)
    assert Repo.reload!(ctx.source).error == nil
  end

  @tag spec: "ontic.events.slack"
  test "hours without a sign-in lose nothing", ctx do
    put!(messages: %{@release => [message(at(0))]})
    subscription = active!(ctx.session)
    refused = {:error, {:refused, "needs_sign_in", "slack needs a login"}}
    for _minute <- 1..5, do: assert(heard(subscription, [], answer: refused) == [])
    assert Repo.reload!(ctx.source).error =~ "Slack needs a sign-in on #{Ontic.Instances.name()}."

    new = [message(at(3600)), reply(at(7200), at(0)), message(at(0))]
    assert heard(subscription, new) == [{"message.created", 3600}, {"reply.created", 7200}]
    assert Repo.reload!(ctx.source).error == nil
  end

  @tag spec: "ontic.events.lead"
  test "the first read of a login says too that it needs a sign-in", ctx do
    wanted = [%{"resources" => ["release-ops"]}]
    put!(messages: %{}, state: "needs_sign_in")
    assert {:sign_in, "Slack " <> _} = Slack.read(ctx.account, wanted, %{})
    # And so does a later one, while it looks up a channel and when it knows them all.
    put!(messages: %{}, answer: {:error, {:refused, "auth_failed", "refresh failed"}})
    assert {:sign_in, "Slack " <> _} = Slack.read(ctx.account, wanted, %{"me" => "U0ROBIN"})
    place = %{"id" => @release, "name" => "release-ops", "direct" => false}
    known = %{"me" => "U0ROBIN", "places" => %{"release-ops" => place}}
    assert {:sign_in, "Slack " <> _} = Slack.read(ctx.account, wanted, known)
    put!(messages: %{}, answer: {:error, {:wait, 30, "slow down"}})
    assert {:wait, 30, _} = Slack.read(ctx.account, wanted, %{"me" => "U0ROBIN"})
  end
end
