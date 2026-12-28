defmodule Ontic.Search.SearchTest do
  # What a search finds on either database: any text is safe to look for, whole
  # words in the palette and near spellings in the ontology, short and accented
  # words, and nothing Personal in a work session.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  alias Ontic.{Agents, Ledger, Ontology, Projects, Search, SearchTerms, Threads}
  alias Ontic.Workers.Worker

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

  defp agent!(name, project) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: String.replace(String.downcase(name), " ", "-"),
        name: name,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask,
        kind: :chat,
        project_id: project.id
      })

    agent
  end

  defp thread!(agent, title, opts \\ []) do
    row = %Threads.Thread{
      agent_id: agent.id,
      title: title,
      harness: :claude,
      profile: "work",
      permission: :ask
    }

    Repo.insert!(struct!(row, opts))
  end

  defp worker!(title, ref) do
    {:ok, worker} =
      Ledger.transact(:owner, "Add a worker for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: title,
           board: "harbor",
           repo: "owner/repo",
           status: :started,
           worktree: "/w/tree-of-" <> ref,
           started_at: DateTime.utc_now()
         })}
      end)

    worker
  end

  defp threads(q, opts \\ []) do
    for found <- Search.search(q, [only: [:threads]] ++ opts).threads do
      case found do
        %{thread: thread} -> thread.title
        named -> Map.get(named, :title) || named.name
      end
    end
  end

  @tag spec: "ontic.ontology.req.search_matches_near_spellings"
  test "a slip in a word still finds a node and a fact in the ontology", %{work: work} do
    fact!(node!(work, "Quokka migration"), "Rotate the wombat token")

    assert [%{name: "Quokka migration"}] = Ontology.search("quoka migration").nodes
    assert values("wombt") == ["Rotate the wombat token"]
  end

  @tag spec: "ontic.ontology.req.search_whole_words"
  test "the palette finds whole words and the start of one, never a part or a likeness", %{
    work: work
  } do
    agent = agent!("Numbat Keeper", work)
    for title <- ["Card reader installed", "Stale prices"], do: thread!(agent, title)
    for n <- 1..3, do: worker!("Back up shelf #{n}", "shelf-#{n}")
    node = node!(work, "Night import")
    fact!(node, "nothing is paid twice")

    all = [only: [:threads, :projects, :agents, :facts, :sessions]]

    for q <- ["stalled", "backstop", "zzqxv nothing", "wombta", "umbat"] do
      found = Search.search(q, all)
      assert {q, found.threads, found.facts, found.agents} == {q, [], [], []}
    end

    worker!("Backstops of the wall", "wall-1")
    thread!(agent, "Put a backstop behind it")
    thread!(agent, "Backstop")
    thread!(agent, "Backstopping again")

    assert threads("backstop") ==
             [
               "Backstop",
               "Put a backstop behind it",
               "Backstopping again",
               "Backstops of the wall"
             ]

    # The page is cut after the best ones, whatever is newer.
    assert threads("backstop", limit: 1) == ["Backstop"]
    assert palette("nothing") == ["nothing is paid twice"]
    assert palette("paid noth") == ["nothing is paid twice"]
    # One word may stand in the value and one in the name of what it is about.
    assert palette("night twice") == ["nothing is paid twice"]

    # A whole word comes first, then the start of one, then what only an excerpt says.
    fact!(node, "Ferries leave at six")
    fact!(node, "The ferry leaves at noon")
    fact!(node, "Ferrying ends in May")
    fact!(node, "Cranes", [%{kind: :manual, locator: %{note: "n"}, excerpt: "by ferry"}])

    assert palette("ferr") |> List.last() == "Cranes"
    assert ["The ferry leaves at noon", "Ferrying" <> _ | _] = palette("ferry")
    assert List.last(palette("ferry")) == "Cranes"
  end

  @tag spec: "ontic.ontology.req.search_whole_words"
  test "ids, branches and paths are found by their parts", %{work: work} do
    agent = agent!("Numbat Keeper", work)
    thread!(agent, "Bilby rollout", worktree_branch: "fix/harbour-crane-9c1e")
    thread!(agent, "Potoroo", description: "Moves the ledger to the quay")
    worker!("Wombat check", "adhoc-dingo-check-3f2a")
    fact!(node!(work, "Loader"), "Read lib/harbour/loader_map.ex first")

    for q <- ["harbour", "crane", "9c1e", "harbour-crane", "fix/harbour", "numbat bilby"],
        do: assert({q, threads(q)} == {q, ["Bilby rollout"]})

    assert threads("quay") == ["Potoroo"]

    for q <- ["3f2a", "dingo", "adhoc-dingo", "tree-of-adhoc", "wombat 3f2a"],
        do: assert({q, threads(q)} == {q, ["Wombat check"]})

    for q <- ["loader_map.ex", "map", "harbour/loader", "lib/harbour/loader_map.ex"],
        do: assert({q, palette(q)} == {q, ["Read lib/harbour/loader_map.ex first"]})
  end

  @tag spec: "ontic.ontology.req.search_whole_words"
  test "the newest of many equal matches come first, whoever's thread they are", %{work: work} do
    [plain, named] = for name <- ["Harbor Keeper", "Bilby Keeper"], do: agent!(name, work).id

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

  @tag spec: "ontic.ontology.req.work_sessions_never_read_personal"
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
