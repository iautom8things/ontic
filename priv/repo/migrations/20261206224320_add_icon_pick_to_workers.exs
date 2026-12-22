defmodule Ontic.Repo.Migrations.AddIconPickToWorkers do
  # B3b (ontic.web.shell.req.worker_pick). A worker's icon pick, stored as it
  # starts the way agents store theirs: the shape id, such as cloud, and the
  # hue name in lower case, such as teal. Rows from before stay nil and draw
  # the template tile. Reversible: rolling back drops both columns.
  use Ecto.Migration

  def change do
    alter table(:workers) do
      add :icon_shape, :text
      add :icon_hue, :text
    end
  end
end
