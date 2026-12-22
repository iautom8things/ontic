defmodule OnticWeb.ThreadWatchesTest do
  # Session info lists the thread's active watches, read only once it opens
  # and redrawn while it stays open (ontic.web.threads.req.session_info_watches).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Agents, FakeHarness, Projects, Repo, Watches}
  alias Ontic.Watches.Watch

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{agent: agent!()}
  end

  defp agent! do
    u = System.unique_integer([:positive])
    pm = Agents.current_version(Agents.get("triage-pm"))

    {:ok, project} =
      Projects.create(:owner, %{name: "Watch #{u}", slug: "watch-#{u}", domain: :work})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "watch-#{u}",
        name: "Watch #{u}",
        kind: :chat,
        project_id: project.id,
        harness: pm.harness,
        model: pm.model,
        profile: pm.profile,
        permission: pm.permission,
        tools: pm.tools
      })

    agent
  end

  defp watch!(agent_id, attrs) do
    now = DateTime.utc_now()

    Repo.insert!(
      struct!(
        Watch,
        Map.merge(
          %{
            domain: :work,
            kind: :timer,
            target_type: :agent,
            target_id: agent_id,
            max_runs: 1,
            expires_at: DateTime.add(now, 7200),
            next_run_at: DateTime.add(now, 600),
            label: "Check"
          },
          attrs
        )
      )
    )
  end

  @tag spec: "ontic.web.threads.req.session_info_watches"
  test "Session info reads the thread's watches only as it opens, and follows them while open",
       %{conn: conn, agent: agent} do
    timer = watch!(agent.id, %{label: "Check the deploy"})

    interval =
      watch!(agent.id, %{
        kind: :interval,
        label: "PR 2141 checks",
        interval_seconds: 300,
        max_runs: 6,
        backoff: :x2,
        stop_condition: "the PR merged"
      })

    hourly =
      watch!(agent.id, %{kind: :interval, label: "Hourly", interval_seconds: 3600, max_runs: 12})

    other = watch!(Ecto.UUID.generate(), %{label: "Someone else's"})

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)
    refute Map.has_key?(:sys.get_state(view.pid).socket.assigns, :watches)
    refute has_element?(view, "#session-info-watches")

    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#session-info-watches-#{timer.id}", "Check the deploy")
    # Ten minutes out can fall on tomorrow ("Runs once tomorrow at"), so the
    # assertions stop short of Stamp.at's day word.
    assert has_element?(view, "#session-info-watches-#{timer.id}", "Runs once ")

    assert has_element?(
             view,
             "#session-info-watches-#{interval.id}",
             "Every 5 min, slowing after each run. 0 of 6 runs done, next "
           )

    assert has_element?(view, "#session-info-watches-#{interval.id}", "Until the PR merged.")
    assert has_element?(view, "#session-info-watches-#{hourly.id}", "Every hour. 0 of 12 runs")
    refute has_element?(view, "#session-info-watches-#{other.id}")

    Watches.cancel_for_target({:agent, agent.id}, :cancelled)
    assert eventually(fn -> has_element?(view, "#session-info-watches", "None. Ask ") end, 2_000)
  end
end
