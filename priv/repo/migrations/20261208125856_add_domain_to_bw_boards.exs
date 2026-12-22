defmodule Ontic.Repo.Migrations.AddDomainToBwBoards do
  use Ecto.Migration

  def change do
    alter table(:bw_boards) do
      add :domain, :text
    end

    create constraint(:bw_boards, :bw_boards_domain, check: "domain IN ('work', 'personal')")
  end
end
