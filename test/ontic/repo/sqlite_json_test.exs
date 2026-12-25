defmodule Ontic.Repo.SqliteJsonTest do
  # A nil map or list is NULL in SQLite however it is written, not the text null.
  use ExUnit.Case, async: true

  @moduletag :ledger
  @moduletag spec: "ontic.platform.sqlite_null_json"

  import Ecto.Query

  defmodule Sqlite do
    use Ontic.SqliteRepo
  end

  defmodule Row do
    use Ecto.Schema

    embedded_schema do
      field :a, :string
    end
  end

  defmodule Doc do
    use Ecto.Schema

    schema "docs" do
      field :map, :map
      field :typed, {:map, :string}
      field :list, {:array, :string}
      field :maps, {:array, :map}
      field :value, Ontic.Ontology.JSON
      embeds_one :one, Row, on_replace: :delete
    end
  end

  @columns [:map, :typed, :list, :maps, :value, :one]
  @none Map.new(@columns, &{&1, nil})
  defp some do
    %{
      map: %{"a" => nil},
      typed: %{"a" => "b"},
      list: ["a"],
      maps: [%{"a" => 1}, nil],
      value: "123",
      one: %Row{id: "1", a: "b"}
    }
  end

  setup_all do
    columns = Enum.map_join(@columns, ", ", &~s("#{&1}" TEXT))

    Ontic.SqliteRepo.start!(Sqlite, [
      "CREATE TABLE docs (id INTEGER PRIMARY KEY, #{columns})",
      "CREATE UNIQUE INDEX one_open ON docs ((1)) WHERE map IS NULL"
    ])

    :ok
  end

  setup do
    Sqlite.delete_all(Doc)
    :ok
  end

  defp types do
    select = Enum.map_join(@columns, ", ", &~s|typeof("#{&1}")|)
    [row] = Sqlite.query!("SELECT #{select} FROM docs").rows
    row
  end

  defp all_null! do
    assert types() == List.duplicate("null", length(@columns))

    assert Sqlite.exists?(
             from d in Doc, where: is_nil(d.map) and is_nil(d.list) and is_nil(d.one)
           )

    assert Map.take(Sqlite.one!(Doc), @columns) == @none
  end

  test "through an insert, an update and an update_all" do
    doc = Sqlite.insert!(struct!(Doc, some()))
    assert types() == List.duplicate("text", length(@columns))
    assert Map.take(Sqlite.one!(Doc), @columns) == some()

    doc |> Ecto.Changeset.change(@none) |> Sqlite.update!()
    all_null!()

    Sqlite.delete_all(Doc)
    Sqlite.insert!(struct!(Doc, @none))
    all_null!()

    Sqlite.update_all(Doc, set: Map.to_list(some()))
    refute "null" in types()
    Sqlite.update_all(Doc, set: Map.to_list(@none))
    all_null!()
  end

  test "through insert_all, where a partial index and coalesce see it" do
    assert {1, _} = Sqlite.insert_all(Doc, [@none])
    all_null!()
    assert Sqlite.one(from d in Doc, select: coalesce(d.map, "none")) == "none"

    assert_raise Exqlite.Error, ~r/one_open/, fn -> Sqlite.insert_all(Doc, [@none]) end

    upsert = [on_conflict: {:replace, [:list]}, conflict_target: :id]
    [id] = Sqlite.all(from d in Doc, select: d.id)
    Sqlite.insert_all(Doc, [%{id: id, map: %{}, list: ["a"]}], upsert)
    Sqlite.insert_all(Doc, [%{id: id, map: %{}, list: nil}], upsert)
    all_null!()
  end
end
