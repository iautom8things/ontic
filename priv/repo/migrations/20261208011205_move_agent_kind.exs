defmodule Ontic.Repo.Migrations.MoveAgentKind do
  use Ecto.Migration

  @old "family IN ('people', 'decisions', 'work', 'artifacts', 'sources')"
  @new "family IN ('people', 'decisions', 'work', 'artifacts', 'sources', 'agents')"

  def up do
    drop constraint(:kinds, :kinds_family)
    create constraint(:kinds, :kinds_family, check: @new)
    flush()

    ledgered(
      "Moved the agent kind to its own family",
      agent_key(),
      "UPDATE kinds SET family = 'agents', glyph = 'agent' WHERE key = $1"
    )
  end

  def down do
    ledgered(
      "Moved the agent kind back to people",
      agent_key(),
      "UPDATE kinds SET family = 'people', glyph = 'circle' WHERE key = $1"
    )

    drop constraint(:kinds, :kinds_family)
    create constraint(:kinds, :kinds_family, check: @old)
  end

  defp agent_key, do: repo().query!("SELECT key FROM kinds WHERE key = 'agent'").rows

  # Runs `sql` once per row of params inside one change by
  # {:system, :migrations}, or writes nothing when there are none.
  defp ledgered(_reason, [], _sql), do: :ok

  defp ledgered(reason, params, sql) do
    change_id = Ecto.UUID.bingenerate(version: 7)

    repo().insert_all("changes", [
      %{
        id: change_id,
        actor_kind: "system",
        actor_id: "migrations",
        reason: reason,
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    Enum.each(params, &repo().query!(sql, &1))
    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
