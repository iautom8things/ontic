defmodule Ontic.Repo.Migrations.DropWatchTextLimits do
  use Ecto.Migration

  def up do
    drop constraint(:watches, :watches_label_length)
    drop_if_exists constraint(:watches, :watches_stop_condition_length)
    create constraint(:watches, :watches_label_present, check: "char_length(label) > 0")
  end

  def down do
    drop constraint(:watches, :watches_label_present)

    # The original migration drops both names. Even NOT VALID caps block cancellation.
    create constraint(:watches, :watches_label_length, check: "char_length(label) > 0")

    create constraint(:watches, :watches_stop_condition_length,
             check: "stop_condition IS NULL OR char_length(stop_condition) >= 0"
           )
  end
end
