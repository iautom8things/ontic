defmodule Ontic.Lint.RepoDefaultsTest do
  use ExUnit.Case, async: true

  @moduletag :lint

  defmodule Row do
    use Ontic, :schema

    schema "repo_default_rows" do
      belongs_to :parent, Row
      timestamps()
    end
  end

  @tag spec: "ontic.platform.schema_conventions"
  test "schemas and migrations use Elixir UUIDv7 keys with no db default and usec timestamps" do
    assert Row.__schema__(:primary_key) == [:id]
    assert Row.__schema__(:type, :id) == Ecto.UUID
    assert Row.__schema__(:type, :parent_id) == Ecto.UUID
    assert Row.__schema__(:type, :inserted_at) == :utc_datetime_usec
    assert Row.__schema__(:type, :updated_at) == :utc_datetime_usec

    assert Row.__schema__(:autogenerate_id) == nil
    assert {[:id], {module, fun, args}} = List.keyfind(Row.__schema__(:autogenerate), [:id], 0)
    {:ok, <<_::48, version::4, _::76>>} = module |> apply(fun, args) |> Ecto.UUID.dump()
    assert version == 7

    config = Ontic.Repo.config()
    assert config[:migration_primary_key] == [type: :binary_id]
    assert config[:migration_foreign_key] == [type: :binary_id]
    assert config[:migration_timestamps] == [type: :utc_datetime_usec]
  end
end
