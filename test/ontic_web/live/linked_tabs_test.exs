defmodule OnticWeb.LinkedTabsTest do
  # Ledger, Context and Watch PR of a thread on another machine. The tabs' JSON is what
  # this machine sends of a thread of its own, so both ends are read together.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_tabs"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Repo, ToolsHelpers}
  alias Ontic.Holds.Hold
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Promise
  alias OnticWeb.ThreadLive.{RemoteTabs, Thread}

  setup :register_and_log_in_owner

  @base "/peer/v1/operator/threads/triage-pm"
  @path "/instances/annex/chat/triage-pm"

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    s = ToolsHelpers.seed!()
    now = DateTime.utc_now()

    watch =
      Repo.insert!(%Watch{
        domain: :work,
        kind: :interval,
        status: :paused,
        target_type: :agent,
        target_id: s.pm.id,
        interval_seconds: 300,
        next_run_at: now,
        dedupe_key: "tunnel",
        label: "Look at the tunnel"
      })

    pr =
      Repo.insert!(%PrWatch{
        repo_slug: "org/tunnel",
        pr_number: 12,
        domain: :work,
        target_kind: :agent,
        target_ref: s.pm.id,
        checks_state: :failure,
        details: %{"title" => "Dig the tunnel"},
        next_check_at: now,
        expires_at: DateTime.add(now, 7, :day)
      })

    promise =
      Repo.insert!(%Promise{
        agent_id: s.pm.id,
        domain: :work,
        summary: "Tell the crew",
        status: :open,
        wake_trigger: :manual
      })

    {:ok, {_change, hold}} =
      Ontic.Ledger.transact({:system, :test}, "A hold", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: 9312,
           ref: "h-9312",
           kind: :decision_ask,
           agent_id: s.pm.id,
           digest: "d",
           payload: %{"topic" => "Which way", "question" => "Left or right?", "secret" => "x"}
         })}
      end)

    %{s: s, watch: watch, pr: pr, promise: promise, hold: hold}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # annex with this machine's own Triage PM. `tabs` answers a tab, or the real one.
  defp annex!(tabs \\ fn name -> RemoteTabs.json(Thread.load("triage-pm"), name, :all) end) do
    test = self()
    thread = OnticWeb.ThreadLive.Remote.thread_json(Thread.load("triage-pm"), nil)
    page = %{"thread" => thread, "entries" => [], "cursor" => nil, "status" => "idle"}

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case {conn.method, String.replace_prefix(conn.request_path, @base, "")} do
        {"GET", "/stream"} ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        {"GET", "/activity"} ->
          Req.Test.json(conn, %{"turn" => nil})

        {"GET", "/" <> name} when name in ["ledger", "context"] ->
          send(test, {:read, name})

          case tabs.(name) do
            status when is_integer(status) -> Plug.Conn.send_resp(conn, status, "")
            json -> Req.Test.json(conn, json)
          end

        {"POST", path} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:posted, path, Jason.decode!(body)})

          Req.Test.json(
            conn,
            cond do
              path =~ "/pr_watches/watch" -> %{"repo_slug" => "org/tunnel", "pr_number" => 14}
              path =~ "/act/chat_" -> %{"chat" => %{"settled_at" => DateTime.utc_now()}}
              true -> %{"said" => "Done there."}
            end
          )
      end
    end)
  end

  defp tab!(view, name) do
    render_hook(view, "inspect_tab", %{"tab" => name})
    render_async(view)
  end

  test "Ledger shows what annex's thread has, and its buttons run there", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)
    view |> element("#inspector-toggle") |> render_click()
    view |> element("#evidence-drawer [data-value=ledger]") |> render_click()
    assert_patch(view, @path <> "?evidence=latest")
    assert_patch(view, @path)
    render_async(view)

    assert has_element?(view, "#thread-inspector #ledger-hold-card-#{c.hold.id}", "Which way")
    assert has_element?(view, "#ledger-hold-home-#{c.hold.id}[href='/']")
    assert has_element?(view, "#ledger-commitment-#{c.promise.id}", "Tell the crew")
    assert has_element?(view, "#ledger-watch-#{c.watch.id}", "Look at the tunnel")
    assert has_element?(view, "#ledger-pr-watches", "Dig the tunnel")
    assert has_element?(view, "#ledger-pr-all[href='/prs?instance=annex']")
    refute render(view) =~ "secret"

    view |> element("#ledger-watch-keep-#{c.watch.id}") |> render_click()
    id = c.watch.id
    assert_receive {:posted, "/act/inspector", %{"do" => "keep", "id" => ^id}}
    render_async(view)
    assert has_element?(view, "#toast-info", "Done there.")

    render_click(view, "open_pr_details", %{"id" => c.pr.id})
    view |> element("#thread-inspector button", "Check now") |> render_click()
    pr = c.pr.id
    assert_receive {:posted, "/peer/v1/operator/pr_watches/check_now", %{"watch_id" => ^pr}}
    render_async(view)
    assert has_element?(view, "#ledger-pr-detail-watchers-#{pr}", "Triage PM")
    view |> element("#ledger-pr-detail-back") |> render_click()
    assert has_element?(view, "#ledger-watches")

    view |> element("#inspector-close") |> render_click()
    refute has_element?(view, "#thread-inspector")
  end

  test "Context shows what carries over on annex, and no way into this machine's settings", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)
    tab!(view, "context")
    assert has_element?(view, "#context-rotate-session")
    assert has_element?(view, "#context-commitment-#{c.promise.id}", "Tell the crew")
    assert has_element?(view, "#context-watch-#{c.watch.id}", "Look at the tunnel")
    assert has_element?(view, "#context-pr-#{c.pr.id}", "Dig the tunnel")
    refute has_element?(view, "#context-autonomy-settings, #context-facts-all, #context-mcp")

    view |> element("#context-pr-open-#{c.pr.id}") |> render_click()
    render_async(view)
    assert has_element?(view, "#ledger-pr-detail-#{c.pr.id}", "Dig the tunnel")
  end

  test "Watch PR asks annex to watch for this thread, and a refusal stays in the sheet", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)
    view |> element("#thread-watch-pr") |> render_click()
    assert has_element?(view, "#watch-pr-sheet", "Triage PM")
    refute has_element?(view, "#watch-pr-mode")

    save = fn url ->
      view |> form("#watch-pr-form", watch: %{pr_url: url}) |> render_submit()
      render_async(view)
    end

    save.("not a link")
    assert has_element?(view, "#watch-pr-refusal", "Paste a full GitHub pull request link")

    save.("https://github.com/org/tunnel/pull/14")
    pm = c.s.pm.id

    assert_receive {:posted, "/peer/v1/operator/pr_watches/watch",
                    %{"target_kind" => "agent", "target_ref" => ^pm, "repo" => repo}}

    assert repo =~ "org/tunnel/pull/14"
    assert has_element?(view, "#toast-info", "Watching org/tunnel #14.")
    refute has_element?(view, "#watch-pr-sheet")
  end

  test "a machine that does not answer says so in the tab, and what was read stays", c do
    {:ok, answers} = Agent.start_link(fn -> 503 end)
    real = RemoteTabs.json(Thread.load("triage-pm"), "ledger", :all)
    annex!(fn _name -> Agent.get(answers, & &1) end)
    {:ok, view, _html} = live(c.conn, @path)
    tab!(view, "ledger")
    assert has_element?(view, "#remote-tab-state", "It answered 503.")
    refute has_element?(view, "#inspector-ledger")
    refute has_element?(view, "#toast-info, #toast-error")

    Agent.update(answers, fn _ -> real end)
    tab!(view, "ledger")
    assert has_element?(view, "#ledger-watch-#{c.watch.id}")
    refute has_element?(view, "#remote-tab-state")

    Agent.update(answers, fn _ -> 503 end)
    tab!(view, "ledger")
    assert has_element?(view, "#remote-tab-state", "It answered 503.")
    assert has_element?(view, "#ledger-watch-#{c.watch.id}")
  end

  test "a row of a newer Ontic that this one cannot read is left out" do
    row = %{"id" => Ecto.UUID.generate(), "label" => "New", "status" => "dreaming"}
    json = %{"guard" => %{"watches" => [row]}, "ledger" => nil}
    assert {nil, %{watches: []}} = RemoteTabs.ledger(json, "annex")
  end

  test "every button of a linked thread has an answer", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)

    states = [
      fn -> render(view) end,
      fn -> tab!(view, "ledger") end,
      fn ->
        render_click(view, "open_pr_details", %{"id" => c.pr.id})
        render_async(view)
      end,
      fn -> tab!(view, "context") end,
      fn -> tab!(view, "usage") end,
      fn ->
        render_click(view, "info")
        render_async(view)
      end
    ]

    taps = states |> Enum.flat_map(&taps(&1.())) |> Enum.uniq()
    names = Enum.map(taps, &elem(&1, 0))

    for name <- ~w(keep_watch stop_watch resolve_commitment check_now_pr_watch stop_pr_watch
                   watch_pr inspect_tab info),
        do: assert(name in names)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        for {event, params} <- taps do
          {:ok, view, _html} = live(c.conn, @path)
          render_click(view, event, params)
        end
      end)

    # The log is everybody's, so this looks for the buttons of this page.
    for name <- names, do: refute(log =~ "has no answer for " <> name)
  end

  # What a tap on each button sends to the page itself, components aside.
  defp taps(html) do
    for node <- html |> LazyHTML.from_fragment() |> LazyHTML.query("[phx-click]"),
        [] == LazyHTML.attribute(node, "phx-target"),
        [click] = LazyHTML.attribute(node, "phx-click"),
        {event, params} <- sent(click),
        do: {event, Map.merge(values(node), params)}
  end

  defp sent("[" <> _ = js) do
    for ["push", %{"event" => event} = push] <- Jason.decode!(js),
        not is_map_key(push, "target"),
        do: {event, push["value"] || %{}}
  end

  defp sent(event), do: [{event, %{}}]

  defp values(node) do
    [attributes] = LazyHTML.attributes(node)
    for {"phx-value-" <> key, value} <- attributes, into: %{}, do: {key, value}
  end
end
