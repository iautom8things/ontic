Code.require_file("../backfill/backfill_helper.exs", __DIR__)
Code.require_file("evals_helper.exs", __DIR__)

defmodule Ontic.Evals.HealthzTest do
  # /healthz's acceptance_running on the agent endpoint, now that V makes it
  # real (ontic.deploy.req.healthz_reports_acceptance): true while an
  # acceptance run runs, false once none does, and never a change to the
  # status. The release opts in with :auto, as config/runtime.exs does.
  use OnticWeb.ConnCase, async: true

  @moduletag :evals

  import Ontic.EvalsHelper
  import Ontic.ToolsHelpers, only: [session!: 2, clean_secrets: 1, put_env: 2]

  alias Ontic.{Evals, Repo}

  setup :clean_secrets

  setup do
    s = Ontic.BackfillHelper.fresh_project!()
    Ontic.BackfillHelper.questions!(s.triage, 10)
    put_env(Ontic.Ops.Health, acceptance_running: :auto)
    {:ok, s: s}
  end

  defp healthz do
    OnticWeb.AgentEndpoint.call(build_conn(:get, "/healthz"), []) |> json_response(200)
  end

  @tag spec: "ontic.deploy.req.healthz_reports_acceptance"
  @tag spec: "ontic.deploy.req.healthz_fields"
  @tag spec: "ontic.deploy.req.healthz_verdict"
  @tag spec: "ontic.deploy.scn.acceptance_field_tracks_run"
  test "acceptance_running is true during an acceptance run and false after it, at 200 both times",
       %{s: s} do
    assert %{"acceptance_running" => false, "status" => "ok"} = healthz()

    # A rehearsal is not acceptance.
    rehearsal = session!(s.pm, %{kind: :eval})
    run!(s.triage, :claude, %{set: :rehearsal, status: :running, session_id: rehearsal.id})
    assert %{"acceptance_running" => false} = healthz()

    eval = session!(s.pm, %{kind: :eval})
    run = run!(s.triage, :claude, %{status: :running, session_id: eval.id, asking: 4})
    assert %{"acceptance_running" => true, "status" => "ok", "failing" => []} = healthz()

    system!(fn -> run |> Ecto.Changeset.change(status: :done) |> Repo.update!() end)
    assert %{"acceptance_running" => false, "status" => "ok"} = healthz()

    failed = run!(s.triage, :codex, %{status: :running, session_id: eval.id})
    assert %{"acceptance_running" => true} = healthz()
    Evals.fail!(failed, :quota)
    assert %{"acceptance_running" => false, "status" => "ok"} = healthz()

    restarted = session!(s.pm, %{kind: :eval, status: :ended, end_reason: :host_restarted})
    run!(s.triage, :claude, %{status: :running, session_id: restarted.id})
    assert %{"acceptance_running" => false} = healthz()
  end
end
