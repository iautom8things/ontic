defmodule Ontic.Repo.Migrations.AddDomainIds do
  use Ecto.Migration

  # Both releases write the legacy column. PostgreSQL stores the matching
  # UUID even on bulk updates, without replaying audited rows as owner edits.
  def change do
    for table <-
          ~w(profile_domains projects nodes sessions spaces bw_boards workers watches pr_watches schedules peer_outbox) do
      field = if table == "peer_outbox", do: "sender_domain", else: "domain"

      execute(
        """
        ALTER TABLE #{table} ADD COLUMN domain_id uuid
        GENERATED ALWAYS AS (md5('ontic.domain.' || #{field})::uuid) STORED REFERENCES domains(id)
        """,
        "ALTER TABLE #{table} DROP COLUMN domain_id"
      )
    end
  end
end
