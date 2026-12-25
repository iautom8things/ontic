defmodule Ontic.Search.IndexTest do
  # The full text tables of a SQLite file with the whole schema, whichever
  # database the build is for.
  use ExUnit.Case, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.platform.sqlite_search_tables"

  alias Ontic.Ledger.Triggers
  alias Ontic.Search.{Index, Trigram}
  alias Ontic.{SearchTerms, SqliteRepo}

  defmodule Sqlite do
    use Ontic.SqliteRepo
  end

  @now "2026-12-25T00:00:00.000000Z"

  setup_all do
    dir = Ontic.TestTmp.dir!("sqlite")
    SqliteRepo.migrate!(Sqlite, Path.join(dir, "new.db"))

    {:ok, pid} =
      Sqlite.start_link(database: Path.join(dir, "new.db"), pool: Ontic.Repo.Pool, log: false)

    # The rows may still sit in the file beside it, so a plain copy could miss them.
    write!("VACUUM INTO ?", [Path.join(dir, "copy.db")])
    Supervisor.stop(pid)
    %{new: Path.join(dir, "copy.db")}
  end

  setup %{new: new} do
    path = Path.join(Ontic.TestTmp.dir!("sqlite"), "test.db")
    File.cp!(new, path)
    SqliteRepo.open!(Sqlite, path)
    :ok
  end

  defp write!(sql, args \\ []), do: Sqlite.query!(sql, args, write: true)

  # Rows of tables under the ledger need a change to write them.
  defp ledgered!(fun) do
    Sqlite.transaction(fn ->
      id = Ecto.UUID.generate(version: 7)
      Sqlite.insert_all("changes", [%{id: id, actor_kind: "system", actor_id: "test", at: @now}])
      write!("UPDATE current_change SET change_id = ?", [id])
      result = fun.()
      write!("UPDATE current_change SET change_id = NULL")
      result
    end)
  end

  defp agent!(name) do
    id = Ecto.UUID.generate()

    ledgered!(fn ->
      Sqlite.insert_all("agents", [
        %{
          id: id,
          slug: name,
          name: name,
          kind: "chat",
          version: 1,
          inserted_at: @now,
          updated_at: @now
        }
      ])
    end)

    id
  end

  defp thread!(agent, title, id \\ Ecto.UUID.generate(), opts \\ []) do
    row = %{
      id: id,
      agent_id: agent,
      title: title,
      harness: "claude",
      profile: "main",
      permission: "ask",
      inserted_at: @now,
      updated_at: @now
    }

    Sqlite.insert_all("threads", [row], opts)
    id
  end

  defp terms, do: SearchTerms.read(Sqlite)

  defp assert_equal! do
    terms = terms()
    assert terms == SearchTerms.refilled(Sqlite)
    terms
  end

  defp found(table, match) do
    sql = "SELECT rowid FROM search_#{table} WHERE search_#{table} MATCH ?"
    List.flatten(Sqlite.query!(sql, [match]).rows)
  end

  test "an insert, an update and a rollback leave each index equal to its table" do
    agent = agent!("Quokka Keeper")
    thread = thread!(agent, "Rotate — the “ledger” token")

    assert [place] = found("threads_words", "rotate")
    assert [^place] = found("threads_grams", ~s("led"))
    assert_equal!()

    Sqlite.query!(
      "UPDATE threads SET title = 'Ship it', description = 'Wombat' WHERE id = ?",
      [thread],
      write: true
    )

    assert found("threads_words", "rotate") == []
    assert [^place] = found("threads_words", "wombat")

    before = assert_equal!()

    assert {:error, :stop} =
             Sqlite.transaction(fn ->
               write!("UPDATE threads SET title = 'Never'")
               thread!(agent, "Gone")
               Sqlite.rollback(:stop)
             end)

    assert terms() == before
  end

  test "a REPLACE, a cascade and a delete take a row's old words along" do
    agent = agent!("Quokka")
    kept = thread!(agent, "Kept bilby")
    first = thread!(agent, "First numbat")
    write!("CREATE TABLE owners (id TEXT PRIMARY KEY)")

    write!("UPDATE threads SET title = 'Second dunnart' WHERE id = ?", [first])
    thread!(agent, "Third quoll", first, on_conflict: :nothing)

    replaced =
      "INSERT OR REPLACE INTO threads (id, agent_id, title, harness, profile, permission, inserted_at, updated_at) "

    write!(
      replaced <>
        "SELECT id, agent_id, 'Fourth kowari', harness, profile, permission, inserted_at, updated_at FROM threads WHERE id = ?",
      [first]
    )

    assert found("threads_words", "numbat OR dunnart OR quoll") == []
    assert [_] = found("threads_words", "kowari")
    assert_equal!()

    # Threads have no parent that takes them along, so give them one here.
    write!("ALTER TABLE threads ADD COLUMN owner_id TEXT REFERENCES owners(id) ON DELETE CASCADE")
    write!("INSERT INTO owners VALUES ('one')")
    write!("UPDATE threads SET owner_id = 'one' WHERE id = ?", [first])
    write!("DELETE FROM owners")
    assert found("threads_words", "kowari") == []
    assert [_] = found("threads_words", "bilby")
    assert_equal!()

    write!("DELETE FROM threads WHERE id = ?", [kept])
    assert terms()["search_threads_grams"] == []
  end

  test "a refresh with nothing to do writes nothing, and a lost trigger fills the table again" do
    agent = agent!("Quokka")
    thread!(agent, "Rotate the token")
    test = self()

    :telemetry.attach(
      {__MODULE__, test},
      [:ontic, :search, :index_test, :sqlite, :query],
      fn _event, _times, %{query: sql}, _config -> send(test, {:sql, sql}) end,
      nil
    )

    before = terms()
    flush()
    Index.refresh!(Sqlite)
    assert ["SELECT name, sql FROM sqlite_master" <> _] = flush()

    # Rows written with no trigger to see them, as a migration may.
    write!("DROP TRIGGER search_threads_insert")
    thread!(agent, "Unseen bilby")
    assert terms() == before
    flush()
    Index.refresh!(Sqlite)
    assert Enum.count(flush(), &String.starts_with?(&1, "CREATE VIRTUAL TABLE")) == 2
    assert [_] = found("threads_words", "bilby")
    :telemetry.detach({__MODULE__, test})
  end

  test "a table whose definition changed is made again, and one no longer wanted goes" do
    agent = agent!("Quokka")
    thread!(agent, "Rotate the token")
    before = terms()

    write!("DROP TABLE search_threads_words")
    write!("CREATE VIRTUAL TABLE search_threads_words USING fts5(old)")
    write!("CREATE VIRTUAL TABLE search_gone_words USING fts5(old)")

    write!(
      "CREATE TRIGGER search_gone_insert AFTER INSERT ON owners_x BEGIN SELECT 1; END"
      |> String.replace("owners_x", "sources")
    )

    Triggers.refresh!(Sqlite)

    assert terms() == before

    assert [] =
             Sqlite.query!("SELECT name FROM sqlite_master WHERE name GLOB 'search_gone*'").rows
  end

  test "a VACUUM keeps each index on its rows" do
    agent = agent!("Quokka")
    ids = for n <- 1..20, do: thread!(agent, "Bilby #{n}")
    for id <- Enum.take_every(ids, 3), do: write!("DELETE FROM threads WHERE id = ?", [id])
    before = terms()

    write!("VACUUM")
    assert terms() == before
    assert_equal!()

    copy = Path.join(Ontic.TestTmp.dir!("sqlite"), "copy.db")
    write!("VACUUM INTO ?", [copy])
    stop_supervised!(Sqlite)
    SqliteRepo.open!(Sqlite, copy)
    assert terms() == before
  end

  test "SQLite breaks a text into the words Elixir does" do
    for text <- [
          "Foo-bar, CAFÉ don’t",
          "a — b…c • ＃1 🚀launch ½ x²",
          "it's (v2.1) /srv/app_one",
          String.duplicate("ünder ✓ ", 60),
          "",
          "\t\n",
          "日本語、テスト"
        ] do
      spread = spread(text)
      assert spread == Index.spread(text)
      assert Trigram.trigrams(spread) == Trigram.trigrams(text)

      assert for(
               <<_::binary>> = gram <- Trigram.trigrams(text),
               not String.contains?(String.downcase(spread), gram),
               do: gram
             ) == []
    end

    for range <- Index.breaks(), code <- range, do: refute(<<code::utf8>> =~ ~r/[\p{L}\p{N}]/u)
  end

  test "a long text outside ASCII is cut in parts only once" do
    # As long as the blocks it is cut in, and longer.
    for text <- [String.duplicate("日本語、", 2_500), String.duplicate("Ship it 🚀 now, ", 3_000)],
        do: assert(spread(text) == Index.spread(text))

    # Cut again for each letter, a text of 80,000 characters takes 20 seconds.
    %{rows: plan} =
      Sqlite.query!(
        "EXPLAIN QUERY PLAN SELECT #{Index.spread_sql("t.text")} FROM (SELECT '—' AS text) t"
      )

    assert Enum.any?(plan, &(List.last(&1) == "MATERIALIZE parts"))
  end

  defp spread(text) do
    sql = "SELECT #{Index.spread_sql("t.text")} FROM (SELECT ? AS text) t"
    %{rows: [[spread]]} = Sqlite.query!(sql, [text])
    spread
  end

  defp flush(found \\ []) do
    receive do
      {:sql, sql} -> flush([sql | found])
    after
      0 -> Enum.reverse(found)
    end
  end
end
