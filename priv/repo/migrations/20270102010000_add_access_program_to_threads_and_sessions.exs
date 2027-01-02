defmodule Ontic.Repo.Migrations.AddAccessProgramToThreadsAndSessions do
  use Ecto.Migration

  # The access program a thread asks Codex for, such as daybreakBlue (nil for none), and the
  # one each session ran with, so a switch divider can name it. An older release ignores both.
  def change do
    alter table(:threads) do
      add :access_program, :string
    end

    alter table(:sessions) do
      add :access_program, :string
    end
  end
end
