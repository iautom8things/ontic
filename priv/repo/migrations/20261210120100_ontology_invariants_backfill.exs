defmodule Ontic.Repo.Migrations.OntologyInvariantsBackfill do
  # ONT1. Fills the two columns OntologyInvariants added, in one ledgered
  # change by {:system, :migrations}:
  #
  #   * a replaced fact with no valid_to lost a conflict (the sentinel the
  #     merge's timeline read), so it reads end_reason conflict_lost. The
  #     code still reads the sentinel for one release.
  #   * each node's alias_keys are its aliases normalized as Node.normalize/1
  #     does: NFC, lower case, runs of whitespace as one space. In Elixir, so
  #     every letter folds as the app folds it, whatever the collation.
  #
  # Plain queries, not the app's schemas, so a later column never breaks it.
  # Down writes nothing: OntologyInvariants' down drops both columns.
  use Ecto.Migration

  @reason "Recorded why replaced facts ended and indexed node aliases"

  def up do
    %{rows: rows} = repo().query!("SELECT id, aliases FROM nodes WHERE aliases <> '{}'")

    keyed =
      for [id, aliases] <- rows,
          keys = alias_keys(aliases),
          keys != [],
          do: {"UPDATE nodes SET alias_keys = $1 WHERE id = $2", [keys, id]}

    ledgered(@reason, [
      {"""
       UPDATE facts SET end_reason = 'conflict_lost'
       WHERE status = 'replaced' AND valid_to IS NULL AND end_reason IS NULL
       """, []}
      | keyed
    ])
  end

  def down, do: :ok

  # Ontic.Ontology.Node.alias_keys/1 as of this migration.
  defp alias_keys(aliases) do
    aliases
    |> Enum.filter(&is_binary/1)
    |> Enum.map(fn name ->
      name |> String.normalize(:nfc) |> String.downcase() |> String.split() |> Enum.join(" ")
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp ledgered(reason, statements) do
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
    Enum.each(statements, fn {sql, params} -> repo().query!(sql, params) end)
    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end
end
