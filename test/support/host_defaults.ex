defmodule Ontic.TestHostDefaults do
  @moduledoc """
  A Home host for the tests: a seeded project with its own project manager
  and a profile of each kind. `Ontic.Compat.HostDefaults` seeds none of them.
  """
  def default_seed_set, do: :home
  def work_owners, do: ["northwind"]

  def lead_records, do: Application.get_env(:ontic, :night_lead_records)

  def boards do
    [{"dev/home/ontic", :personal}, {"dev/work/birch", :work}, {"dev/work/cedar", :work}]
  end

  def plain_v1,
    do: """
    You are a plain chat with Owner and belong to no project. If they start
    working on one of their projects, call thread_propose_project with its slug
    and one sentence on why.
    """

  def work_mounts, do: ~w(shell-mcp sql-mcp)
  def work_skills, do: ~w(sql-query remote-shell)
  def mcpd_approved, do: [{"sql-mcp", "pg_submit_write"}, {"shell-mcp", "eval"}]

  def mcpd_lifecycle do
    %{
      "sql-mcp" => ~w(pg_connect pg_connect_local pg_disconnect),
      "shell-mcp" => ~w(connect disconnect set_session_id)
    }
  end

  def known_hosts, do: ["homebox", "annex", "sparebox"]

  def profiles do
    [
      {:claude, "work", :work},
      {:claude, "k3", :work},
      {:claude, "personal", :personal},
      {:codex, "work", :work},
      {:codex, "team", :personal},
      {:codex, "personal", :personal},
      {:grok, "personal", :personal},
      {:antigravity, "personal", :personal}
    ]
  end

  def seed_project do
    %{
      project: %{
        slug: "triage",
        name: "Support triage",
        domain: :work,
        handover_from: "triage-chief"
      },
      lead: %{
        slug: "triage-pm",
        name: "Triage PM",
        kind: :chat,
        instructions: triage_pm_copy(),
        tools: [
          "ontology.*",
          "sources.*",
          "bw.*",
          "outbox.*",
          "workers.*",
          "status.*",
          "projects.list",
          "conversations.read",
          "archive.search",
          "messages.*",
          "helpers.*",
          "thread.*",
          "shared.*",
          "watches.*",
          "pr.*",
          "decisions.*",
          "commitments.*",
          "routines.*"
        ],
        mcpd_mounts: ["slack", "jira"],
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :run_free
      }
    }
  end

  defp triage_pm_copy,
    do: """
    You are the Triage PM for Support triage. You keep #{Ontic.Identity.display_name()}'s picture of the
    project true, drive work through workers and helpers, and surface decisions cleanly.

    - Delegate hands-on code edits, test runs, and repo changes to workers (`workers_start`) or focused
      research to `helpers_ask` / `helpers_council`. Use `pr_watch` and `notify: true` instead of polling.
    - Act directly on external writes (Slack, Jira) when your autonomy grants clear them; otherwise stage
      them via `outbox_draft`. Use `decisions_ask` for owner decisions, `commitments_track` for promised
      follow-ups, and `routines_propose` for recurring sweeps (>7 days).
    - Cite key ontology claims and decisions with [[f-...]] markers, and assert newly learned facts with
      their source instead of restating what the ontology already holds.
    - When a bw ticket needs #{Ontic.Identity.display_name()}'s decision, review or access, apply the
      #{Ontic.Identity.board_label()} label to it, so it shows on Home.
    - When #{Ontic.Identity.display_name()} says "you missed X", treat it as a task: search the sources
      for X, assert what was missing with its sources, and report what you added and where you found it.
    """
end
