Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.RemoteCallersTest do
  # An agent on another of the owner's machines runs this machine's workers
  # through /peer/v1/agent/workers on the agent endpoint (FC3d), on the
  # fake harness and the fake git: its key's domain, the remote_agent
  # actor, the provenance columns and the empty local foreign keys.
  use Ontic.RuntimeCase, async: true, group: :logins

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
    FleetStub.link!("annex")
    t = boards!(%{"triage" => [project: "triage", tickets: ~w(bw-9k1)]})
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

  @tag spec: ["ontic.web.shell.req.linked_starters", "ontic.web.shell.req.rail_tree"]
  test "a third machine puts a worker under the conversation on the first that started it", %{
    t: t
  } do
    # This machine is the second: it runs the worker, and knows the first as annex, over a
    # link for work alone.
    repo!(t, "api", :work)
    link!(%{"allowed_domains" => ["work"]})
    lead = "thread:" <> Ecto.UUID.generate()

    ref =
      call("work-key", :post, "/peer/v1/agent/workers/start", %{
        "prompt" => "Review the retry logic.",
        "repo" => "octocat/api",
        "name" => "Review retry",
        "conversation" => lead
      })
      |> json_response(200)
      |> Map.fetch!("ticket")

    snapshot = fn serves ->
      DateTime.utc_now()
      |> OnticWeb.Peer.ReadController.build_snapshot(:all, serves)
      |> Jason.encode!()
      |> Jason.decode!()
    end

    by = fn serves ->
      Enum.find(snapshot.(serves)["workers"], &(&1["ref"] == ref))["started_by_remote"]
    end

    assert by.(:work) == %{"machine" => "annex", "conversation" => lead, "session" => @session}
    assert by.(:all) == by.(:work)

    # This machine's own row of it names that conversation too.
    rows = OnticWeb.Live.Shell.threads() |> Map.values() |> Enum.concat()
    started = Enum.find(rows, &(&1[:ref] == ref)).place.started_there
    assert started == %{machine: "annex", conversation: lead, session: @session}

    # The third machine calls the first cedar and the second birch.
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    row = &%{"slug" => &1, "key" => &2, "name" => &1, "presence" => &3, "last_active_at" => now}

    sees = fn worker, conversations ->
      agents = [ref |> row.("worker:" <> ref, worker["state"]) |> Map.put("open", true)]
      birch = %{"agents" => agents, "workers" => [Map.put(worker, "ref", ref)]}

      # What works below the lead is counted there too, and counts once.
      leads = for {slug, key} <- conversations, do: row.(slug, key, "idle")
      leads = Enum.map(leads, &Map.merge(&1, %{"open" => true, "active_descendants" => 1}))

      agents =
        for {name, snapshot} <- [{"birch", birch}, {"cedar", %{"agents" => leads}}] do
          peer = %{name: name, enabled: true, status: :online, allowed_domains: [:work]}
          Map.put(peer, :snapshot, snapshot)
        end
        |> Ontic.Fleet.Remote.agents()
        |> OnticWeb.RailPeers.put_started()

      sections = for {key, _label} <- OnticWeb.Live.Shell.groups(), do: {key, []}

      list =
        OnticWeb.RailList.list(sections,
          index: Ontic.ThreadGroups.empty(),
          peers: OnticWeb.RailPeers.peer_rows(agents, [], :all)
        )

      rows = for %{entries: entries} <- [list.needs | list.days], {:row, row} <- entries, do: row
      Map.new(rows, &{&1.there, {Enum.map(&1.under, fn u -> u.there end), &1.active}})
    end

    none = %{threads: 0, workers: 0, helpers: 0}
    lead_row = [{"lead", lead}]

    # The third reads the second over a link for work alone or for both domains.
    for serves <- [:work, :all] do
      worker = %{"state" => "running", "started_by_remote" => by.(serves)}
      assert sees.(worker, lead_row) == %{"lead" => {[ref], %{none | workers: 1}}}
    end

    worker = fn state -> %{"state" => state, "started_by_remote" => by.(:work)} end

    # One that needs the owner moves up and is seen there alone.
    assert %{"lead" => {[], ^none}, ^ref => {[], _}} = sees.(worker.("waiting"), lead_row)

    # Without the conversation, or with an older Ontic there, it stands alone.
    assert %{^ref => {[], ^none}, "other" => {[], _}} =
             sees.(worker.("running"), [{"other", "thread:" <> Ecto.UUID.generate()}])

    assert %{^ref => {[], ^none}, "lead" => {[], _}} = sees.(%{"state" => "running"}, lead_row)
    assert %{^ref => {[], ^none}} = sees.(%{"state" => "idle", "started_by_remote" => 7}, [])
  end

  @tag spec: "ontic.web.shell.req.linked_starters"
  test "a link hears who started a worker only when it serves the starter's domain" do
    named = fn by, serves ->
      ref = "adhoc-#{System.unique_integer([:positive])}"
      by = Map.merge(%{"peer" => "annex", "session_id" => @session}, by)

      insert_worker!(%{
        ticket_ref: ref,
        mode: :prompt,
        repo: "/tmp/x",
        domain: :work,
        status: :started,
        started_by_remote: by
      })

      DateTime.utc_now()
      |> OnticWeb.Peer.ReadController.build_snapshot(:all, serves)
      |> Map.fetch!("workers")
      |> Enum.find(&(&1["ref"] == ref))
      |> is_map_key("started_by_remote")
    end

    chat = "chat:" <> Ecto.UUID.generate()
    assert named.(%{"conversation" => chat, "domain" => "work"}, :work)
    assert named.(%{"conversation" => chat, "domain" => "personal"}, :all)
    refute named.(%{"conversation" => chat, "domain" => "personal"}, :work)
    # Without a conversation nobody said in which domain the starter reads.
    refute named.(%{"domain" => "work"}, :work)
    assert named.(%{"domain" => "work"}, :all)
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
               "[Ontic: triage-pm on annex, session annex/#{@session}, sent this with workers.message. Not from Owner.]\n\nRebase on main first."
           end)

    await_status(id, :idle)
    assert Repo.get!(Session, id).status != :ended
  end

  @tag spec: "ontic.domains.req.one_domain_messages"
  test "a project opened to a link for work takes a message for its worker, and nothing else", %{
    t: t,
    log: log
  } do
    File.write!(
      Ontic.Instances.peers_path(),
      ~s([{"name":"annex","ssh_target":"me@annex","allowed_domains":["work"]}])
    )

    File.chmod!(Ontic.Instances.peers_path(), 0o600)
    repo!(t, "api", :work)
    begin = %{"prompt" => "Water the plants.", "repo" => "octocat/api", "name" => "Plants"}

    %{"ticket" => ref} =
      call("work-key", :post, "/peer/v1/agent/workers/start", begin) |> json_response(200)

    follow_idle!(worker!(ref).session_id)
    {:ok, project} = Ontic.Projects.create(:owner, %{name: "Garden", domain: :personal})

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Move the worker for the test", fn _change ->
        {:ok,
         ref
         |> worker!()
         |> Ecto.Changeset.change(project_id: project.id, domain: :personal)
         |> Repo.update!()}
      end)

    act = fn path, status ->
      call("work-key", :post, "/peer/v1/agent/workers/#{path}", %{
        "ticket_ref" => ref,
        "text" => "Now the roses."
      })
      |> json_response(status)
    end

    unseen = %{"error" => "#{ref} has no worker."}
    assert act.("message", 422) == unseen

    {:ok, _} = Ontic.Projects.update_autonomy(:owner, project, %{"linked_messages" => true})
    assert %{"delivery" => "delivered"} = act.("message", 200)
    assert eventually(fn -> List.last(FakeHarness.prompts(log))["text"] =~ "Now the roses." end)

    assert act.("stop", 422) == unseen

    assert %{"workers" => [%{"ticket" => ^ref, "project" => "garden"} = seen]} =
             call("work-key", :get, "/peer/v1/agent/workers/status") |> json_response(200)

    assert Map.keys(seen) == ~w(project state ticket title)
  end

  @tag spec: "ontic.workers.remote_callers"
  @tag spec: "ontic.domains.req.remote_agent_scope"
  test "a work key never sees, stops or messages a personal worker", %{t: t} do
    worker_on!("adhoc-work-0001", :work)
    worker_on!("adhoc-home-0002", :personal)

    status = "/peer/v1/agent/workers/status"
    work = call("work-key", :get, status, %{"limit" => 50}) |> json_response(200)
    assert Enum.map(work["workers"], & &1["ticket"]) == ["adhoc-work-0001"]

    # Without a limit the ended ones are lines, and those of the other domain are not counted.
    assert %{"workers" => [], "ended" => %{"count" => 1, "newest" => [line]}} =
             call("work-key", :get, status) |> json_response(200)

    assert line =~ "adhoc-work-0001"

    all = call("personal-key", :get, status, %{"limit" => 50}) |> json_response(200)
    assert length(all["workers"]) == 2

    # The action reads the domain PeerAuth bound, whatever the request says.
    direct =
      build_conn()
      |> Plug.Conn.assign(:peer_name, "annex")
      |> Plug.Conn.assign(:peer_scope, :agent_work)
      |> AgentController.status(%{"domain" => "personal", "limit" => "50"})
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

  # The same call here, by an agent on this machine, and over the link.
  @tag spec: "ontic.workers.session_names_run"
  test "a session names one run of its ticket, here as from a linked machine", %{seeded: s} do
    ctx = s.pm |> Ontic.ToolsHelpers.session!() |> Ontic.ToolsHelpers.ctx()

    link = fn action, params ->
      conn = call("work-key", :post, "/peer/v1/agent/workers/#{action}", params)
      body = Jason.decode!(conn.resp_body)
      if conn.status == 200, do: {:ok, body}, else: {:error, body["error"]}
    end

    here = fn action, params ->
      with {:ok, answer} <- Ontic.Tools.Workers.call("workers.#{action}", params, ctx),
           do: {:ok, answer |> Jason.encode!() |> Jason.decode!()}
    end

    for {ask, n} <- Enum.with_index([here, link]) do
      ref = "adhoc-run-000#{n}"
      at = &DateTime.add(DateTime.utc_now(), &1)
      earlier = worker_session!(ref, %{status: :ended, inserted_at: at.(-60)})
      first = worker_session!(ref, %{status: :ended, inserted_at: at.(-40)})
      now = worker_session!(ref, %{status: :idle, inserted_at: at.(-20)})

      insert_worker!(%{
        ticket_ref: ref,
        mode: :prompt,
        repo: "/tmp/#{ref}",
        domain: :work,
        status: :started,
        session_id: first.id,
        session_ids: [earlier.id, first.id, now.id]
      })

      for {action, more} <- [{"stop", %{}}, {"message", %{"text" => "Hi."}}] do
        assert {:error, why} = ask.(action, Map.put(more, "ticket_ref", earlier.id))
        assert why =~ "an earlier run of #{ref}, which was started again since"
        unknown = Ecto.UUID.generate()
        assert {:error, no} = ask.(action, Map.put(more, "ticket_ref", unknown))
        assert no =~ unknown
      end

      assert Repo.reload!(now).status == :idle
      assert worker!(ref).stopped_at == nil

      # What resumed the run belongs to it, and so does its first session.
      named = if n == 0, do: first.id, else: now.id
      assert {:ok, %{"ticket" => ^ref}} = ask.("stop", %{"ticket_ref" => named})
      assert Repo.reload!(now).status == :ended
    end
  end

  @tag spec: "ontic.workers.session_names_run"
  test "a run that is being set up again is not the one of an earlier session" do
    old = worker_session!("adhoc-run-0009", %{status: :ended})

    insert_worker!(%{
      ticket_ref: "adhoc-run-0009",
      mode: :prompt,
      repo: "/tmp/run",
      domain: :work,
      status: :queued,
      session_ids: [old.id]
    })

    assert %{"error" => "That session is of an earlier run" <> _} =
             call("work-key", :post, "/peer/v1/agent/workers/stop", %{"ticket_ref" => old.id})
             |> json_response(422)

    assert worker!("adhoc-run-0009").status == :queued
  end

  @tag spec: "ontic.workers.session_names_run"
  @tag spec: "ontic.domains.req.remote_agent_scope"
  test "a work key learns nothing of a personal worker from its session" do
    session = worker_session!("adhoc-home-0003", %{status: :idle})
    worker_on!("adhoc-home-0003", :personal)

    for {method, path} <- [post: "stop", post: "message", get: "read"] do
      params = %{"ticket_ref" => session.id, "text" => "Hi."}
      answer = call("work-key", method, "/peer/v1/agent/workers/#{path}", params)
      assert json_response(answer, 422) == %{"error" => "#{session.id} has no worker."}
    end

    status = "/peer/v1/agent/workers/status"
    asked = %{"ticket_ref" => session.id}
    assert %{"workers" => []} = call("work-key", :get, status, asked) |> json_response(200)

    assert %{"workers" => [%{"ticket" => "adhoc-home-0003"}]} =
             call("personal-key", :get, status, asked) |> json_response(200)
  end

  defp start(params, status \\ 200),
    do: call("work-key", :post, "/peer/v1/agent/workers/start", params) |> json_response(status)

  defp stop(ref),
    do:
      call("work-key", :post, "/peer/v1/agent/workers/stop", %{"ticket_ref" => ref})
      |> json_response(200)

  defp became(id, key \\ "work-key", status \\ 200),
    do:
      call(key, :get, "/peer/v1/agent/workers/status", %{"start_id" => id})
      |> json_response(status)

  defp runs(ref),
    do: Repo.aggregate(from(s in Session, where: s.ticket_ref == ^ref), :count)

  @tag spec: "ontic.workers.linked_run_free"
  test "a worker takes over Run free from a linked start only when that start says so", %{t: t} do
    repo!(t, "api", :work)
    template!(%{permission: :ask})

    for {said, saved} <- [{%{"run_free" => true}, :run_free}, {%{}, nil}] do
      brief = %{"prompt" => "Review it.", "repo" => "octocat/api"}
      %{"ticket" => ref} = brief |> Map.merge(said) |> start()
      assert Ontic.Workers.permission(ref) == saved
      # It never reads as a pick of the owner.
      assert worker!(ref).permission == nil
    end
  end

  @tag spec: "ontic.workers.keeps_ask"
  test "the word ask counts always, on a ticket and a brief, and run_free only while it may", %{
    t: t
  } do
    repo!(t, "api", :work)
    assert Ontic.Agents.current_version(Ontic.Agents.get("worker")).permission == :run_free
    brief = %{"prompt" => "Review it.", "repo" => "octocat/api"}

    for work <- [brief, %{"ticket_ref" => "bw-9k1"}] do
      %{"ticket" => ref} = work |> Map.put("ask", true) |> start()
      assert {worker!(ref).permission, Ontic.Workers.permission(ref)} == {:ask, :ask}
      assert Repo.get!(Session, worker!(ref).session_id).mode == :ask
    end

    %{"ticket" => ref} = brief |> Map.put("run_free", true) |> start()
    assert Ontic.Workers.permission(ref) == :run_free
    :ok = Ontic.Safety.Switches.switch(:owner, :ask_first, false)
    assert Ontic.Workers.permission(ref) == nil
  end

  @tag spec: "ontic.workers.admission"
  test "a start that names no machine gets a word, and a machine without personal hears why" do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    path = Ontic.Instances.peers_path()
    File.write!(path, Jason.encode!([Map.put(entry, "spillover_here", true)]))
    File.chmod!(path, 0o600)

    ticket = %{"ticket_ref" => "bw-9k1", "place" => "auto"}
    assert %{"error" => _} = start(%{ticket | "place" => "anywhere"}, 422)
    assert %{"admission" => "ineligible"} = start(%{ticket | "ticket_ref" => "bw-none"})
    assert %{"admission" => "accepted"} = start(ticket)
    assert eventually(fn -> worker!("bw-9k1").status == :started end)

    path = "/peer/v1/agent/workers/status"
    assert %{"error" => why} = call("personal-key", :get, path) |> json_response(422)
    assert why =~ "does not let annex see anything personal."
  end

  defp link!(flags) do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    File.write!(Ontic.Instances.peers_path(), Jason.encode!([Map.merge(entry, flags)]))
    File.chmod!(Ontic.Instances.peers_path(), 0o600)
  end

  @tag spec: "ontic.access.req.peer_agent_acts"
  test "writing, asking and starting are allowed one by one" do
    acts = %{
      "may_ask_here" => [
        {:get, "/workers/status"},
        {:get, "/workers/read"},
        {:get, "/threads"},
        {:get, "/sessions/#{Ecto.UUID.generate()}"}
      ],
      "may_write_here" => [
        {:post, "/messages/deliver"},
        {:post, "/messages/from-chief"},
        {:post, "/messages/to-operator"},
        {:post, "/workers/message"}
      ],
      "may_start_here" => [
        {:post, "/workers/start"},
        {:post, "/workers/stop"},
        {:post, "/threads"},
        {:post, "/no-such-route"}
      ]
    }

    calls = for {flag, routes} <- acts, route <- routes, do: {flag, route}
    refused = " in #{Ontic.Instances.name()}'s link to annex."

    blocked? = fn {method, path} ->
      conn = call("work-key", method, "/peer/v1/agent" <> path)
      conn.status == 422 and Jason.decode!(conn.resp_body)["error"] =~ refused
    end

    for {flag, _routes} <- acts do
      # Alone, on a link that lets the machine in for nothing else.
      link!(%{"may_call_here" => false, flag => true})

      for {needs, route} <- calls,
          elem(route, 1) != "/no-such-route",
          do: assert({needs, route, blocked?.(route)} == {needs, route, needs != flag})

      assert call("operator-key", :get, "/peer/v1/snapshot").status == 401

      # And off, on a link that lets it in for everything.
      link!(%{flag => false})

      for {needs, route} <- calls,
          elem(route, 1) != "/no-such-route",
          do: assert({needs, route, blocked?.(route)} == {needs, route, needs == flag})

      assert call("operator-key", :get, "/peer/v1/snapshot").status == 200
    end

    # A file from before the three, and an older entry that turns the machine away.
    link!(%{})
    refute Enum.any?(calls, &blocked?.(elem(&1, 1)))
    link!(%{"may_call_here" => false})

    for {_flag, {method, path}} <- calls,
        path != "/no-such-route",
        do: assert(call("work-key", method, "/peer/v1/agent" <> path).status == 401)
  end

  @tag spec: "ontic.access.req.peer_agent_acts"
  test "a machine still looks after the worker it started once starts are off", %{t: t} do
    repo!(t, "api", :work)
    id = Ecto.UUID.generate()

    %{"ticket" => ref} =
      start(%{"prompt" => "Review it.", "repo" => "octocat/api", "start_id" => id})

    assert eventually(fn -> worker!(ref).status == :started end)
    link!(%{"may_call_here" => false, "may_write_here" => true})

    assert %{"error" => why} = start(%{"prompt" => "More.", "repo" => "octocat/api"}, 422)
    assert why =~ "does not let annex start work there. The owner can allow it"
    assert %{"start" => "current"} = became(id)
    status = call("work-key", :get, "/peer/v1/agent/workers/status", %{"ticket_ref" => ref})
    assert %{"workers" => [_]} = json_response(status, 200)
    assert call("work-key", :get, "/peer/v1/agent/workers/status").status == 422

    # One the owner started here is not its own.
    started_by = fn who ->
      Ontic.Ledger.transact({:system, :test}, "Who started it", fn _change ->
        {:ok, ref |> worker!() |> Ecto.Changeset.change(started_by_remote: who) |> Repo.update!()}
      end)
    end

    {:ok, _} = started_by.(nil)

    params = %{"ticket_ref" => ref}
    refused = call("work-key", :post, "/peer/v1/agent/workers/stop", params)
    assert json_response(refused, 422)["error"] =~ "stop a worker it did not start there."

    remote = %{"peer" => "annex", "agent" => "a", "session_id" => @session, "domain" => "work"}

    # Another machine has started the ticket again, so the old id tells nothing of that run.
    {:ok, _} = started_by.(%{"peer" => "sparebox"})
    assert %{"error" => _} = became(id, "work-key", 422)
    assert %{"start" => "unknown"} = became(Ecto.UUID.generate())

    {:ok, _} = started_by.(remote)

    stop(ref)
  end

  @tag spec: "ontic.workers.start_once"
  test "the same start twice is one worker, also when both come at once or it was stopped", %{
    t: t
  } do
    repo!(t, "api", :work)
    id = Ecto.UUID.generate()
    brief = %{"prompt" => "Review the retry logic.", "repo" => "octocat/api", "start_id" => id}

    [%{"ticket" => ref}, %{"ticket" => ref}] =
      1..2 |> Enum.map(fn _ -> Task.async(fn -> start(brief) end) end) |> Task.await_many(30_000)

    assert %{"start_id" => ^id, "start" => "current"} = start(brief)
    assert %{"start" => "current", "workers" => [%{"ticket" => ^ref}]} = became(id)
    assert eventually(fn -> worker!(ref).session_id != nil end)

    stop(ref)
    again = start(brief)
    assert %{"ticket" => ^ref, "start" => "current"} = again
    assert again["message"] =~ "is not running now. Nothing new started."
    assert runs(ref) == 1

    # The same words under a new id are new work.
    assert %{"ticket" => other} = start(%{brief | "start_id" => Ecto.UUID.generate()})
    assert other != ref
  end

  @tag spec: "ontic.workers.start_once"
  test "a late repeat of an earlier start makes no third run", _ctx do
    [first, second, third] = for _ <- 1..3, do: Ecto.UUID.generate()
    ticket = &%{"ticket_ref" => "bw-9k1", "start_id" => &1}

    assert %{"ticket" => "bw-9k1", "start" => "current"} = start(ticket.(first))
    stop("bw-9k1")
    assert %{"start" => "current"} = start(ticket.(second))
    assert runs("bw-9k1") == 2

    # Another start finds the second run, and is remembered with it.
    assert %{"start" => "current", "message" => message} = start(ticket.(third))
    assert message =~ "already has a worker"
    stop("bw-9k1")

    assert %{"start" => "replaced"} = start(ticket.(first))
    assert %{"start" => "current"} = start(ticket.(second))
    assert %{"start" => "current"} = start(ticket.(third))
    assert runs("bw-9k1") == 2

    assert %{"start" => "replaced", "workers" => [%{"ticket" => "bw-9k1"}]} = became(first)
    assert %{"start" => "unknown", "workers" => []} = became(Ecto.UUID.generate())
    assert %{"start" => "unknown"} = became("not an id")

    listed =
      &Enum.find(OnticWeb.Peer.ReadController.build_snapshot()["workers"], fn w ->
        w["ref"] == &1
      end)

    assert listed.("bw-9k1")["start_ids"] == [second, third]

    # A start from this machine is a run of its own.
    assert {:ok, _} = Ontic.Workers.start(Ontic.Workers.owner(), "bw-9k1")
    assert %{"start" => "replaced"} = became(second)
    refute Map.has_key?(listed.("bw-9k1"), "start_ids")
  end

  @tag spec: "ontic.workers.start_once"
  test "a retry goes on with its start, and a work key does not learn of a personal one" do
    id = Ecto.UUID.generate()

    insert_worker!(%{
      ticket_ref: "adhoc-home-0003",
      mode: :prompt,
      repo: "/tmp/home",
      domain: :personal,
      status: :failed,
      start_ids: [id]
    })

    assert %{"domain" => "personal"} = became(id, "work-key", 409)
    assert %{"start" => "current"} = became(id, "personal-key")

    brief = %{"prompt" => "Tidy.", "repo" => "octocat/api", "start_id" => id}
    assert %{"error" => "That start is not one this key can see."} = start(brief, 422)

    _ = Ontic.Workers.retry(Ontic.Workers.owner(), "adhoc-home-0003", stuck: true)
    assert worker!("adhoc-home-0003").start_ids == [id]
  end

  @tag spec: "ontic.workers.remote_callers"
  @tag spec: "ontic.workers.next_round"
  test "a linked machine reads a worker under its key's domain, and hears which turn ended" do
    read = fn key, ref ->
      conn = call(key, :get, "/peer/v1/agent/workers/read", %{"ticket_ref" => ref})
      {conn.status, Jason.decode!(conn.resp_body)}
    end

    id = Ecto.UUID.generate()
    start(%{"ticket_ref" => "bw-9k1", "start_id" => id})
    session = worker!("bw-9k1").session_id
    assert {200, %{"ticket" => "bw-9k1", "tool_calls" => _}} = read.("work-key", "bw-9k1")

    insert_worker!(%{
      ticket_ref: "adhoc-home-0004",
      mode: :prompt,
      repo: "/tmp/home",
      domain: :personal,
      status: :failed
    })

    assert {422, %{"error" => "adhoc-home-0004 has no worker."}} =
             read.("work-key", "adhoc-home-0004")

    assert {200, %{"ticket" => "adhoc-home-0004"}} = read.("personal-key", "adhoc-home-0004")

    assert eventually(fn ->
             match?(%{"workers" => [%{"state" => "idle", "turn" => 1}]}, became(id))
           end)

    listed =
      Enum.find(
        OnticWeb.Peer.ReadController.build_snapshot()["workers"],
        &(&1["ref"] == "bw-9k1")
      )

    assert %{"turn" => 1, "session_id" => ^session} = listed
  end

  @tag spec: "ontic.workers.remote_callers"
  test "the agent routes take only agent keys, and the read routes no agent key" do
    assert call("operator-key", :get, "/peer/v1/agent/workers/status").status == 403
    assert call("work-key", :get, "/peer/v1/snapshot").status == 403
    assert call("wrong-key", :get, "/peer/v1/agent/workers/status").status == 401
  end

  @tag spec: ["ontic.workers.effort", "ontic.workers.remote_callers"]
  test "a linked start takes an effort, checked against the worker's model here", %{t: t} do
    repo!(t, "api", :work)
    brief = %{"prompt" => "Review it.", "repo" => "octocat/api", "harness" => "claude"}
    start = &call("work-key", :post, "/peer/v1/agent/workers/start", Map.put(brief, "effort", &1))

    assert %{"error" => why} = start.("ultra") |> json_response(422)
    assert why =~ "has no effort level ultra. It takes low, "
    assert Repo.aggregate(Ontic.Workers.Worker, :count) == 0

    assert %{"ticket" => ref, "effort" => "high"} = start.("high") |> json_response(200)
    assert Repo.get!(Session, worker!(ref).session_id).effort == :high
  end

  @only_work "This link is for Work only. Name a work login, or none."

  @tag spec: "ontic.domains.req.link_logins"
  test "over a link for work only no worker starts on a personal login", %{t: t} do
    repo!(t, "api", :work)
    brief = %{"prompt" => "Review the retry logic.", "repo" => "octocat/api"}
    start = &call("work-key", :post, "/peer/v1/agent/workers/start", Map.merge(brief, &1))

    link!(%{"allowed_domains" => ["work"]})
    personal = %{"profile" => "personal", "name" => "One"}
    assert %{"error" => @only_work} = personal |> start.() |> json_response(422)

    # That the login is turned off here is nothing for that machine either.
    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, "personal"}, true)
    assert %{"error" => @only_work} = personal |> start.() |> json_response(422)
    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, "personal"}, false)
    assert Repo.aggregate(Ontic.Workers.Worker, :count) == 0

    ref = %{"name" => "Two"} |> start.() |> json_response(200) |> Map.fetch!("ticket")
    assert Repo.get!(Session, worker!(ref).session_id).profile == "work"

    # A link with both domains keeps the rule of this machine.
    link!(%{"allowed_domains" => ["work", "personal"]})
    assert start.(%{personal | "name" => "Three"}) |> json_response(200)
  end

  @tag spec: "ontic.domains.req.link_logins"
  test "a queued worker starts under the link as it is by then", %{t: t} do
    repo = repo!(t, "api", :work)

    for {ref, by} <- [{"adhoc-far-1", %{"peer" => "annex"}}, {"adhoc-here-1", nil}] do
      insert_worker!(%{
        ticket_ref: ref,
        mode: :prompt,
        repo: repo,
        domain: :work,
        status: :queued,
        queued_at: DateTime.utc_now(),
        profile: "personal",
        harness: :claude,
        started_by_remote: by
      })
    end

    link!(%{"allowed_domains" => ["work"]})
    Ontic.Workers.promote()
    assert eventually(fn -> worker!("adhoc-far-1").status == :failed end)
    assert worker!("adhoc-far-1").error =~ @only_work
    assert eventually(fn -> worker!("adhoc-here-1").status != :queued end)
    refute to_string(worker!("adhoc-here-1").error) =~ @only_work
  end

  @tag spec: "ontic.domains.req.link_logins"
  test "over a link for work only no thread opens on a personal login", %{t: _t} do
    link!(%{"allowed_domains" => ["work"]})
    before = Repo.aggregate(Ontic.Threads.Thread, :count)

    params = %{
      "title" => "Retries",
      "brief" => "Look at the retries.",
      "project" => "triage",
      "harness" => "claude",
      "profile" => "personal"
    }

    assert %{"error" => @only_work} =
             call("work-key", :post, "/peer/v1/agent/threads", params) |> json_response(422)

    assert Repo.aggregate(Ontic.Threads.Thread, :count) == before
  end

  @tag spec: "ontic.workers.crash_words"
  test "the list that a linked machine reads says that a worker crashed, and its last error" do
    insert_worker!(%{ticket_ref: "bw-9k1", repo: "/tmp/x", domain: :work, status: :started})
    session = worker_session!("bw-9k1")

    session
    |> Ecto.Changeset.change(
      status: :ended,
      end_reason: :crashed,
      ended_at: DateTime.utc_now(),
      stderr_tail: "warning: slow\nout of memory\n"
    )
    |> Repo.update!()

    snapshot = OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, :all)
    workers = snapshot |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("workers")

    assert %{"crashed" => true, "last_error" => "out of memory"} =
             Enum.find(workers, &(&1["ref"] == "bw-9k1"))
  end
end
