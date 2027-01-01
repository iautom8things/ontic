defmodule OnticWeb.ThreadUsageTest do
  # Logs, Usage: what the open thread used, here and on a linked machine.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.thread_usage"

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FleetStub, Ledger, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Fleet.RemoteNotify
  alias Ontic.Usage.Entries
  alias Ontic.Workers.Worker
  alias OnticWeb.ThreadLive.{Thread, Usage}

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    FleetStub.use_stub!(thread_backoff: [60_000])
    {:ok, work} = Projects.create(:owner, %{name: own("Harbor"), domain: :work})
    {:ok, _} = Projects.Lead.ensure(:owner, work)

    {:ok, thread} =
      Threads.create(Projects.get(work.id, as: :owner), %{title: "Quay"}, by: :owner)

    agent = Thread.load(thread.id).agent
    base = %{domain: :work, harness: :claude}
    top = ToolsHelpers.session!(agent, Map.put(base, :thread_id, thread.id))
    worker = ToolsHelpers.session!(agent, Map.merge(base, %{kind: :worker, ticket_ref: "app-1"}))

    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        row = %Worker{ticket_ref: "app-1", title: "Read the moon", repo: "/tmp/x"}

        {:ok,
         Repo.insert!(%{row | status: :started, domain: :work, started_by_session_id: top.id})}
      end)

    used!(top, 1.5)
    used!(worker, 20.0)
    %{thread: thread, top: top, worker: worker}
  end

  defp used!(session, usd, at \\ DateTime.utc_now()) do
    usage = %{"model" => "claude-opus-5-6", "model_confirmed" => true, "cost_usd" => usd}
    Entries.add!(session, Map.merge(usage, %{"input" => 250, "cache_read" => 750}), at)
  end

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_hook(view, "inspect_tab", %{"tab" => "usage"})
    view
  end

  defp wait_for(view, selector, text),
    do: assert(eventually(fn -> has_element?(view, selector, text) end, 5_000), selector)

  defp away!(c, ref) do
    Repo.insert!(%RemoteNotify{
      peer: "annex",
      ticket_ref: ref,
      starter_session_id: c.top.id,
      starter_agent_id: c.top.agent_id,
      domain: :work
    })
  end

  test "the receipt adds up, and each part opens", c do
    view = open!(c.conn, "/chat/" <> c.thread.id)
    wait_for(view, "#thread-usage-receipt", ~r/This thread alone\s+\$1.50/)
    assert has_element?(view, "#thread-usage-receipt", ~r/Helpers & workers \(1\)\s+\$20/)
    assert has_element?(view, "#thread-usage-receipt", ~r/Together\s+\$22/)
    refute has_element?(view, "#thread-usage", "Your cost")
    assert has_element?(view, "#thread-usage-models", "Claude Opus 5.6")
    assert has_element?(view, "#thread-usage-started summary", "1 on 1 machine")
    assert has_element?(view, "#thread-usage-sessions summary", "2 across 1 harness")
    assert has_element?(view, "#thread-usage-sessions a[href='/sessions/#{c.worker.id}']")
    assert has_element?(view, "#thread-usage-tokens summary", "2k (75% cache read)")

    view |> element("#thread-usage-started button", "Read the moon") |> render_click()
    assert has_element?(view, "#thread-usage-receipt", ~r/This worker\s+\$20/)

    refute has_element?(
             view,
             "#thread-usage-started:not([hidden]), #thread-usage-sessions:not([hidden])"
           )

    view |> element("#thread-usage-back") |> render_click()
    assert has_element?(view, "#thread-usage-receipt", "Together")
  end

  test "a period counts from its start", c do
    used!(c.top, 7.0, DateTime.add(DateTime.utc_now(), -3, :day))
    view = open!(c.conn, "/chat/" <> c.thread.id)
    wait_for(view, "#thread-usage-receipt", ~r/Together\s+\$29/)
    view |> element("#thread-usage-period-24h") |> render_click()
    wait_for(view, "#thread-usage-receipt", ~r/Together\s+\$22/)
    assert has_element?(view, "#thread-usage-period-button", "Last 24 hours")
  end

  test "a machine with workers of it is asked once, and one it does not know is not known", c do
    for ref <- ["far-1", "far-2"], do: away!(c, ref)
    test = self()
    told = Usage.each_json(["worker:app-1"], "all", :work)["usage"]["worker:app-1"]

    FleetStub.online!("annex", FleetStub.snapshot(), fn call ->
      if call.request_path =~ ~r{/operator/thread_usage\z} do
        send(test, {:asked, Plug.Conn.fetch_query_params(call).query_params})
        Req.Test.json(call, %{"usage" => %{"worker:far-1" => told}})
      else
        Plug.Conn.send_resp(call, 503, "")
      end
    end)

    view = open!(c.conn, "/chat/" <> c.thread.id)
    wait_for(view, "#thread-usage-receipt", ~r/Together\s+\$42/)
    assert_receive {:asked, %{"keys" => keys, "period" => "all"}}
    assert keys |> String.split(",") |> Enum.sort() == ["worker:far-1", "worker:far-2"]
    refute_received {:asked, _again}
    assert has_element?(view, "#thread-usage-started summary", "3 on 2 machines")
    assert has_element?(view, "#thread-usage-started button[disabled]", ~r/far-2.*Not known/s)
    assert has_element?(view, "#thread-usage-note", "Without 1 worker on annex, not known now.")
  end

  test "a machine that is away leaves its workers as not known", c do
    away!(c, "far-1")
    view = open!(c.conn, "/chat/" <> c.thread.id)
    wait_for(view, "#thread-usage-note", "Without 1 worker on annex, not known now.")
    assert has_element?(view, "#thread-usage-receipt", ~r/Helpers & workers \(1\)\s+\$20/)
  end

  test "a link hears only of what it may know", c do
    keys = ["worker:app-1", "worker:nobody", "helper:odd", "chat:" <> c.top.agent_id]
    told = &(keys |> Usage.each_json("all", &1) |> Map.fetch!("usage") |> Map.keys())
    assert told.(:work) == ["worker:app-1"]
    assert told.(nil) == ["worker:app-1"]
    assert told.(:personal) == []
    # Nobody opened this project to a link of the other domain.
    assert told.({:opened, :personal}) == []

    assert %{"usage" => nil} =
             Usage.to_json("thread:" <> c.thread.id, "all", {:opened, :personal})
  end

  describe "a linked thread" do
    setup c do
      id = "0193a0a0-0000-7000-8000-000000000001"
      on = %{"presence" => "working", "open" => true, "harness" => "claude", "domain" => "work"}
      row = %{"key" => "thread:" <> id, "slug" => id, "name" => "Restore test"}
      told = Usage.to_json("thread:" <> c.thread.id, "all", :work)
      snapshot = Map.put(FleetStub.snapshot(), "agents", [Map.merge(on, row)])
      %{snapshot: snapshot, id: id, told: told}
    end

    test "shows what its machine says, with its links there", c do
      FleetStub.online!("annex", c.snapshot, fn call ->
        if call.request_path =~ ~r{/threads/#{c.id}/usage\z},
          do: Req.Test.json(call, c.told),
          else: Plug.Conn.send_resp(call, 503, "")
      end)

      view = open!(c.conn, "/instances/annex/chat/" <> c.id)
      wait_for(view, "#thread-usage-receipt", ~r/Together\s+\$22/)
      there = "/instances/annex/sessions/#{c.worker.id}"
      assert has_element?(view, "#thread-usage-sessions a[href='#{there}']")
    end

    test "on an older Ontic is not known", c do
      FleetStub.online!("annex", c.snapshot, fn call ->
        code = if call.request_path =~ ~r{/stream\z}, do: 503, else: 404
        Plug.Conn.send_resp(call, code, "")
      end)

      view = open!(c.conn, "/instances/annex/chat/" <> c.id)
      wait_for(view, "#thread-usage", "Not known. Its machine gave no answer.")
    end
  end
end
