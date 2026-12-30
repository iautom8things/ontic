defmodule Ontic.Repo.Sqlite.Migrations.AddChangesToCardAsks do
  # The twin of the Postgres migration with this version (ontic.attention.draft_asks).
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "card_asks" ADD COLUMN "changes" JSON_TEXT))
  def down, do: execute(~s(ALTER TABLE "card_asks" DROP COLUMN "changes"))
end
