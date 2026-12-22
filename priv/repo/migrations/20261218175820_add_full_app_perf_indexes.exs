defmodule Ontic.Repo.Migrations.AddFullAppPerfIndexes do
  @moduledoc """
  Strictly additive partial and composite indexes covering the hot shell,
  presence, attention, ontology, timeline, PR watch, flow, commitment, and
  hold queries across the application.
  """
  use Ecto.Migration

  def change do
    create_if_not_exists index(:schedules, [:thread_id],
                           where: "deleted_at IS NULL AND enabled = true",
                           name: :schedules_active_thread_idx
                         )

    create_if_not_exists index(:watches, [:target_type, :target_id],
                           where: "status IN ('active', 'paused')",
                           name: :watches_live_target_idx
                         )

    create_if_not_exists index(:watches, [:status, :next_run_at, :inserted_at],
                           where: "status IN ('active', 'paused')",
                           name: :watches_live_order_idx
                         )

    create_if_not_exists index(:threads, [:agent_id, :inserted_at, :title],
                           where: "archived_at IS NULL",
                           name: :threads_open_agent_order_idx
                         )

    create_if_not_exists index(:facts, ["inserted_at DESC", :ref],
                           where: "retired_at IS NULL AND status <> 'replaced'",
                           name: :facts_standing_recent_idx
                         )

    create_if_not_exists index(:facts, [:subject_id, "inserted_at DESC", :ref],
                           where: "retired_at IS NULL AND status <> 'replaced'",
                           name: :facts_subject_standing_recent_idx
                         )

    create_if_not_exists index(:nodes, [:kind_key, :domain, :name],
                           where: "retired_at IS NULL",
                           name: :nodes_active_kind_domain_name_idx
                         )

    create_if_not_exists index(:sources, [:id],
                           where: "kind <> 'harness_turn' AND gone_at IS NOT NULL",
                           name: :sources_gone_non_turn_idx
                         )

    create_if_not_exists index(:change_rows, [:project_id, :table_name, "at DESC"],
                           where: "project_id IS NOT NULL",
                           name: :change_rows_project_table_at_idx
                         )

    create_if_not_exists index(:change_rows, [:table_name, :row_id, :at, :id],
                           name: :change_rows_table_row_at_idx
                         )

    create_if_not_exists index(:pending_items, [:kind, :inserted_at],
                           where: "status = 'open'",
                           name: :pending_items_open_kind_idx
                         )

    create_if_not_exists index(:workers, [:project_id, :status],
                           where: "stopped_at IS NULL AND merged_at IS NULL",
                           name: :workers_active_project_idx
                         )

    create_if_not_exists index(:workers, [:started_by_agent_id, :status],
                           where: "stopped_at IS NULL AND merged_at IS NULL",
                           name: :workers_active_starter_idx
                         )

    create_if_not_exists index(:pr_watches, [:target_kind, :target_ref],
                           where: "status = 'active'",
                           name: :pr_watches_active_target_idx
                         )

    create_if_not_exists index(:pr_watches, ["inserted_at DESC"],
                           where: "status IN ('active', 'paused', 'errored')",
                           name: :pr_watches_live_recent_idx
                         )

    create_if_not_exists index(:pr_watches, [:status, :updated_at],
                           where:
                             "status = 'errored' OR (status = 'active' AND error IS NOT NULL AND error <> '')",
                           name: :pr_watches_errored_idx
                         )

    create_if_not_exists index(:flow_runs, [:status, "inserted_at DESC"],
                           where: "status IN ('queued', 'running')",
                           name: :flow_runs_active_idx
                         )

    create_if_not_exists index(:flow_runs, [:parent_thread_id, "inserted_at DESC"],
                           name: :flow_runs_parent_thread_recent_idx
                         )

    create_if_not_exists index(:pm_commitments, [:project_id],
                           where:
                             "cancelled_at IS NULL AND instruction <> 'verify' AND failure IS NOT NULL AND failure <> ''",
                           name: :pm_commitments_failed_idx
                         )

    create_if_not_exists index(:holds, [:agent_id, :inserted_at],
                           where: "status = 'pending'",
                           name: :holds_pending_agent_idx
                         )
  end
end
