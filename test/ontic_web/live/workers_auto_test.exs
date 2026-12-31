Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.WorkersAutoTest do
  # Auto in the New worker sheet: which machine is asked, and what the page does
  # with a no, a start that runs there and a start with no answer.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.workers.setup_auto"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers, Workers, WorkersHelpers}
  alias Ontic.Ops.Capacity.Speed

  @start "/peer/v1/operator/workers/start"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
    t = WorkersHelpers.boards!(%{"triage" => [project: "triage", tickets: ~w(bw-ev4)]})
    # A start on this machine only queues, so it runs nothing.
    WorkersHelpers.cap!(0)
    {:ok, key: Ontic.Bw.Identity.peer_key(t.boards["triage"])}
  end

  # annex with room, whose start answers what the test put in the agent it gets back.
  defp annex!(key, answer, capabilities \\ %{}) do
    test = self()
    answers = start_supervised!({Agent, fn -> answer end})

    known = %{
      "harnesses" => ["claude", "codex"],
      "profiles" => %{"claude" => ["work", "personal"], "codex" => ["work"]},
      "page_places" => true
    }

    capacity = %{"cores" => 64, "cpu_free" => 0.9, "free_cores" => 60, "speed" => 100.0}

    snapshot = %{
      "capabilities" => Map.merge(known, capabilities),
      "capacity" => Map.put(capacity, "speed_test", Speed.version()),
      "host_load" => %{"load1" => 32.0, "cores" => 64}
    }

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case conn.request_path do
        @start ->
          send(test, {:asked, Jason.decode!(body)})

          case Agent.get(answers, & &1) do
            none when none in [:none, :away] -> Req.Test.transport_error(conn, :timeout)
            {status, why} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{error: why})
            answer -> Req.Test.json(conn, answer)
          end

        "/peer/v1/tickets/bw-ev4" ->
          if Agent.get(answers, & &1) == :away,
            do: Req.Test.transport_error(conn, :timeout),
            else:
              Req.Test.json(conn, %{
                "title" => "Theirs",
                "board" => "/srv/triage",
                "board_key" => key
              })

        _other ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    answers
  end

  defp auto!(conn) do
    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)
    view |> element("#start-worker") |> render_click()
    view |> element("#worker-setup-machine-Auto") |> render_click()
    assert has_element?(view, "#worker-setup-machine-Auto[aria-checked=true]")
    view |> form("#worker-setup-form", %{"ticket_ref" => "bw-ev4"}) |> render_change()
    render_async(view)
    view
  end

  defp submit(view) do
    view
    |> form("#worker-setup-form", %{"ticket_ref" => "bw-ev4", "pair" => "codex:work"})
    |> render_submit()

    render_async(view)
  end

  defp accepted, do: %{"admission" => "accepted", "ticket" => "bw-ev4", "status" => "starting"}

  test "the machine with the most room takes it, and the page says where", %{conn: conn, key: key} do
    annex!(key, accepted())
    view = auto!(conn)
    assert has_element?(view, "#worker-setup-machine-annex", "annex 0.50×")
    submit(view)

    assert_received {:asked, %{"place" => "spread", "start_id" => _id} = body}
    assert %{"board" => "/srv/triage", "board_key" => ^key, "profile" => "work"} = body
    assert has_element?(view, "#toast-info", "Started a worker on bw-ev4 on annex.")
    refute has_element?(view, "#worker-setup")
    assert Workers.get("bw-ev4") == nil
  end

  test "a machine that says busy or takes no work leaves it to this one", %{conn: conn, key: key} do
    answers = annex!(key, %{"admission" => "ineligible", "message" => "annex takes no work."})
    submit(auto!(conn))
    assert_received {:asked, _body}
    assert Workers.get("bw-ev4").status == :queued

    # Its branch may be here now, so nobody else is asked again.
    Agent.update(answers, fn _ -> accepted() end)
    submit(auto!(conn))
    refute_received {:asked, _body}
  end

  test "a release that would not check its switch is not asked", %{conn: conn, key: key} do
    annex!(key, accepted(), %{"page_places" => false, "start_places" => true})
    submit(auto!(conn))
    refute_received {:asked, _body}
    assert Workers.get("bw-ev4").status == :queued
  end

  test "a brief goes there too, on the picked login and with its own words", %{
    conn: conn,
    key: key
  } do
    owner = self()
    on_exit(fn -> Ontic.Repos.Catalog.reset_owner!(owner) end)
    path = Path.join(Ontic.TestTmp.physical_dir!("auto-brief"), "api")
    File.mkdir_p!(Path.join(path, ".git"))

    :ok =
      Ontic.Repos.Catalog.put_for_test(%{
        repo_key: "octocat/api",
        basename: "api",
        display_name: "api",
        path: path,
        alternate_paths: [],
        domain: :work,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    annex!(key, %{accepted() | "ticket" => "adhoc-limits-1a2b"})
    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)
    view |> element("#start-worker") |> render_click()
    view |> element("#worker-setup-mode-prompt") |> render_click()
    view |> element("#worker-setup-machine-Auto") |> render_click()

    view
    |> form("#worker-setup-form", %{
      "repo" => "octocat/api",
      "title" => "Limits",
      "brief" => "Read the upload code.",
      "pair" => "claude:work"
    })
    |> render_submit()

    render_async(view)

    assert_received {:asked, %{"mode" => "prompt", "place" => "spread"} = body}
    assert %{"repo" => "octocat/api", "prompt" => "Read the upload code."} = body
    assert %{"harness" => "claude", "profile" => "work", "title" => "Limits"} = body
    assert has_element?(view, "#toast-info", "Started a worker on adhoc-limits-1a2b on annex.")
  end

  describe "the Host saved for workers" do
    @describetag spec: "ontic.workers.host"

    setup do
      worker = Ontic.Agents.get("worker")
      {:ok, _} = Ontic.Agents.update(:owner, worker, %{default_instance: "annex"}, worker.version)
      :ok
    end

    defp sheet!(conn) do
      {:ok, view, _html} = live(conn, "/workers")
      render_async(view)
      view |> element("#start-worker") |> render_click()
      view
    end

    defp ticket!(view) do
      view |> form("#worker-setup-form", %{"ticket_ref" => "bw-ev4"}) |> render_change()
      render_async(view)
      view
    end

    test "is picked at first and takes the start", %{conn: conn, key: key} do
      annex!(key, accepted(), %{"start_host" => true})
      view = sheet!(conn)
      assert has_element?(view, "#worker-setup-machine-annex[aria-checked=true]")
      assert has_element?(view, "#worker-setup-machine-note", "annex is the Host saved for")
      view |> ticket!() |> submit()
      assert_received {:asked, %{"place" => "host", "start_id" => _id}}
      assert has_element?(view, "#toast-info", "Started a worker on bw-ev4 on annex.")
      assert Workers.get("bw-ev4") == nil
    end

    test "leaves what it does not take to this machine, and the toast says why", c do
      annex!(c.key, %{"admission" => "ineligible", "message" => "It has no such repo."}, %{
        "start_host" => true
      })

      view = c.conn |> sheet!() |> ticket!()
      submit(view)
      assert_received {:asked, _body}
      assert Workers.get("bw-ev4").status == :queued
      assert has_element?(view, "#toast-info", "did not start there. It has no such repo.")
    end

    test "gives way to this machine when the owner picks it", c do
      annex!(c.key, accepted(), %{"start_host" => true})
      view = sheet!(c.conn)
      here = Ontic.Instances.name()
      view |> element("#worker-setup-machine-#{here}") |> render_click()
      view |> ticket!() |> submit()
      refute_received {:asked, _body}
      assert Workers.get("bw-ev4").status == :queued
    end

    test "out of reach is not picked, and the sheet says so", c do
      annex!(c.key, accepted(), %{"start_host" => true})
      Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline})
      view = sheet!(c.conn)
      refute has_element?(view, "#worker-setup-machine-annex[aria-checked=true]")
      assert has_element?(view, "#worker-setup-machine-note", "annex is the Host saved for")
      assert has_element?(view, "#worker-setup-machine-note", "It is out of reach")
    end
  end

  test "with no answer the same start goes there again under its id", %{conn: conn, key: key} do
    answers = annex!(key, :none)
    view = auto!(conn)
    submit(view)
    assert_received {:asked, %{"start_id" => id}}
    assert has_element?(view, "#toast-error", "annex did not answer, so the worker may have")
    assert has_element?(view, "#worker-setup")
    assert Workers.get("bw-ev4") == nil

    # It is still away, or cannot say: nothing starts here either.
    for answer <- [:away, {422, "Ontic runs quiet."}] do
      Agent.update(answers, fn _ -> answer end)
      submit(view)
      assert_received {:asked, %{"start_id" => ^id}}
      assert has_element?(view, "#worker-setup")
      assert Workers.get("bw-ev4") == nil
    end

    Agent.update(answers, fn _ -> %{accepted() | "admission" => "existing"} end)
    submit(view)
    assert_received {:asked, %{"start_id" => ^id}}
    assert has_element?(view, "#toast-info", "bw-ev4 already has a worker on annex.")
    assert Workers.get("bw-ev4") == nil
  end
end
