Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.RemoteCallersTest do
  # An agent on another of the owner's machines runs this machine's workers
  # through /peer/v1/agent/workers on the agent endpoint (FC3d), on the
  # fake harness and the fake git: its key's domain, the remote_agent
  # actor, the provenance columns and the empty local foreign keys.
  use Ontic.RuntimeCase, async: true

  @moduletag :workers

  import Ontic.WorkersHelpers
  import OnticWeb.ConnCase, only: [build_conn: 0]
  import Phoenix.ConnTest, only: [dispatch: 5, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias Ontic.{FakeHarness, FleetStub, Repo}
  alias Ontic.Ledger.Change
  alias Ontic.Repos.Catalog
  alias Ontic.Sessions.Session
  alias OnticWeb.Peer.AgentController

  @session "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11"

  setup do
    owner = self()
    on_exit(fn -> Catalog.reset_owner!(owner) end)
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    FleetStub.write_key!("annex", "operator-key", :operator)
    t = boards!(%{"triage" => [project: "triage"]})
    {:ok, t: t}
  end

  defp call(key, method, path, params \\ %{}) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("x-ontic-agent", "triage-pm")
    |> put_req_header("x-ontic-session", @session)
    |> dispatch(OnticWeb.AgentEndpoint, method, path, params)
  end

  defp repo!(t, name, domain) do
    path = Path.join(t.root, name)
    File.mkdir_p!(Path.join(path, ".git"))

    :ok =
      Catalog.put_for_test(%{
        repo_key: "octocat/#{name}",
        remote_owner: "octocat",
        basename: name,
        display_name: name,
        path: path,
        alternate_paths: [],
        domain: domain,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    path
  end

  defp worker_on!(ref, domain) do
    insert_worker!(%{
      ticket_ref: ref,
      mode: :prompt,
      repo: "/tmp/#{ref}",
      domain: domain,
      status: :dequeued
    })
  end

  @tag spec: "ontic.workers.remote_callers"
  @tag spec: "ontic.workers.start_runs_worker"
  @tag spec: "ontic.web.shell.req.worker_pick"
  test "a work key starts and stops a worker as a remote agent, with no local parent", %{t: t} do
    repo!(t, "api", :work)
    agent = %{"slug" => "triage-pm", "mark" => %{"shape" => 1, "hue" => 6}}
    FleetStub.peer!("annex", %{snapshot: %{"agents" => [agent]}})

    answer =
      call("work-key", :post, "/peer/v1/agent/workers/start", %{
        "mode" => "prompt",
        "prompt" => "Review the retry logic and report what breaks.",
        "repo" => "octocat/api",
        "name" => "Review retry",
        "profile" => "work"
      })
      |> json_response(200)

    ref = answer["ticket"]
    worker = worker!(ref)
    from = %{"peer" => "annex", "agent" => "triage-pm", "session_id" => @session}

    assert %{shape: 1, hue: 6} = Ontic.Agents.Icon.mark_for(worker)
    assert worker.started_by_remote == Map.put(from, "domain", "work")
    assert {worker.started_by_agent_id, worker.started_by_session_id} == {nil, nil}
    assert worker.status == :started

    session = Repo.get!(Session, worker.session_id)
    assert session.parent_session_id == nil

    started = Repo.one!(from c in Change, where: c.actor_kind == :remote_agent, limit: 1)
    assert {started.actor_id, started.session_id} == {"annex/triage-pm", @session}

    assert %{"status" => "ended"} =
             call("work-key", :post, "/peer/v1/agent/workers/stop", %{"ticket_ref" => ref})
             |> json_response(200)

    stopped = worker!(ref)
    assert stopped.stopped_by_remote == Map.put(from, "domain", "work")
    assert stopped.stopped_by_agent_id == nil
  end

  @tag spec: "ontic.workers.remote_callers"
  test "a remote message reaches a live worker under a header naming its agent and machine", %{
    t: t,
    log: log
  } do
    repo!(t, "api", :work)

    ref =
      call("work-key", :post, "/peer/v1/agent/workers/start", %{
        "prompt" => "Review the retry logic.",
        "repo" => "octocat/api",
        "name" => "Review retry"
      })
      |> json_response(200)
      |> Map.fetch!("ticket")

    id = worker!(ref).session_id
    follow_idle!(id)

    assert %{"delivery" => "delivered"} =
             call("work-key", :post, "/peer/v1/agent/workers/message", %{
               "ticket_ref" => ref,
               "text" => "Rebase on main first."
             })
             |> json_response(200)

    assert eventually(fn ->
             List.last(FakeHarness.prompts(log))["text"] ==
               "[Ontic: triage-pm on annex, sent this with workers.message. Not from Owner.]\n\nRebase on main first."
           end)

    await_status(id, :idle)
    assert Repo.get!(Session, id).status != :ended
  end

  @tag spec: "ontic.workers.remote_callers"
  @tag spec: "ontic.domains.req.remote_agent_scope"
  test "a work key never sees, stops or messages a personal worker", %{t: t} do
    worker_on!("adhoc-work-0001", :work)
    worker_on!("adhoc-home-0002", :personal)

    work = call("work-key", :get, "/peer/v1/agent/workers/status") |> json_response(200)
    assert Enum.map(work["workers"], & &1["ticket"]) == ["adhoc-work-0001"]

    all = call("personal-key", :get, "/peer/v1/agent/workers/status") |> json_response(200)
    assert length(all["workers"]) == 2

    # The action reads the domain PeerAuth bound, whatever the request says.
    direct =
      build_conn()
      |> Plug.Conn.assign(:peer_name, "annex")
      |> Plug.Conn.assign(:peer_scope, :agent_work)
      |> AgentController.status(%{"domain" => "personal"})
      |> json_response(200)

    assert Enum.map(direct["workers"], & &1["ticket"]) == ["adhoc-work-0001"]

    for path <- ~w(stop message) do
      params = %{"ticket_ref" => "adhoc-home-0002", "text" => "Hi."}

      assert %{"error" => "adhoc-home-0002 has no worker."} =
               call("work-key", :post, "/peer/v1/agent/workers/#{path}", params)
               |> json_response(422)
    end

    # A personal key may see a work worker, but its message crosses domains.
    assert %{"domain" => "work"} =
             call("personal-key", :post, "/peer/v1/agent/workers/message", %{
               "ticket_ref" => "adhoc-work-0001",
               "text" => "Hi."
             })
             |> json_response(409)

    # A work key reads no personal repo for a brief.
    repo!(t, "home", :personal)

    assert %{"error" => _} =
             call("work-key", :post, "/peer/v1/agent/workers/start", %{
               "prompt" => "Tidy the notes.",
               "repo" => "octocat/home"
             })
             |> json_response(422)

    refute Repo.exists?(
             from w in Ontic.Workers.Worker, where: w.repo == ^Path.join(t.root, "home")
           )
  end

  @tag spec: "ontic.workers.remote_callers"
  test "the agent routes take only agent keys, and the read routes no agent key" do
    assert call("operator-key", :get, "/peer/v1/agent/workers/status").status == 403
    assert call("work-key", :get, "/peer/v1/snapshot").status == 403
    assert call("wrong-key", :get, "/peer/v1/agent/workers/status").status == 401
  end
end
