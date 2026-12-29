defmodule Ontic.Tools.StatusThreadsTest do
  # status.threads (DISCOVER1): the sidebar's threads as of `now`, with the
  # handle messages.send takes, filtered by the caller's domain before
  # anything else, and listed on another machine through its agent
  # endpoint. The peer answers through Req.Test.
  use Ontic.DataCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers

  alias Ontic.{FleetStub, Instances, Ledger, Projects, Repo, Threads, Tools}
  alias Ontic.Holds.Hold

  setup :clean_secrets

  setup do
    s = seed!()
    {:ok, fix} = Threads.create(s.triage, %{title: "Fix login"}, by: :owner)
    {:ok, hi} = Threads.create_standalone(%{title: "Hi", agent: s.chief}, by: :owner)
    %{s: s, fix: fix, hi: hi}
  end

  defp threads(session, args, now \\ later()),
    do: Tools.call(ctx(session, now), "status.threads", args)

  defp later, do: DateTime.add(DateTime.utc_now(), 1, :minute)
  defp row(rows, to), do: Enum.find(rows, &(&1.to == to))

  defp hold!(session) do
    n = System.unique_integer([:positive]) + 800_000

    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "An ask", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :ask,
           target: "Which branch?",
           status: :pending,
           agent_id: session.agent_id,
           session_id: session.id
         })}
      end)

    hold
  end

  defp put_thread!(thread, changes),
    do: thread |> Ecto.Changeset.change(changes) |> Repo.update!()

  @tag spec: "ontic.tools.status_threads"
  @tag spec: "ontic.house.req.descriptions_shown"
  test "lists canonical chats, open threads, groups, and listed workers with their handles, busy first",
       %{s: s, fix: fix, hi: hi} do
    {:ok, _group} = Ontic.ThreadGroups.create("Login work", [{:thread, fix.id}])
    {:ok, fix} = Threads.update(fix, %{description: "Login fails after reset."}, by: :owner)
    fix = put_thread!(fix, worktree_branch: "fix/login")
    session!(s.pm, %{status: :running})
    session!(s.worker, %{kind: :worker, ticket_ref: "ont-9", project_id: s.triage.id})

    session!(s.worker, %{
      kind: :worker,
      ticket_ref: "ont-8",
      status: :ended,
      end_reason: :finished,
      ended_at: DateTime.utc_now()
    })

    {:ok, untitled} = Threads.create_standalone(%{agent: s.chief}, by: :owner)
    chief = session!(s.chief)

    assert {:ok, %{instance: _, total: total, truncated: false, threads: rows}} =
             threads(chief, %{"status" => "all", "limit" => 50})

    assert total == length(rows)

    assert %{kind: :chat, title: "Triage PM", status: :working, project: "triage", lead: true} =
             row(rows, "triage-pm")

    refute Map.has_key?(row(rows, fix.id), :lead)

    assert %{
             kind: :project_thread,
             title: "Fix login",
             description: "Login fails after reset.",
             agent_slug: "triage-pm",
             project: "triage",
             group: "Login work",
             worktree_branch: "fix/login",
             thread_id: fix_id,
             status: :off,
             settled: false
           } = row(rows, fix.id)

    assert fix_id == fix.id
    assert %{kind: :standalone_thread, title: "Hi", agent: "Chief of staff"} = row(rows, hi.id)
    assert %{kind: :standalone_thread, title: "New thread"} = row(rows, untitled.id)

    assert %{kind: :worker, title: "ont-9", status: :working, project: "triage"} =
             row(rows, "ont-9")

    refute row(rows, "ont-8")
    refute Map.has_key?(row(rows, hi.id), :project)

    {busy, rest} = Enum.split_while(rows, &(&1.status in [:waiting, :working, :stuck]))

    assert Enum.map(busy, & &1.to) |> Enum.sort() ==
             Enum.sort(["triage-pm", "ont-9", "chief-of-staff"])

    assert rest ==
             Enum.sort_by(rest, &{-DateTime.to_unix(&1.last_active_at, :microsecond), &1.to})
  end

  @tag spec: "ontic.tools.status_threads"
  test "a work caller never sees, counts or finds a personal thread or agent", %{s: s, hi: hi} do
    pm = session!(s.pm)
    chief = session!(s.chief)

    {:ok, %{total: work_total, threads: work_rows}} = threads(pm, %{"status" => "all"})
    {:ok, %{total: all_total, threads: all_rows}} = threads(chief, %{"status" => "all"})

    refute row(work_rows, hi.id)
    refute row(work_rows, "chief-of-staff")
    assert row(all_rows, hi.id)
    assert row(all_rows, "chief-of-staff")
    assert work_total == length(work_rows)
    assert all_total == work_total + length(all_rows -- work_rows)

    assert {:ok, %{total: 0, threads: []}} = threads(pm, %{"q" => "hi", "status" => "all"})

    assert threads(pm, %{"agent" => "chief-of-staff"}) ==
             {:error, "Unknown agent chief-of-staff."}

    env = Ontic.ToolsHelpers.env_project!()
    assert threads(pm, %{"project" => env.slug}) == {:error, "Unknown project #{env.slug}."}
    assert {:ok, %{threads: []}} = threads(chief, %{"project" => env.slug})
  end

  @tag spec: "ontic.tools.status_threads"
  @tag spec: "ontic.tools.status_deterministic"
  test "status, q, project, agent, limit, and now filter threads accurately and omit archived rows",
       %{s: s, fix: fix} do
    {:ok, waiting} = Threads.create(s.triage, %{title: "Waits on you"}, by: :owner)
    {:ok, _} = Threads.settle(waiting)
    hold!(session!(s.pm, %{thread_id: waiting.id, status: :idle}))

    {:ok, later_on} = Threads.create(s.triage, %{title: "Later on"}, by: :owner)
    {:ok, later_on} = Threads.snooze(later_on, DateTime.add(DateTime.utc_now(), 1, :day))

    {:ok, done} = Threads.create(s.triage, %{title: "Done for now"}, by: :owner)
    {:ok, _} = Threads.settle(done)

    {:ok, gone} = Threads.create(s.triage, %{title: "Gone"}, by: :owner)
    {:ok, _} = Threads.archive(gone)

    pm = session!(s.pm)
    {:ok, %{threads: active}} = threads(pm, %{"project" => "triage", "limit" => 50})
    {:ok, %{threads: settled}} = threads(pm, %{"status" => "settled", "limit" => 50})
    {:ok, %{threads: all}} = threads(pm, %{"status" => "all", "limit" => 50})

    assert %{status: :waiting, settled: false} = row(active, waiting.id)
    assert row(active, fix.id)
    refute row(active, later_on.id)
    refute row(active, done.id)
    assert Enum.map(settled, & &1.to) |> Enum.sort() == Enum.sort([later_on.id, done.id])
    refute row(all, gone.id)

    chief = session!(s.chief)
    assert {:ok, %{total: 1, threads: [%{to: to}]}} = threads(chief, %{"q" => "fIX"})
    assert to == fix.id

    assert {:ok, %{total: total, truncated: true, threads: [_one]}} =
             threads(chief, %{"limit" => 1})

    assert total > 1

    assert threads(chief, %{"status" => "open"}) ==
             {:error, "status must be one of active, settled, all."}

    an_hour_ago = DateTime.add(DateTime.utc_now(), -1, :hour)
    assert {:ok, %{threads: before}} = threads(chief, %{"status" => "all"}, an_hour_ago)
    refute row(before, fix.id)
  end

  @tag spec: "ontic.tools.status_threads"
  test "remote status.threads uses caller key, blocks work callers on personal-only peers, and explains unknown peers",
       %{s: s} do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)

    peers! = fn domains ->
      File.mkdir_p!(Path.dirname(Instances.peers_path()))

      File.write!(
        Instances.peers_path(),
        Jason.encode!([
          %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => domains}
        ])
      )

      File.chmod!(Instances.peers_path(), 0o600)
    end

    test = self()

    serve = fn answer ->
      Req.Test.stub(Ontic.Req, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        send(
          test,
          {:peer_request,
           %{
             method: conn.method,
             path: conn.request_path,
             query: conn.query_params,
             key: Plug.Conn.get_req_header(conn, "authorization")
           }}
        )

        answer.(conn)
      end)
    end

    peers!.(["work", "personal"])

    serve.(fn conn ->
      Req.Test.json(conn, %{
        "instance" => "annex-own-name",
        "total" => 1,
        "truncated" => false,
        "threads" => [%{"to" => "triage-pm", "kind" => "chat", "title" => "Triage PM"}]
      })
    end)

    chief = session!(s.chief)

    assert {:ok,
            %{"instance" => "annex", "total" => 1, "threads" => [%{"to" => "annex/triage-pm"}]}} =
             threads(chief, %{"instance" => "annex", "q" => "triage", "limit" => 5})

    assert_received {:peer_request,
                     %{
                       method: "GET",
                       path: "/peer/v1/agent/threads",
                       query: %{"q" => "triage", "limit" => "5"},
                       key: ["Bearer personal-key"]
                     }}

    assert {:ok, %{instance: "homebox"}} = threads(chief, %{"instance" => "homebox"})

    peers!.(["personal"])
    serve.(fn conn -> Req.Test.json(conn, %{"threads" => []}) end)

    assert threads(session!(s.pm), %{"instance" => "annex"}) ==
             {:error, "annex holds only personal threads, which a work session cannot list."}

    refute_received {:peer_request, _}

    peers!.(["work"])
    serve.(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)
    pm = session!(s.pm)

    assert threads(pm, %{"instance" => "annex"}) ==
             {:error, "annex runs an Ontic without that request yet. Update it there."}

    assert {:error, "This machine has no peer named swept." <> _} =
             threads(pm, %{"instance" => "swept"})
  end

  @tag spec: ["ontic.tools.status_elsewhere", "ontic.tools.status_usage"]
  test "the other status tools read a named machine too, and say when it answered", %{s: s} do
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    peer = %{name: "annex", ssh_target: "me@annex", allowed_domains: ["personal"]}
    File.write!(Instances.peers_path(), Jason.encode!([peer]))
    File.chmod!(Instances.peers_path(), 0o600)

    Req.Test.stub(Ontic.Req, fn conn ->
      row = %{"id" => "s-1", "path" => "/sessions/s-1"}

      case {conn.method, conn.request_path} do
        {"GET", "/peer/v1/agent/waiting"} ->
          Req.Test.json(conn, %{"waiting" => 2})

        {"GET", "/peer/v1/agent/worker-sessions"} ->
          Req.Test.json(conn, %{"workers" => [row]})

        {"GET", "/peer/v1/agent/sessions"} ->
          Req.Test.json(conn, %{"live" => [], "ended" => [row]})

        # An older Ontic has no such route.
        {"GET", "/peer/v1/agent/usage"} ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    chief = ctx(session!(s.chief))
    ask = &Tools.call(chief, &1, %{"instance" => "annex"})

    assert {:ok, %{"waiting" => 2, "instance" => "annex", "read_at" => %DateTime{} = at}} =
             ask.("status.waiting")

    assert DateTime.diff(DateTime.utc_now(), at) in 0..5
    there = "/instances/annex/sessions/s-1"
    assert {:ok, %{"workers" => [%{"path" => ^there}]}} = ask.("status.workers")
    assert {:ok, %{"ended" => [%{"path" => ^there}]}} = ask.("status.sessions")

    assert ask.("status.usage") ==
             {:error, "annex runs an Ontic without that request yet. Update it there."}

    pm = ctx(session!(s.pm))

    for tool <- ~w(status.waiting status.workers status.sessions status.usage) do
      assert {:error, "annex holds only personal " <> _} =
               Tools.call(pm, tool, %{"instance" => "annex"})
    end
  end
end
