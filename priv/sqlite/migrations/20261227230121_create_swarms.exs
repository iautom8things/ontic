defmodule Ontic.Repo.Sqlite.Migrations.CreateSwarms do
  # The twin of the Postgres migration with this version (ontic.swarms).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "swarms" (
      "id" TEXT NOT NULL,
      "goal" TEXT NOT NULL,
      "status" TEXT NOT NULL DEFAULT 'running',
      "domain" TEXT NOT NULL,
      "project_id" TEXT,
      "summary" TEXT,
      "limit_reached" INTEGER NOT NULL DEFAULT 0,
      "ended_at" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "swarms_pkey" PRIMARY KEY (id),
      CONSTRAINT "swarms_domain" CHECK ((domain IN ('work', 'personal'))),
      CONSTRAINT "swarms_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE SET NULL
    )
    """)

    execute("CREATE INDEX swarms_status_index ON swarms (status)")

    execute("""
    CREATE TABLE "swarm_members" (
      "id" TEXT NOT NULL,
      "swarm_id" TEXT NOT NULL,
      "handle" TEXT NOT NULL,
      "role" TEXT NOT NULL,
      "target_type" TEXT NOT NULL,
      "target_id" TEXT,
      "read_to" INTEGER NOT NULL DEFAULT 0,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "swarm_members_pkey" PRIMARY KEY (id),
      CONSTRAINT "swarm_members_swarm_id_fkey" FOREIGN KEY (swarm_id) REFERENCES swarms(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE UNIQUE INDEX swarm_members_swarm_id_handle_index ON swarm_members (swarm_id, handle)"
    )

    execute(
      "CREATE UNIQUE INDEX swarm_members_swarm_id_target_type_target_id_index ON swarm_members (swarm_id, target_type, target_id)"
    )

    execute(
      "CREATE INDEX swarm_members_target_type_target_id_index ON swarm_members (target_type, target_id)"
    )

    execute("""
    CREATE TABLE "swarm_posts" (
      "id" TEXT NOT NULL,
      "swarm_id" TEXT NOT NULL,
      "n" INTEGER NOT NULL,
      "by" TEXT NOT NULL,
      "member_id" TEXT,
      "text" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "swarm_posts_pkey" PRIMARY KEY (id),
      CONSTRAINT "swarm_posts_swarm_id_fkey" FOREIGN KEY (swarm_id) REFERENCES swarms(id) ON DELETE CASCADE,
      CONSTRAINT "swarm_posts_member_id_fkey" FOREIGN KEY (member_id) REFERENCES swarm_members(id) ON DELETE CASCADE
    )
    """)

    execute("CREATE UNIQUE INDEX swarm_posts_swarm_id_n_index ON swarm_posts (swarm_id, n)")
    execute("CREATE INDEX swarm_posts_member_id_index ON swarm_posts (member_id)")

    execute("""
    CREATE TABLE "swarm_mentions" (
      "id" TEXT NOT NULL,
      "post_id" TEXT NOT NULL,
      "member_id" TEXT NOT NULL,
      "named" BOOL NOT NULL DEFAULT 1,
      "depth" INTEGER NOT NULL,
      "state" TEXT NOT NULL DEFAULT 'waiting',
      "reason" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "swarm_mentions_pkey" PRIMARY KEY (id),
      CONSTRAINT "swarm_mentions_post_id_fkey" FOREIGN KEY (post_id) REFERENCES swarm_posts(id) ON DELETE CASCADE,
      CONSTRAINT "swarm_mentions_member_id_fkey" FOREIGN KEY (member_id) REFERENCES swarm_members(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE UNIQUE INDEX swarm_mentions_post_id_member_id_index ON swarm_mentions (post_id, member_id)"
    )

    execute(
      "CREATE INDEX swarm_mentions_member_id_state_index ON swarm_mentions (member_id, state)"
    )
  end

  def down do
    execute("DROP TABLE swarm_mentions")
    execute("DROP TABLE swarm_posts")
    execute("DROP TABLE swarm_members")
    execute("DROP TABLE swarms")
  end
end
