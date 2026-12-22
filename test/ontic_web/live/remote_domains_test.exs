defmodule OnticWeb.RemoteDomainsTest do
  # Domains across machines (FC4): each snapshot row names its key and
  # domain, a snapshot read under a focus asks for that domain alone, and
  # a work host (annex) reading a two-domain peer (homebox) starts at Work,
  # shows homebox's personal threads once the owner switches, opens and
  # messages one with only a quiet note, and hides them again on Work in
  # every tab.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 1, env_pm!: 0]

  alias Ontic.{FleetStub, Instances, Ledger, Repo, ToolsHelpers}
  alias Ontic.Fleet.{Peer, Store}
  alias Ontic.Workers.Worker
  alias OnticWeb.DomainFocus
  alias OnticWeb.Peer.ReadController

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    %{s: ToolsHelpers.seed!()}
  end

  defp worker!(ref, domain) do
    {:ok, {_change, worker}} =
      Ledger.transact(:owner, "Queue a worker for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Ticket #{ref}",
           board: "triage",
           repo: "owner/repo",
           domain: domain,
           status: :queued,
           queued_at: DateTime.utc_now()
         })}
      end)

    worker
  end

  defp by_slug(snapshot), do: Map.new(snapshot["agents"], &{&1["slug"], &1})

  @tag spec: "ontic.domains.req.peer_domains"
  test "each snapshot agent and worker names a stable key and its domain, and a focus leaves the other domain out",
       %{s: s} do
    %{agent: home} = env_pm!()
    worker!("bw-home-1", :personal)
    worker!("bw-work-1", :work)

    all = ReadController.build_snapshot(DateTime.utc_now(), :all)
    agents = by_slug(all)

    assert %{"key" => key, "domain" => :work} = agents["triage-pm"]
    assert key == "chat:" <> s.pm.id
    assert %{"key" => "chat:" <> _, "domain" => :personal} = agents["env-pm"]
    assert agents["env-pm"]["key"] == "chat:" <> home.id
    assert %{"domain" => nil} = agents["chief-of-staff"]

    workers = Map.new(all["workers"], &{&1["ref"], &1})
    assert %{"key" => "worker:bw-home-1", "domain" => :personal} = workers["bw-home-1"]
    assert %{"key" => "worker:bw-work-1", "domain" => :work} = workers["bw-work-1"]

    work = ReadController.build_snapshot(DateTime.utc_now(), :work)
    assert Map.has_key?(by_slug(work), "triage-pm")
    assert Map.has_key?(by_slug(work), "chief-of-staff")
    refute Map.has_key?(by_slug(work), "env-pm")
    assert Enum.map(work["workers"], & &1["ref"]) == ["bw-work-1"]

    personal = ReadController.build_snapshot(DateTime.utc_now(), :personal)
    refute Map.has_key?(by_slug(personal), "triage-pm")
    assert Map.has_key?(by_slug(personal), "env-pm")
  end

  # homebox as annex reads it: the Triage PM (work) and Home PM (personal)
  # both working, the snapshot cut to the domain the read asks for. Home
  # PM's thread streams a page and takes sends.
  defp homebox! do
    test = self()

    agents = [
      %{
        "slug" => "triage-pm",
        "name" => "Triage PM",
        "presence" => "working",
        "domain" => "work"
      },
      %{"slug" => "home-pm", "name" => "Home PM", "presence" => "working", "domain" => "personal"}
    ]

    FleetStub.peer!("homebox", %{allowed_domains: [:work, :personal]})

    FleetStub.serve(
      fn conn ->
        shown =
          case URI.decode_query(conn.query_string) do
            %{"domains" => domain} -> Enum.filter(agents, &(&1["domain"] == domain))
            _all -> agents
          end

        FleetStub.snapshot_json(conn, %{"agents" => shown})
      end,
      fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/peer/v1/operator/threads/home-pm/stream"} ->
            {owner, ref} = conn.private.req_private.ontic_thread

            page = %{
              "thread" => %{
                "slug" => "home-pm",
                "kind" => "chat",
                "name" => "Home PM",
                "harness" => "claude",
                "profile" => "personal",
                "domain" => "personal",
                "permission" => "ask"
              },
              "entries" => [],
              "status" => "idle"
            }

            send(
              owner,
              {:remote_thread, ref, {:data, "event: page\ndata: #{Jason.encode!(page)}\n\n"}}
            )

            receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))

          {"POST", path} ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            send(test, {:posted, path, Jason.decode!(body)})
            Req.Test.json(conn, %{"outcome" => "ok"})
        end
      end
    )

    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
    start_supervised!({Peer, name: "homebox", callers: [self()]})
    assert_receive {:fleet_changed, "homebox", :snapshot}, 5_000
  end

  defp shows?(view, selector) do
    eventually(fn ->
      render(view)
      has_element?(view, selector)
    end)
  end

  defp hides?(view, selector) do
    eventually(fn ->
      render(view)
      not has_element?(view, selector)
    end)
  end

  @tag spec: [
         "ontic.domains.req.peer_domains",
         "ontic.web.shell.req.domain_focus",
         "ontic.web.threads.req.remote_thread"
       ]
  test "a work host starts at Work, shows a peer's personal thread on All, opens and messages it with a quiet note, and hides it again on Work",
       %{conn: conn} do
    Ontic.TestEnv.put(Instances.Config, domains: [:work])
    Ontic.TestEnv.put(:default_domain_focus, :work)
    assert Instances.work_default?()
    homebox!()

    {:ok, threads, _html} = live(conn, "/threads")
    render_async(threads)
    assert has_element?(threads, "#peer-thread-homebox--triage-pm")
    refute has_element?(threads, "#peer-thread-homebox--home-pm")
    refute Enum.any?(Ontic.Fleet.Remote.agents(), &(&1.slug == "home-pm"))

    DomainFocus.set(:all)
    assert shows?(threads, "#peer-thread-homebox--home-pm")

    assert has_element?(
             threads,
             "#peer-thread-homebox--home-pm[href='/instances/homebox/chat/home-pm']"
           )

    {:ok, thread, _html} = live(conn, "/instances/homebox/chat/home-pm")
    assert shows?(thread, "#remote-note")
    # The machine shows once, with its mark, in the note.
    assert has_element?(thread, "#remote-note [data-instance=homebox]")
    refute has_element?(thread, "#thread-instance")
    refute has_element?(thread, "#remote-offline")
    refute has_element?(thread, "#composer[data-off]")
    refute has_element?(thread, "#composer-send[disabled]")

    thread
    |> element("#composer")
    |> render_hook("send", %{"text" => "Water the plants", "message_id" => "m-home"})

    assert_receive {:posted, "/peer/v1/operator/threads/home-pm/send",
                    %{"text" => "Water the plants"}}

    DomainFocus.set(:work)
    assert hides?(threads, "#peer-thread-homebox--home-pm")
    assert has_element?(threads, "#peer-thread-homebox--triage-pm")
    assert has_element?(thread, "#thread-title", "Home PM")
    assert Store.get("homebox").status == :online
  end
end
