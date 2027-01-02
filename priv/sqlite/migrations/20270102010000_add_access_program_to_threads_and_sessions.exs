defmodule Ontic.Repo.Sqlite.Migrations.AddAccessProgramToThreadsAndSessions do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    for table <- ~w(threads sessions) do
      execute(
        ~s(ALTER TABLE "#{table}" ADD COLUMN "access_program" TEXT ) <>
          ~s[CONSTRAINT "#{table}_access_program_limit" CHECK (length("access_program") <= 255)]
      )
    end
  end

  def down do
    for table <- ~w(threads sessions),
        do: execute(~s(ALTER TABLE "#{table}" DROP COLUMN "access_program"))
  end
end
