defmodule Ontic.Search.SearchTest do
  # What a search finds on either database: any text is safe to look for, near
  # spellings, short and accented words, and nothing Personal in a work session.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  alias Ontic.{Agents, Ontology, Projects, Search, SearchTerms, Threads}
  alias Ontic.Search.Trigram

  setup {Ontic.ToolsHelpers, :clean_secrets}

  setup do
    {:ok, work} = Projects.create(:owner, %{name: "Harbor plans", domain: :work})
    {:ok, personal} = Projects.create(:owner, %{name: "Garden plans", domain: :personal})
    %{work: work, personal: personal}
  end

  defp node!(project, name) do
    {:ok, node} =
      Ontology.create_node(:owner, %{kind: "ticket", name: name, project_id: project.id})

    node
  end

  defp fact!(node, value, sources \\ []) do
    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: value,
        project_id: node.project_id,
        sources: sources
      })

    fact
  end

  defp values(q, opts \\ [as: {:agent, :work}]),
    do: Enum.map(Ontology.search(q, opts).facts, & &1.value)

  defp palette(q),
    do: for({fact, _project} <- Search.search(q, only: [:facts]).facts, do: fact.value)

  @hostile [
    ~s("),
    ~s(""),
    ~s("quokka),
    ~s(quokka" OR "x),
    "'",
    "*",
    "quok*",
    "-",
    "--",
    "-quokka",
    "quokka -ledger",
    ":",
    "name:quokka",
    "{label} : quokka",
    "^quokka",
    "NEAR",
    "NEAR(quokka ledger, 2)",
    "AND",
    "quokka AND",
    "NOT quokka",
    "OR",
    "(",
    ")(",
    "quokka + ledger",
    "\\",
    "%",
    "_",
    "\\%",
    "?",
    "?1",
    "$1",
    "[a-",
    "🚀",
    "—",
    "é",
    "हिन्दी",
    "हिन्दी - not -the",
    "தமிழ்",
    "น้ำ",
    "ខ្មែរ",
    "مُحَمَّد",
    "שָׁלוֹם",
    "3️⃣quokka",
    "\u19B0",
    "quokka \u1B44",
    # A mark with an upper case of its own.
    "a" <> String.duplicate("\u0345", 40),
    "\t",
    "a\nb",
    "; DROP TABLE nodes",
    String.duplicate("quokka ", 300),
    String.duplicate("%", 60)
  ]

  @tag spec: "ontic.ontology.req.search_any_text"
  test "no text is read as search syntax, and a blank one finds nothing", %{work: work} do
    node = node!(work, "Quokka ledger")
    fact!(node, "The quokka counts the ledger")

    # A word of the syntax is a word like any other.
    assert values("zebra OR quokka") == []
    assert values("quokka NOT ledger") == []
    assert values("ledger quokka") == ["The quokka counts the ledger"]

    # On Postgres a palette search lowers the near limit for the rest of a test,
    # so it comes last.
    for q <- @hostile do
      found = Search.search(q, only: [:threads, :projects, :agents, :facts, :sessions])
      assert is_list(found.facts)
      assert %{more: %{nodes: 0}} = Ontology.search(q, as: {:agent, :work}, limit: 500)
    end

    for blank <- ["", "  ", "\n"], do: assert(Search.search(blank).facts == [])
  end

  # Postgres refuses these as text.
  @tag skip: only(:sqlite)
  @tag spec: "ontic.ontology.req.search_any_text"
  test "SQLite takes text that is not valid or far too long", %{work: work} do
    fact!(node!(work, "Harbor"), "Quokka")

    for q <- [
          <<0>>,
          "a\0b",
          <<255>>,
          <<"quokka", 255>>,
          String.duplicate("a%", 60_000),
          "e" <> String.duplicate("\u0301", 60_000)
        ] do
      assert is_list(Search.search(q, only: [:threads, :projects, :facts, :sessions]).facts)
      assert is_list(values(q))
    end

    assert values(<<"quokka", 255>>) == ["Quokka"]
  end

  @tag spec: "ontic.ontology.req.search_any_text"
  test "marks in a text match themselves", %{work: work} do
    node = node!(work, "Quokka ledger")

    for value <- ["Half is 50% done", "Set snake_case names", "Read app/one-two"],
        do: fact!(node, value)

    assert values("%") == ["Half is 50% done"]
    assert values("_") == ["Set snake_case names"]
    assert values("/") == ["Read app/one-two"]
    assert values("p/one-t") == ["Read app/one-two"]
    assert palette("%") == ["Half is 50% done"]
  end

  @tag spec: "ontic.ontology.req.search_short_text"
  test "one and two letters find the words they are part of", %{work: work} do
    node = node!(work, "Harbor")
    for value <- ["Quokka", "Aqua", "Zebra"], do: fact!(node, value)

    assert Enum.sort(values("qu")) == ["Aqua", "Quokka"]
    assert values("q") |> Enum.sort() == ["Aqua", "Quokka"]
    # A word that starts with the text comes before one that holds it.
    assert hd(values("qu")) == "Quokka"
    assert palette("ZE") == ["Zebra"]
  end

  @tag spec: "ontic.ontology.req.search_short_text"
  test "accents count and letter case does not", %{work: work} do
    node = node!(work, "Harbor")
    for value <- ["Lunch at Café Zoë", "Lunch at the beach"], do: fact!(node, value)

    for q <- ["café", "CAFÉ", "zoë", "ZOË", "é", "Ë"] do
      assert values(q) == ["Lunch at Café Zoë"]
    end
  end

  @tag spec: "ontic.ontology.req.search_any_text"
  test "words with marks inside them find their rows", %{work: work} do
    node = node!(work, "Harbor")

    for value <- ["Teach हिन्दी at noon", "Ask مُحَمَّد about lunch", "Buy น้ำ today"],
        do: fact!(node, value)

    assert values("हिन्दी") == ["Teach हिन्दी at noon"]
    assert values("noon हिन्दी") == ["Teach हिन्दी at noon"]
    assert values("مُحَمَّد") == ["Ask مُحَمَّد about lunch"]
    assert values("น้ำ") == ["Buy น้ำ today"]
    assert palette("हिन्दी") == ["Teach हिन्दी at noon"]
  end

  # A Postgres database with the C locale folds only ASCII.
  @tag skip: only(:sqlite)
  @tag spec: "ontic.ontology.req.search_short_text"
  test "SQLite folds the case of letters outside ASCII in the text it searches", %{work: work} do
    node = node!(work, "Harbor")
    fact!(node, "Visit the ÉCOLE soon")

    for q <- ["école", "École", "éc", "é", "ÉCOL"],
        do: assert(values(q) == ["Visit the ÉCOLE soon"])
  end

  @tag spec: "ontic.ontology.req.search_matches_near_spellings"
  test "a slip in a word still finds a node, a fact, a thread and an agent", %{work: work} do
    fact!(node!(work, "Quokka migration"), "Rotate the wombat token")

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "numbat-keeper",
        name: "Numbat Keeper",
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask,
        kind: :chat,
        project_id: work.id
      })

    thread =
      Repo.insert!(%Threads.Thread{
        agent_id: agent.id,
        title: "Bilby rollout",
        harness: :claude,
        profile: "work",
        permission: :ask
      })

    assert [%{name: "Quokka migration"}] = Ontology.search("quoka migration").nodes
    assert values("wombt") == ["Rotate the wombat token"]
    assert palette("wombta") == ["Rotate the wombat token"]
    assert [%{thread: %{id: id}}] = Search.search("bilbi rollout", only: [:threads]).threads
    assert id == thread.id
    assert [%{id: found}] = Search.search("numbt", only: [:agents]).agents
    assert found == agent.id
  end

  @tag spec: "ontic.ontology.req.search_matches_near_spellings"
  test "the newest of many equal matches come first, whoever's thread they are", %{work: work} do
    [plain, named] =
      for name <- ["Harbor Keeper", "Bilby Keeper"] do
        {:ok, %{agent: agent}} =
          Agents.create(:owner, %{
            slug: String.replace(String.downcase(name), " ", "-"),
            name: name,
            kind: :chat,
            harness: :claude,
            model: "opus",
            profile: "work",
            permission: :ask,
            project_id: work.id
          })

        agent.id
      end

    # Threads of the second agent share the word with its name as well.
    start = ~U[2026-12-01 00:00:00.000000Z]

    rows =
      for n <- 1..500 do
        at = DateTime.add(start, n)

        %{
          id: Ecto.UUID.generate(version: 7),
          agent_id: if(rem(n, 2) == 0, do: plain, else: named),
          title: "Bilby rollout",
          harness: :claude,
          profile: "work",
          permission: :ask,
          inserted_at: at,
          updated_at: at
        }
      end

    Repo.insert_all(Threads.Thread, rows)
    newest = rows |> Enum.reverse() |> Enum.take(4) |> Enum.map(& &1.id)

    # The agent of that name comes first.
    found = Search.search("bilby", only: [:threads], limit: 5).threads
    assert for(%{thread: thread} <- found, do: thread.id) == newest
  end

  @tag skip: only(:sqlite)
  @tag spec: "ontic.ontology.req.search_matches_near_spellings"
  test "the palette's page is the best of all matches and reads few of them", %{work: work} do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "xyz",
        name: "Xyz",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask,
        project_id: work.id
      })

    # Few syllables, so most titles share trigrams with the text and few match it.
    :rand.seed(:exsss, {1, 2, 3})
    word = fn -> Enum.map_join(1..3, fn _ -> Enum.random(~w(ka ten ro bar el mi)) end) end
    start = ~U[2026-12-01 00:00:00.000000Z]

    rows =
      for n <- 1..3_000 do
        at = DateTime.add(start, n)

        %{
          id: Ecto.UUID.generate(version: 7),
          agent_id: agent.id,
          title: Enum.map_join(1..4, " ", fn _ -> word.() end),
          harness: :claude,
          profile: "work",
          permission: :ask,
          inserted_at: at,
          updated_at: at
        }
      end

    for some <- Enum.chunk_every(rows, 500), do: Repo.insert_all(Threads.Thread, some)
    test = self()

    :telemetry.attach(
      {__MODULE__, test},
      [:ontic, :repo, :query],
      fn _event, _times, %{query: sql, result: result}, _config ->
        with true <- self() == test and sql =~ "concat_ws(' ', t0.\"title\"",
             {:ok, %{num_rows: read}} <- result,
             do: send(test, {:read, read})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, test}) end)

    for q <- ["tenrok", "barroeel", "karomi elbar", "mikaten"] do
      best =
        for row <- rows,
            near = Trigram.word_similarity(q, row.title),
            near >= 0.4 or String.contains?(row.title, q),
            do: {Trigram.word_similarity(q, "#{row.title} Xyz"), row.inserted_at, row.id}

      best = best |> Enum.sort(:desc) |> Enum.take(5) |> Enum.map(&elem(&1, 2))
      found = Search.search(q, only: [:threads], limit: 5).threads
      assert for(%{thread: thread} <- found, do: thread.id) == best
      assert read() in 1..1_499
    end
  end

  defp read(sum \\ 0) do
    receive do
      {:read, read} -> read(sum + read)
    after
      0 -> sum
    end
  end

  @tag spec: "ontic.ontology.req.agent_domain_scope"
  test "Personal rows never reach a work session, nor take a work row's place", %{
    work: work,
    personal: personal
  } do
    # Each scores above the one work row.
    for n <- 1..40 do
      node = node!(personal, "Quokka ledger #{n}")
      fact!(node, "quokka ledger")

      if n == 1,
        do:
          fact!(node, "Wombat", [
            %{kind: :manual, locator: %{note: "n"}, excerpt: "quokka ledger"}
          ])
    end

    fact!(
      node!(work, "Weekly quokka and old ledger notes"),
      "The quokka went over the whole old ledger"
    )

    for q <- ["quokka ledger", "quoka", "quokka", "qu", "q"], limit <- [1, 5] do
      found = Ontology.search(q, as: {:agent, :work}, limit: limit)
      assert [%{name: "Weekly" <> _}] = found.nodes
      assert [%{value: "The quokka" <> _}] = found.facts
      assert found.more == %{nodes: 0, facts: 0}
      refute inspect(found, limit: :infinity) =~ personal.id
    end

    assert %{more: %{facts: more}} = Ontology.search("quokka", as: {:agent, :personal}, limit: 5)
    assert more >= 36

    # A pair is of one domain, and a work node's near names are work ones.
    near = Ontology.near_matches(project_id: work.id)
    assert Enum.all?(near, &(&1.a.domain == :work and &1.b.domain == :work))
  end

  @tag spec: "ontic.ontology.req.search_matches_near_spellings"
  test "an undo and an unmerge take their words out of the search again", %{work: work} do
    node = node!(work, "Harbor")
    old = fact!(node, "Use the wombat queue")

    {:ok, %{fact: new}} =
      Ontology.replace(:owner, old.id, %{value: "Use the bilby queue"}, %{
        kind: :manual,
        locator: %{note: "n"}
      })

    assert values("bilby") == ["Use the bilby queue"]
    assert values("wombat") == []
    {:ok, _} = Ontology.undo(:owner, change_of("facts", new.id))
    assert values("bilby") == []
    assert values("wombat") == ["Use the wombat queue"]

    [kept, folded] = [node!(work, "Numbat"), node!(work, "Potoroo")]
    {:ok, _} = Ontology.merge_nodes(:owner, kept.id, folded.id)
    assert [%{name: "Numbat"}] = Ontology.search("potoroo").nodes
    {:ok, _} = Ontology.unmerge(:owner, change_of("nodes", folded.id))
    assert [%{name: "Potoroo"}] = Ontology.search("potoroo").nodes

    if only(:sqlite) == false, do: assert(SearchTerms.read(Repo) == SearchTerms.refilled(Repo))
  end

  defp change_of(table, id) do
    Repo.one!(
      from r in "change_rows",
        where: r.table_name == ^table and r.row_id == ^id,
        order_by: [desc: r.at],
        limit: 1,
        select: type(r.change_id, Ecto.UUID)
    )
  end
end
