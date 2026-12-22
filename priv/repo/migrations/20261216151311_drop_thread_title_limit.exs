defmodule Ontic.Repo.Migrations.DropThreadTitleLimit do
  use Ecto.Migration

  def up do
    drop_if_exists constraint(:threads, :threads_title_length)
  end

  def down do
    # The original migration drops this name. Restoring the cap would block edits.
    create constraint(:threads, :threads_title_length,
             check: "title IS NULL OR char_length(title) >= 0"
           )
  end
end
