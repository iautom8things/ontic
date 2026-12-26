defmodule OnticWeb.WorkerPermissionTest do
  # The owner's Run free switch on one worker's page, on the fake harness:
  # its live session takes the pick, and a restart and a later session keep it.
  # OperatorThreadsTest covers the pick from a linked machine.
  # async: false -- contends on shared worker ticket_ref unique index
  use OnticWeb.ConnCase, async: false

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 1, monitor!: 1]

  alias Ontic.{Agents, FakeHarness, Repo, Runtime}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @ref "bw-rf1"

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    template = Agents.get("worker")
    {:ok, _} = Agents.update(:owner, template, %{permission: :ask}, template.version)

    worker = %Worker{
      ticket_ref: @ref,
      title: "Fix the tunnel",
      project_id: seeded.triage.id,
      ticket_id: @ref,
      board: "/tmp/board",
      repo: "/tmp/repo",
      queued_at: DateTime.utc_now(),
      status: :started
    }

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Start a worker", fn _change ->
        {:ok, Repo.insert!(worker)}
      end)

    {:ok, id} = start([])
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    %{id: id}
  end

  defp start(opts) do
    opts = [kind: :worker, ticket_ref: @ref, worktree: Ontic.TestTmp.dir!("worker")] ++ opts
    Runtime.start_session(Agents.get("worker"), opts)
  end

  defp mode(id), do: :sys.get_state(Runtime.whereis(id)).core.mode

  # Recovery's launch, after the session's process died with the app.
  defp restart!(id) do
    {pid, ref} = monitor!(id)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    assert eventually(fn -> is_nil(Runtime.whereis(id)) end)
    assert {:ok, ^id} = start(resume: Repo.get!(Session, id))
    id
  end

  defp end!(id) do
    {pid, ref} = monitor!(id)
    _ = Runtime.end_session(id)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 10_000
    Repo.get!(Session, id)
  end

  @tag spec: "ontic.web.threads.req.permission_toggle"
  @tag spec: "ontic.runtime.floor.live_permission"
  test "the switch moves a running worker, and a restart and its next session keep the pick",
       %{conn: conn, id: id} do
    {:ok, view, _html} = live(conn, ~p"/chat/#{@ref}")
    assert has_element?(view, "#permission-switch[aria-checked=false]")

    view |> element("#permission-switch") |> render_click()
    assert has_element?(view, "#permission-switch[aria-checked=true]")
    assert mode(id) == :gate_answered

    assert id |> restart!() |> mode() == :gate_answered

    ended = end!(id)
    {:ok, resumed} = start(resume: ended)
    assert mode(resumed) == :run_free

    end!(resumed)
    {:ok, fresh} = start([])
    assert mode(fresh) == :run_free
    assert Ontic.Helpers.permission(Repo.get!(Session, fresh)) == :run_free

    # The template and every other worker still ask.
    assert Agents.current_version(Agents.get("worker")).permission == :ask
  end

  @tag spec: "ontic.web.threads.req.permission_toggle"
  test "a pick with no live session starts the next one with it", %{conn: conn, id: id} do
    end!(id)
    {:ok, view, _html} = live(conn, ~p"/chat/#{@ref}")
    view |> element("#permission-switch") |> render_click()
    assert has_element?(view, "#permission-switch[aria-checked=true]")

    {:ok, next} = start([])
    assert mode(next) == :run_free
  end
end
