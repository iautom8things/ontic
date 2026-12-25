defmodule Ontic.Repo.DialectTest do
  # Holds the Postgres and the SQLite form of each Ontic.Repo.Dialect helper to
  # the same values. Each test is written once and defined for both databases.
  use Ontic.DataCase, async: true

  @moduletag :ledger
  @moduletag spec: "ontic.platform.portable_sql"

  import Ecto.Query
  import Ontic.Repo.Dialect

  alias Ontic.Repo.Dialect

  defmodule Sqlite do
    use Ontic.SqliteRepo
  end

  setup_all do
    Ontic.SqliteRepo.start!(Sqlite, ["CREATE TABLE current_change (change_id TEXT)"])
    :ok
  end

  # One row that holds each value under its key, read as a column of its type.
  defp row(columns) do
    base = from o in fragment("(SELECT 1)"), select: %{}

    query =
      Enum.reduce(columns, base, fn {key, {value, type}}, query ->
        select_merge(query, %{^key => type(^value, ^type)})
      end)

    subquery(query)
  end

  defp json(value), do: row(v: {value, :map})
  defp text(value), do: row(v: {value, :string})

  # SQLite gives a whole number or a float where Postgres gives a decimal.
  defp exact(nil), do: nil
  defp exact(number), do: number |> to_string() |> Decimal.new() |> Decimal.normalize()

  defp usages!(repo, type) do
    repo.query!("CREATE TEMPORARY TABLE usages (owner text, usage #{type})", [], write: true)

    repo.query!(
      """
      INSERT INTO usages (owner, usage) VALUES
        ('a', '{"in": 1, "cost": 0.25, "note": "x", "off": null}'),
        ('a', '{"in": 2, "cost": 0.5, "out": 7}'),
        ('b', '{"in": 100}'),
        ('a', NULL)
      """,
      [],
      write: true
    )
  end

  # A SQLite build has no Postgres to compare with.
  repos = [postgres: Ontic.Repo, sqlite: Sqlite]
  built_for = Application.compile_env(:ontic, :db, :postgres)

  for {db, repo} <- if(built_for == :sqlite, do: [sqlite: Sqlite], else: repos) do
    # Ontic.Repo.Dialect reads this in place of the build's own setting.
    @dialect db
    @repo repo

    test "on #{db}, picks the lower and the higher of two values" do
      numbers = row(a: {3, :integer}, b: {-1, :integer})

      assert @repo.one(from n in numbers, select: {least(n.a, n.b), greatest(n.a, n.b)}) ==
               {-1, 3}

      assert @repo.one(from n in numbers, select: {boolean(n.a > n.b), boolean(n.a < n.b)}) ==
               {true, false}
    end

    test "on #{db}, finds text by its letter case, or in any case with escapes" do
      for {value, part, found} <- [
            {"a__B%", "__B", true},
            {"a__B%", "__b", false},
            {"axxB", "__B", false},
            {"a%", "%", true},
            {"a", "", true},
            {nil, "a", nil}
          ] do
        assert @repo.one(from t in text(value), select: boolean(contains(t.v, ^part))) == found
      end

      for {value, pattern, found} <- [
            {"Ete 100%", "%ETE 100\\%", true},
            {"ete 1000", "%ete 100\\%", false},
            {"a_b", "A\\_B", true},
            {"axb", "A\\_B", false},
            {"axb", "A_B", true},
            {"a\\b", "a\\\\b", true},
            {nil, "%", nil}
          ] do
        assert @repo.one(from t in text(value), select: boolean(matches(t.v, ^pattern))) == found
      end

      for {value, found} <- [
            {"Protect: x", false},
            {"protect: x", true},
            {"x", false},
            {nil, nil}
          ] do
        assert @repo.one(from t in text(value), select: boolean(starts_with(t.v, "protect:"))) ==
                 found
      end
    end

    test "on #{db}, squeezes white space" do
      for {value, squeezed} <- [
            {"  A \n\tb ", "a b"},
            {"a  b   c    d     e", "a b c d e"},
            {"\r\n x \v\f", " x "},
            {"", ""},
            {nil, nil}
          ] do
        assert @repo.one(from t in text(value), select: squeezed(t.v)) == squeezed
      end
    end

    test "on #{db}, tells a hyphenated uuid from other text" do
      id = Ecto.UUID.generate()

      for {value, uuid?} <- [
            {id, true},
            {String.upcase(id), true},
            {String.replace(id, "-", ""), false},
            {id <> "0", false},
            {"x" <> String.slice(id, 1..-1//1), false}
          ] do
        assert @repo.one(from t in text(value), select: boolean(uuid?(t.v))) == uuid?
      end
    end

    test "on #{db}, reads a json value as text, and only a number as a number" do
      value = %{"n" => 3, "f" => 1.5, "b" => true, "no" => false, "s" => "3", "null" => nil}

      assert @repo.one(
               from j in json(value),
                 select:
                   {json_text(j.v, "n"), json_text(j.v, "f"), json_text(j.v, "b"),
                    json_text(j.v, "no"), json_text(j.v, "s"), json_text(j.v, "null"),
                    json_text(j.v, "gone")}
             ) == {"3", "1.5", "true", "false", "3", nil, nil}

      numbers =
        @repo.one(
          from j in json(value),
            select:
              {json_number(j.v, "n"), json_number(j.v, "f"), json_number(j.v, "s"),
               json_number(j.v, "b"), json_number(j.v, "null"), json_number(j.v, "gone")}
        )

      assert numbers |> Tuple.to_list() |> Enum.map(&exact/1) ==
               [Decimal.new("3"), Decimal.new("1.5"), nil, nil, nil, nil]
    end

    test "on #{db}, finds an object that holds the same values" do
      value = %{"n" => 3, "s" => "x", "b" => true, "null" => nil}

      for {part, held} <- [
            {%{"n" => 3}, true},
            {%{"n" => 3.0}, true},
            {%{"n" => 3, "s" => "x", "b" => true}, true},
            {%{"n" => 3, "s" => "y"}, false},
            {%{"n" => "3"}, false},
            {%{"b" => 1}, false},
            {%{"null" => nil}, true},
            {%{"gone" => nil}, false},
            {%{}, true}
          ] do
        assert @repo.one(from j in json(value), select: boolean(json_has(j.v, type(^part, :map)))) ==
                 held
      end

      for {value, part} <- [{nil, %{}}, {nil, %{"a" => 1}}, {%{"a" => 1}, nil}] do
        assert @repo.one(from j in json(value), select: boolean(json_has(j.v, type(^part, :map)))) ==
                 nil
      end
    end

    test "on #{db}, merges one level of keys and keeps a null" do
      for {value, marks, merged} <- [
            {%{"a" => 1, "keep" => "x"}, %{"a" => nil}, %{"a" => nil, "keep" => "x"}},
            {%{"deep" => %{"x" => 1}}, %{"deep" => %{"y" => 2}}, %{"deep" => %{"y" => 2}}},
            {%{"null" => nil, "l" => [1, nil, "a"]}, %{}, %{"null" => nil, "l" => [1, nil, "a"]}},
            {%{}, %{"t" => true, "s" => "true", "j" => "[1]"},
             %{"t" => true, "s" => "true", "j" => "[1]"}},
            {%{"big" => 12_345_678_901_234_567_890, "f" => 0.1}, %{"n" => 1},
             %{"big" => 12_345_678_901_234_567_890, "f" => 0.1, "n" => 1}},
            {%{"a.b" => 1, "a b" => 2, "" => 3, "ä" => 4, "$x" => 5, "[0]" => 6}, %{"a.b" => 7},
             %{"a.b" => 7, "a b" => 2, "" => 3, "ä" => 4, "$x" => 5, "[0]" => 6}},
            {%{~S(q"q) => 1, ~S(b\b) => 2, "n\nn" => 3}, %{"x" => 1},
             %{~S(q"q) => 1, ~S(b\b) => 2, "n\nn" => 3, "x" => 1}},
            {nil, %{"a" => 1}, nil}
          ] do
        assert @repo.one(
                 from j in json(value),
                   select: type(json_merge(j.v, type(^marks, :map)), :map)
               ) == merged
      end
    end

    test "on #{db}, drops one key" do
      for {value, left} <- [
            {%{"gone" => 1, "a" => nil}, %{"a" => nil}},
            {%{"a" => %{"gone" => 1}}, %{"a" => %{"gone" => 1}}},
            {nil, nil}
          ] do
        assert @repo.one(from j in json(value), select: type(json_drop(j.v, "gone"), :map)) ==
                 left
      end
    end

    test "on #{db}, gives a row per item of a json list, and one for any other value" do
      value = %{
        "list" => ["a", 2, 1.5, nil, true, "[1]", 12_345_678_901_234_567_890],
        "one" => "b",
        "looks" => ~S(["x"]),
        "number" => 4,
        "none" => []
      }

      rows =
        @repo.all(
          from j in json(value),
            join: e in json_each(j.v),
            on: e.key != "skipped",
            join: v in json_items(e.value),
            on: true,
            select: {e.key, v.value}
        )

      assert Enum.sort(rows) ==
               Enum.sort([
                 {"list", "a"},
                 {"list", "2"},
                 {"list", "1.5"},
                 {"list", nil},
                 {"list", "true"},
                 {"list", "[1]"},
                 {"list", "12345678901234567890"},
                 {"looks", ~S(["x"])},
                 {"number", "4"},
                 {"one", "b"}
               ])

      assert @repo.all(from j in json(nil), join: e in json_each(j.v), on: true, select: e.key) ==
               []
    end

    test "on #{db}, reads lists by an item they share and by their first object" do
      [a, b, c] = for _ <- 1..3, do: Ecto.UUID.generate(version: 7)
      list = row(ids: {[a, b], {:array, Ecto.UUID}})

      for {ids, shared} <- [{[b, c], true}, {[c], false}, {[], false}] do
        assert @repo.one(
                 from l in list,
                   select: boolean(overlaps(l.ids, type(^ids, {:array, Ecto.UUID})))
               ) == shared
      end

      for {ids, others} <- [{nil, [a]}, {[a], nil}] do
        nulls = row(ids: {ids, {:array, Ecto.UUID}})

        assert @repo.one(
                 from l in nulls,
                   select: boolean(overlaps(l.ids, type(^others, {:array, Ecto.UUID})))
               ) == nil
      end

      for {items, first} <- [
            {[%{"id" => "f1"}, %{"id" => "f2"}], "f1"},
            {[%{"id" => 7}], "7"},
            {[%{"other" => 1}, %{"id" => "f2"}], nil},
            {[], nil}
          ] do
        items = row(v: {items, {:array, :map}})
        assert @repo.one(from i in items, select: first_item(i.v, "id")) == first
      end
    end

    test "on #{db}, reads a subquery's column as an ordered list" do
      for {not_this, listed} <- [{"c", ["a", "b"]}, {"b", ["a", "c"]}] do
        assert @repo.one(
                 from o in fragment("(SELECT 1)"),
                   select:
                     type(
                       list_of(
                         "d.ref",
                         """
                         FROM (SELECT 'b' AS ref UNION ALL SELECT 'c' UNION ALL SELECT 'a') d
                         WHERE d.ref <> ? ORDER BY d.ref
                         """,
                         [type(^not_this, :string)]
                       ),
                       {:array, :string}
                     )
               ) == listed
      end

      assert @repo.one(
               from o in fragment("(SELECT 1)"),
                 select:
                   type(
                     list_of("d.id", "FROM (SELECT 1 AS id) d WHERE d.id > ?", [1]),
                     {:array, :integer}
                   )
             ) == []
    end

    test "on #{db}, adds up json objects key by key" do
      # A temporary table is on one connection, so stay on it.
      @repo.transaction(fn ->
        usages!(@repo, unquote(if db == :postgres, do: "jsonb", else: "text"))

        for {owner, sums} <- [{"a", %{"in" => 3, "cost" => 0.75, "out" => 7}}, {"none", %{}}] do
          assert @repo.one(
                   from o in fragment("(SELECT 1)"),
                     select:
                       type(
                         json_sums("t.usage", "usages t", "t.owner = ?", [type(^owner, :string)]),
                         :map
                       )
                 ) == sums
        end

        @repo.rollback(:done)
      end)
    end

    test "on #{db}, reads the clock in the form a stored time has" do
      before = DateTime.add(DateTime.utc_now(), -5)
      later = DateTime.add(before, 60)
      times = row(before: {before, :utc_datetime_usec}, later: {later, :utc_datetime_usec})

      assert {now, true, false} =
               @repo.one(
                 from t in times,
                   select:
                     {type(clock_now(), :utc_datetime_usec), boolean(t.later > clock_now()),
                      boolean(t.before > clock_now())}
               )

      assert DateTime.compare(now, before) == :gt
    end

    test "on #{db}, reads the ledger change being written" do
      id = Ecto.UUID.generate(version: 7)

      current = from o in fragment("(SELECT 1)"), select: type(current_change_id(), Ecto.UUID)
      assert @repo.one(current) == nil

      @repo.transaction(fn ->
        case unquote(db) do
          :postgres -> @repo.query!("SELECT set_config('ontic.change_id', $1, true)", [id])
          :sqlite -> @repo.query!("INSERT INTO current_change VALUES (?)", [id])
        end

        assert @repo.one(current) == id
        @repo.rollback(:done)
      end)
    end

    test "on #{db}, stores an id a typed query finds" do
      id = Ecto.UUID.generate(version: 7)
      type = unquote(if db == :postgres, do: "uuid", else: "text")

      @repo.transaction(fn ->
        @repo.query!("CREATE TEMPORARY TABLE ids (id #{type})", [], write: true)
        @repo.insert_all("ids", [%{id: Dialect.stored_id(id, unquote(db))}])

        assert @repo.one(
                 from i in "ids",
                   where: i.id == type(^id, Ecto.UUID),
                   select: type(i.id, Ecto.UUID)
               ) ==
                 id

        @repo.rollback(:done)
      end)
    end

    test "on #{db}, stores a list a typed query reads back" do
      type = unquote(if db == :postgres, do: "text[]", else: "text")

      @repo.transaction(fn ->
        @repo.query!("CREATE TEMPORARY TABLE lists (items #{type})", [], write: true)

        for items <- [["Bash"], ["Bash", "Read"], []] do
          @repo.insert_all("lists", [%{items: Dialect.stored_list(items, unquote(db))}])
          found = @repo.one(from l in "lists", select: type(l.items, {:array, :string}))
          assert found == items
          @repo.delete_all("lists")
        end

        @repo.rollback(:done)
      end)
    end

    test "on #{db}, knows a failed query by name" do
      failed = fn query ->
        try do
          @repo.transaction(fn -> @repo.all(query) end)
        rescue
          error in query_error() -> error
        end
      end

      missing = failed.(from t in "no_such_table", select: t.id)
      assert Dialect.missing_table?(missing)
      refute Dialect.transaction_failed?(missing)

      other = failed.(from o in fragment("(SELECT 1)"), select: fragment("no_such_function()"))
      assert is_exception(other)
      refute Dialect.missing_table?(other)
    end
  end
end
