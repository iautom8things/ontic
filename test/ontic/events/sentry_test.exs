defmodule Ontic.Events.SentryTest do
  # The Sentry adapter (ontic.events.sentry) and what it shares with the other readers through
  # mcpd (ontic.events.mcpd), against a made-up Sentry behind a made-up mcpd.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Ontic.SentryStub, only: [issue: 2, issue: 3, put!: 1, ready: 0]
  import Ontic.ToolsHelpers

  alias Ontic.Events
  alias Ontic.Events.{Match, Mcpd, Message, Record, Sentry, Source}
  alias Ontic.{Threads, Watches}

  setup :clean_secrets

  setup do
    seeded = seed!()
    Ontic.TestEnv.put(Watches, ready: true)
    Ontic.TestEnv.put(Events, providers: %{"sentry" => Sentry})
    {:ok, thread} = Threads.create(seeded.triage, %{title: "Release"}, by: :owner)
    {:ok, session: session!(seeded.pm, %{thread_id: thread.id})}
  end

  @at ~U[2026-12-29 09:00:00Z]
  defp at(seconds), do: DateTime.add(@at, seconds)

  defp back(issue, at),
    do: Map.merge(issue, %{"substatus" => "regressed", "lastSeen" => DateTime.to_iso8601(at)})

  # A subscription that has had its silent start.
  defp active!(session, filter \\ %{}) do
    [account] = Sentry.accounts(:work)
    {:ok, _source} = Events.connect("sentry", account, :work)
    {:ok, subscription} = Events.subscribe(session, %{"provider" => "sentry", "filter" => filter})
    :ok = Events.read(subscription.source_id)
    subscription = Repo.reload!(subscription)
    assert subscription.status == :active
    subscription
  end

  defp heard(subscription, issues, opts \\ []) do
    put!([issues: issues] ++ opts)
    Events.read(subscription.source_id)

    Repo.all(
      from m in Match,
        join: r in assoc(m, :record),
        where: m.subscription_id == ^subscription.id,
        order_by: r.key,
        select: r.key
    )
  end

  @tag spec: "ontic.events.sentry"
  test "the list of projects says that it is not whole, and an empty one says nothing" do
    put!(issues: [issue(1, @at)])
    [account] = Sentry.accounts(:work)
    {:ok, source} = Events.connect("sentry", account, :work)

    assert %{resources: [_project], left_out: "Only projects with recent issues" <> _} =
             Events.choices(source)

    put!(issues: [])
    assert %{resources: [], left_out: nil} = Events.choices(source)
  end

  @tag spec: "ontic.events.sentry"
  test "a new issue is told once, with its project, short id, time and link", ctx do
    put!(issues: [issue(1, @at)])
    subscription = active!(ctx.session)
    issues = [issue(2, at(60)), issue(1, @at)]
    assert heard(subscription, issues) == ["issue:2:created"]
    assert heard(subscription, issues) == ["issue:2:created"]

    record = Repo.get_by!(Record, key: "issue:2:created")

    assert %{kind: "issue.created", resource: "checkout-api", subject: "CHECKOUT-2"} = record
    assert %{actor: nil, outside: true, url: "https://sentry.test/issues/2/"} = record
    assert DateTime.compare(record.at, at(60)) == :eq
  end

  @tag spec: "ontic.events.sentry"
  test "an old issue is not new when Sentry cuts its first time to the last 90 days", ctx do
    put!(issues: [issue(1, @at)])
    subscription = active!(ctx.session)
    long_ago = %{"lifetime" => %{"firstSeen" => DateTime.to_iso8601(at(-300 * 86_400))}}
    issues = [issue(3, at(70)), issue(2, at(60), long_ago), issue(1, @at)]
    assert heard(subscription, issues) == ["issue:3:created"]
  end

  # Whatever Sentry's clock says, only its own times are compared.
  for hours <- [-5, 5] do
    @tag spec: "ontic.events.sentry"
    test "the first read is silent and the next misses nothing, #{hours} hours off", ctx do
      now = DateTime.add(DateTime.utc_now(:second), unquote(hours), :hour)
      ago = &DateTime.add(now, -&1)
      old = [issue(1, ago.(30)), issue(2, ago.(90)), issue(3, ago.(600))]
      put!(issues: old)
      subscription = active!(ctx.session)
      assert heard(subscription, old) == []

      # 4 came late, with a time below the newest one of the first read.
      late = [issue(4, ago.(100)), issue(5, ago.(0)) | old]
      assert heard(subscription, late) == ["issue:4:created", "issue:5:created"]
    end
  end

  @tag spec: "ontic.events.home"
  test "another login goes on from a cursor in the middle of a read, with nothing told twice",
       ctx do
    put!(issues: [issue(1, @at)])
    subscription = active!(ctx.session)
    issues = for n <- 1..250, do: issue(n, at(n))
    put!(issues: issues)
    source = Repo.get!(Source, subscription.source_id)
    account = Map.take(source, [:workspace, :login])
    assert {:ok, %{cursor: %{"next" => _} = middle}} = Sentry.read(account, [%{}], source.cursor)

    again = Sentry.restart(middle)
    assert again |> Map.keys() |> Enum.sort() == ["regressed", "seen", "since"]
    Repo.update_all(from(s in Source, where: s.id == ^source.id), set: [cursor: again])
    assert length(heard(subscription, issues)) == 249
  end

  @tag spec: "ontic.events.sentry"
  test "an issue that stays the newest one for weeks is not new again", ctx do
    put!(issues: [])
    subscription = active!(ctx.session)
    assert heard(subscription, [issue(1, @at)]) == ["issue:1:created"]
    Repo.delete_all(Record)
    assert heard(subscription, [issue(1, @at)]) == []
  end

  @tag spec: "ontic.events.sentry"
  test "many new issues come page by page, also when a page failed between", ctx do
    put!(issues: [issue(1, @at)])
    subscription = active!(ctx.session)
    issues = for id <- 1..5, do: issue(id, at(id * 600))
    issues = [issue(1, @at) | tl(issues)]

    source = Repo.get!(Source, subscription.source_id)
    put!(issues: issues, page: 2)
    account = Map.take(source, [:workspace, :login])
    {:ok, page} = Sentry.read(account, [], source.cursor)
    assert Enum.map(page.events, & &1.key) == ["issue:5:created", "issue:4:created"]
    put!(issues: issues, answer: {:error, {:refused, "upstream_unavailable", "Not now."}})
    assert Sentry.read(account, [], page.cursor) == {:error, "Not now."}

    # One more came meanwhile. The read that goes on leaves it to the next.
    issues = [issue(6, at(6 * 600)) | issues]
    Repo.update!(Ecto.Changeset.change(source, cursor: page.cursor))
    assert ["issue:2:created", "issue:3:created" | _] = heard(subscription, issues, page: 2)
    assert "issue:6:created" in heard(subscription, issues, page: 2)
  end

  @tag spec: "ontic.events.sentry"
  test "an issue that comes back is told each time it does, and not while it stays", ctx do
    [one, two, three] = for id <- 1..3, do: issue(id, at(id))
    put!(issues: [back(one, at(100)), two, three], page: 1)
    subscription = active!(ctx.session, %{"kinds" => ["issue.regressed"]})

    first = "issue:2:regressed:#{DateTime.to_iso8601(at(200))}"

    assert heard(subscription, [back(one, at(300)), back(two, at(200)), three], page: 1) == [
             first
           ]

    assert heard(subscription, [back(one, at(300)), back(two, at(400)), three], page: 1) == [
             first
           ]

    assert heard(subscription, [one, two, three]) == [first]

    again = "issue:2:regressed:#{DateTime.to_iso8601(at(500))}"
    assert heard(subscription, [one, back(two, at(500)), three]) == [first, again]
  end

  @tag spec: "ontic.events.sentry"
  test "a filter takes a project, a short id or a word of the title", ctx do
    put!(issues: [])
    other = %{"project" => %{"slug" => "billing"}, "title" => "Disk is full"}
    project = active!(ctx.session, %{"resources" => ["billing"]})
    word = active!(ctx.session, %{"text_any" => ["timeout"]})
    short = active!(ctx.session, %{"subjects" => ["CHECKOUT-2"]})
    issues = [issue(1, @at), issue(2, at(1), other)]
    assert heard(project, issues) == ["issue:2:created"]
    assert heard(word, issues) == ["issue:1:created"]
    assert heard(short, issues) == ["issue:2:created"]
    refute "actors" in Sentry.fields()

    assert Sentry.resources(%{workspace: "sentry.test/northstar", login: "sentry"}) ==
             {:ok, ["billing", "checkout-api"]}

    for kind <- Sentry.kinds(), do: assert(Sentry.kind_words(kind))
  end

  @tag spec: "ontic.events.outside_text"
  test "the message never holds the title, also when a filter found its word there", ctx do
    put!(issues: [])
    subscription = active!(ctx.session, %{"text_any" => ["timeout"]})
    heard(subscription, [issue(1, @at)])
    record = Repo.get_by!(Record, key: "issue:1:created")
    assert record.text == "Timeout for card 4242"
    text = Message.text("sub-1", :wake, [record])

    assert text =~
             "> 2026-12-29 09:00 UTC, issue.created, about CHECKOUT-1, in checkout-api\n> https://sentry.test/issues/1/"

    refute text =~ "4242"
    refute text =~ "Timeout"
    refute text =~ "someone outside"
  end

  @tag spec: "ontic.events.mcpd"
  test "a login that needs a sign-in keeps its place and says so", ctx do
    put!(issues: [issue(1, @at)])
    subscription = active!(ctx.session)
    cursor = Repo.get!(Source, subscription.source_id).cursor

    refused = {:error, {:refused, "needs_sign_in", "sentry needs a login"}}
    assert heard(subscription, [], answer: refused) == []
    source = Repo.get!(Source, subscription.source_id)
    assert source.error =~ "Sentry needs a sign-in on #{Ontic.Instances.name()}."
    assert source.cursor == cursor

    assert heard(subscription, [issue(2, at(5)), issue(1, @at)]) == ["issue:2:created"]
    assert Repo.get!(Source, subscription.source_id).error == nil
  end

  # mcpd forgets the login when it restarts, and gets it back when a person is there.
  @tag spec: "ontic.events.mcpd"
  test "hours without a sign-in lose nothing, and the read after them is not silent", ctx do
    [one, two] = [issue(1, @at), issue(2, at(1))]
    put!(issues: [two, one], page: 2)
    subscription = active!(ctx.session)
    refused = {:error, {:refused, "needs_sign_in", "sentry needs a login"}}
    for _minute <- 1..20, do: assert(heard(subscription, [], answer: refused) == [])
    assert Repo.reload!(subscription).status == :active

    new = for id <- 3..7, do: issue(id, at(id * 3600))
    returned = back(one, at(4 * 3600))
    keys = heard(subscription, [returned, two | new], page: 2)
    assert ["issue:1:regressed:" <> _ | created] = keys
    assert created == for(id <- 3..7, do: "issue:#{id}:created")
    assert Repo.get!(Source, subscription.source_id).error == nil
    assert heard(subscription, [returned, two | new], page: 2) == keys
  end

  @tag spec: "ontic.events.mcpd"
  test "a pause the service asked for is kept", ctx do
    put!(issues: [])
    subscription = active!(ctx.session)
    heard(subscription, [], answer: {:error, {:wait, 90, "slow down"}})
    source = Repo.get!(Source, subscription.source_id)
    assert source.error == "Sentry asked for a pause."
    assert DateTime.diff(source.wait_until, DateTime.utc_now()) in 80..90
  end

  @tag spec: "ontic.events.mcpd"
  test "a mount that belongs to another workspace now is not read on", ctx do
    put!(issues: [issue(1, @at)])
    subscription = active!(ctx.session)
    assert heard(subscription, [issue(9, at(9))], tenant: "sentry.test/other") == []
    assert Repo.get!(Source, subscription.source_id).error =~ "belongs to sentry.test/other now"
  end

  @tag spec: "ontic.events.mcpd"
  test "a mount that cannot be read is listed with the reason, and refused", ctx do
    put!(issues: [], mounts: [%{ready() | "state" => "needs_sign_in", "tenant_id" => nil}])

    why =
      "Sentry needs a sign-in on #{Ontic.Instances.name()}. Unlock 1Password there, then run mcpd-ctl creds retry sentry && mcpd-ctl creds warm sentry in a terminal. If that does not help, see docs/new-machine.md in mcpd."

    assert [%{login: "sentry", workspace: nil, error: ^why}] = Sentry.accounts(:work)
    assert Sentry.accounts(:personal) == []
    {:ok, target} = Watches.target(ctx.session)
    assert [%{provider: "sentry", error: ^why}] = Events.available(target)

    for wish <- [%{}, %{"workspace" => "sentry.test/northstar"}] do
      assert Events.subscribe(ctx.session, Map.put(wish, "provider", "sentry")) == {:error, why}
    end

    down = %{ready() | "state" => "unavailable", "tenant_id" => nil}

    put!(
      issues: [],
      mounts: [ready(), Map.put(down, "mount", "sentry-eu"), %{ready() | "provider" => "other"}]
    )

    assert [%{workspace: "sentry.test/northstar"} = fine, %{error: "mcpd cannot" <> _}] =
             Mcpd.accounts("sentry")

    refute Map.has_key?(fine, :error)

    assert {:error, words} = Events.subscribe(ctx.session, %{"provider" => "sentry"})
    assert words =~ "sentry.test/northstar / sentry"
    assert words =~ "sentry-eu"
  end

  @tag spec: "ontic.events.mcpd"
  test "without a login it says what is missing and the step that helps" do
    put!(issues: [])
    assert Sentry.missing() == nil
    put!(issues: [], mounts: [])
    assert {:absent, "mcpd has no mount for Sentry" <> _} = Sentry.missing()
    put!(issues: [], probe: {:error, {:failing, "econnrefused"}})
    assert {:failing, "mcpd does not answer" <> _} = Sentry.missing()
    assert [%{missing: {:failing, _why}, logins: []}] = sentry_alone()

    for {code, words} <- [
          {"auth_failed", "refused this login"},
          {"credential_unavailable", "creds warm sentry"},
          {"mount_disabled", "Turn it on there"},
          {"not_configured", "Complete it"},
          {"upstream_unavailable", "in a minute"},
          {nil, "Ask again"}
        ] do
      off = %{ready() | "state" => "unavailable", "tenant_id" => nil}
      put!(issues: [], mounts: [Map.put(off, "error_code", code)])
      assert [%{workspace: nil, error: why}] = Sentry.accounts(:work)
      assert why =~ words
    end
  end

  defp sentry_alone, do: Enum.filter(Events.services(), &(&1.provider == "sentry"))

  @tag spec: "ontic.events.mcpd"
  test "a service is offered once mcpd has shown it, and asked for at most now and then" do
    put!(issues: [], mounts: [])
    refute Events.offered?()
    assert_receive :probed
    refute Events.offered?()
    refute_received :probed
    refute Mcpd.here?("sentry")

    put!(issues: [])
    assert [_] = Mcpd.accounts("sentry")
    assert Events.offered?()
    refute Mcpd.here?("harbor")
    eventually(fn -> Events.offered?() end, 100)
  end
end
