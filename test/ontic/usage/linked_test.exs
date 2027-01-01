defmodule Ontic.Usage.LinkedTest do
  # What was used on a linked machine, in the tables of this one. The other machine is a stub
  # that answers with the rows each test gives it.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.usage.linked"

  alias Ontic.Fleet.Copies.Run
  alias Ontic.Fleet.{Protocol, Store}
  alias Ontic.{FleetStub, Instances, ToolsHelpers}
  alias Ontic.Usage.{Entries, Entry, Linked, LinkedMachine, LinkedSession, LinkedWork, WorkLinks}

  @annex "0199a000-0000-7000-8000-00000000000a"
  @attic "0199a000-0000-7000-8000-00000000000b"
  @at ~U[2027-01-05 10:00:00.000000Z]

  setup do
    ToolsHelpers.clean_secrets(%{})
    s = ToolsHelpers.seed!()
    FleetStub.use_stub!()
    there = start_supervised!({Agent, fn -> %{} end})
    :ok = Agent.update(there, fn _ -> page(%{}) end)
    online!("annex", there)
    %{pm: s.pm, there: there}
  end

  defp online!(name, there, domains \\ [:work, :personal]) do
    test = self()

    FleetStub.online!(name, %{"protocol_version" => Protocol.version()}, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      send(test, {:asked, conn.query_params})
      Plug.Conn.send_resp(conn, 200, Jason.encode!(Agent.get(there, & &1)))
    end)

    allow!(name, domains)
  end

  defp allow!(name, domains), do: Store.update(name, &%{&1 | allowed_domains: domains})

  defp page(fields) do
    Map.merge(
      %{
        machine: @annex,
        domains: ["work", "personal"],
        entries: [],
        links: [],
        sessions: [],
        mark: %{at: @at, id: "z", link: nil},
        more: false
      },
      fields
    )
  end

  defp has!(c, fields), do: Agent.update(c.there, fn _ -> page(fields) end)

  defp session(id, domain \\ "work", more \\ %{}) do
    base = %{id: id, domain: domain, kind: "chat", project_slug: "harbor", ticket_ref: "app-1"}
    Map.merge(base, more)
  end

  defp entry(id, session, usd, more \\ %{}) do
    Map.merge(
      %{
        id: id,
        session_id: session,
        bucket_at: @at,
        harness: "claude",
        domain: "work",
        turns: 1,
        input: 5,
        reported_usd: usd,
        updated_at: @at
      },
      more
    )
  end

  defp uuid, do: Ecto.UUID.generate(version: 7)

  defp kept do
    from(e in Entry, order_by: e.id, select: {e.id, e.machine, e.reported_usd}) |> Repo.all()
  end

  test "a row comes with its session and its pull request, and coming again it is one row", c do
    id = uuid()
    link = %{id: uuid(), session_id: id, repo_slug: "harbor/quay", pr_number: 4, at: @at}
    links = [Map.put(link, :event, "opened")]
    rows = %{entries: [entry("e1", id, 2.0)], sessions: [session(id)], links: links}
    has!(c, rows)

    assert Linked.run("annex") == {:ok, 1}
    has!(c, %{rows | entries: [entry("e1", id, 3.5, %{turns: 2})]})
    assert Linked.run("annex") == {:ok, 1}

    assert [%Entry{machine: @annex, linked_session_id: ^id, session_id: nil} = e] =
             Repo.all(Entry)

    assert {e.turns, e.input, e.reported_usd, e.updated_at} == {2, 5, 3.5, @at}
    assert [%{ticket_ref: "app-1", project_slug: "harbor"}] = Repo.all(LinkedSession)
    assert [%{pull: {"harbor/quay", 4}}] = [id] |> WorkLinks.log() |> WorkLinks.spans()
  end

  test "it goes on ten minutes before its mark, and from the start for a new domain", c do
    link = uuid()
    has!(c, %{mark: %{at: @at, id: "z", link: link}})
    allow!("annex", [:work])
    assert Linked.run("annex") == {:ok, 0}
    assert_received {:asked, %{"who" => "true"}}
    assert_received {:asked, first}
    assert first == %{}

    assert Linked.run("annex") == {:ok, 0}
    assert_received {:asked, %{"who" => "true"}}
    assert_received {:asked, %{"at" => "2027-01-05T09:50:00.000000Z", "link" => earlier}}
    <<now::48, _::80>> = Ecto.UUID.dump!(link)
    <<then::48, 0::80>> = Ecto.UUID.dump!(earlier)
    assert now - then == 600_000

    allow!("annex", [:work, :personal])
    assert Linked.run("annex") == {:ok, 0}
    assert_received {:asked, %{"who" => "true"}}
    assert_received {:asked, again}
    assert again == %{}
  end

  test "a row from a link takes the place of no own row and of no third machine's", c do
    own = ToolsHelpers.session!(c.pm)
    Entries.add!(own, %{"input" => 10, "cost_usd" => 1.0}, @at)
    [mine] = Repo.all(Entry)
    other = uuid()
    third = %Entry{id: "third", machine: @attic, bucket_at: @at, harness: "claude"}
    Repo.insert!(%{third | reported_usd: 7.0})

    rows = [entry(mine.id, own.id, 99.0), entry("third", other, 99.0), entry("new", other, 4.0)]
    has!(c, %{entries: rows, sessions: [session(own.id), session(other)]})
    assert {:ok, 3} = Linked.run("annex")

    assert Enum.sort(kept()) ==
             Enum.sort([{mine.id, nil, 1.0}, {"new", @annex, 4.0}, {"third", @attic, 7.0}])
  end

  test "a thread that moved counts on each machine only what ran there", c do
    # The move makes a new session here for the same conversation (Ontic.Threads.AwayTest).
    here = ToolsHelpers.session!(c.pm, %{harness: :claude, harness_session_id: "talk"})
    Entries.add!(here, %{"input" => 10, "cost_usd" => 1.0}, @at)
    there = uuid()
    rows = [entry("e1", there, 2.0, %{source_session_id: "talk", bucket_at: Entries.bucket(@at)})]
    has!(c, %{entries: rows, sessions: [session(there)]})

    for _again <- 1..2, do: assert({:ok, 1} = Linked.run("annex"))

    assert Enum.sort(for {_id, machine, usd} <- kept(), do: {machine, usd}) == [
             {nil, 1.0},
             {@annex, 2.0}
           ]
  end

  test "a machine with a new name, or linked anew under another, counts once", c do
    id = uuid()
    has!(c, %{entries: [entry("e1", id, 2.0)], sessions: [session(id)]})
    assert {:ok, 1} = Linked.run("annex")

    online!("boathouse", c.there)
    assert {:ok, 1} = Linked.run("boathouse")
    assert kept() == [{"e1", @annex, 2.0}]
    assert [%{id: @annex, name: "boathouse"}] = Repo.all(LinkedMachine)
  end

  test "an install that was copied from this one gives nothing", c do
    has!(c, %{machine: Instances.local!().id, entries: [entry("e1", nil, 2.0)]})
    assert Linked.run("annex") == {:error, :skipped}
    assert kept() == []
  end

  describe "the domains of a link" do
    setup c do
      [work, home, mixed, other] = for _ <- 1..4, do: uuid()
      personal = %{domain: "personal"}

      rows = [
        entry("home", home, 1.0, personal),
        entry("left", nil, 1.0, personal),
        entry("mixed", mixed, 1.0),
        entry("work", work, 1.0)
      ]

      links = [
        %{id: uuid(), session_id: home, repo_slug: "a/b", pr_number: 1, event: "opened", at: @at}
      ]

      sessions = [session(work), session(home, "personal"), session(mixed, nil)]
      has!(c, %{entries: rows, links: links, sessions: sessions})
      Repo.insert!(%LinkedSession{id: other, machine: @attic, domain: "personal"})
      third = %Entry{id: "attic", machine: @attic, bucket_at: @at, harness: "claude"}
      Repo.insert!(%{third | linked_session_id: other, domain: "personal"})
      :ok
    end

    defp ids, do: for({id, _machine, _usd} <- kept(), do: id)

    test "a lost one takes only what came of it from that machine", c do
      assert {:ok, 4} = Linked.run("annex")
      assert ids() == ~w(attic home left mixed work)
      own = ToolsHelpers.session!(c.pm, %{domain: :personal})
      Entries.add!(own, %{"input" => 1}, @at)

      allow!("annex", [:work])
      has!(c, %{})
      assert {:ok, 0} = Linked.run("annex")

      assert ids() -- ["attic", "work"] ==
               for(e <- Repo.all(Entry), e.session_id == own.id, do: e.id)

      assert Enum.sort(for s <- Repo.all(LinkedSession), do: s.domain) == ["personal", "work"]
      assert Repo.all(LinkedWork) == []
    end

    test "the other machine's entry counts as much as the one here", c do
      assert {:ok, 4} = Linked.run("annex")
      has!(c, %{domains: ["personal"]})
      assert {:ok, 0} = Linked.run("annex")
      assert ids() == ~w(attic home left)
    end

    test "what does not belong to the link is not kept, whoever sends it" do
      allow!("annex", [:work])
      assert {:ok, 4} = Linked.run("annex")
      assert ids() == ~w(attic work)
      assert Repo.all(LinkedWork) == []
    end

    test "a link that ends, or is away, deletes nothing" do
      assert {:ok, 4} = Linked.run("annex")
      Store.update("annex", &%{&1 | status: :offline})
      assert Linked.run("annex") == {:error, :skipped}
      Store.replace([])
      assert Linked.run("annex") == {:error, :skipped}
      assert ids() == ~w(attic home left mixed work)
      assert [%{name: "annex"}] = Repo.all(LinkedMachine)
    end
  end

  test "rows that cannot be read are left out, and a bad answer is an error", c do
    id = uuid()

    bad = [
      %{id: "no-time"},
      entry("below", id, 1.0, %{input: -1}),
      "text",
      entry("good", id, 1.0)
    ]

    has!(c, %{entries: bad, sessions: [session(id), %{id: "no-uuid"}]})
    assert {:ok, 4} = Linked.run("annex")
    assert [{"good", _, _}] = kept()

    has!(c, %{entries: "all"})
    assert {:error, "annex sent an answer Ontic could not read."} = Linked.run("annex")
  end

  test "a run with a machine that is not temporary takes what it used, and an older one is left",
       c do
    id = uuid()
    has!(c, %{entries: [entry("e1", id, 2.0)], sessions: [session(id)]})
    assert Run.run("annex", []) == {:error, :skipped}
    assert [{"e1", @annex, 2.0}] = kept()

    # As is one that only connects to this machine.
    Store.update("annex", &Map.merge(&1, %{line: true, they_connect: true}))
    has!(c, %{entries: [entry("e2", id, 2.0)], sessions: [session(id)]})
    assert Linked.run("annex") == {:ok, 1}

    Store.update("annex", &put_in(&1.snapshot["protocol_version"], 16))
    assert Linked.run("annex") == {:error, :skipped}
  end

  @tag spec: "ontic.usage.filled_once"
  test "counting old turns again leaves the rows of other machines", c do
    id = uuid()
    has!(c, %{entries: [entry("e1", id, 2.0, %{filled: true})], sessions: [session(id)]})
    assert {:ok, 1} = Linked.run("annex")
    Entries.unfill!()
    assert [{"e1", @annex, 2.0}] = kept()
  end
end
