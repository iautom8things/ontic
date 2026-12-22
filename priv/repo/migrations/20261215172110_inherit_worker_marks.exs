defmodule Ontic.Repo.Migrations.InheritWorkerMarks do
  use Ecto.Migration

  def up do
    if repo().query!("SELECT 1 FROM workers LIMIT 1").num_rows > 0 do
      id = Ecto.UUID.bingenerate(version: 7)

      repo().insert_all("changes", [
        %{
          id: id,
          actor_kind: "system",
          actor_id: "migrations",
          reason: "Gave workers their starting agent's mark",
          at: NaiveDateTime.utc_now()
        }
      ])

      repo().query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(id)])

      repo().query!("""
      UPDATE workers AS w
      SET (icon_shape, icon_hue) = (
        SELECT a.icon_shape, a.icon_hue
        FROM agents AS a
        JOIN projects AS starter ON starter.id = a.project_id
        WHERE a.id = w.started_by_agent_id AND a.kind = 'chat' AND a.slug <> 'plain'
          AND starter.domain = COALESCE(
            (SELECT domain FROM projects WHERE id = w.project_id), w.domain
          )
      )
      """)

      repo().query!("SELECT set_config('ontic.change_id', '', true)")
    end
  end

  # Older releases can draw the inherited picks and the neutral tile.
  def down, do: :ok
end
