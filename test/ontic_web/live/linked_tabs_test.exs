defmodule OnticWeb.LinkedTabsTest do
  # Ledger, Context and Watch PR of a thread on another machine. The tabs' JSON is what
  # this machine sends of a thread of its own, so both ends are read together.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_tabs"

  import OnticWeb.Taps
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

  # Who can wake on annex: its Triage PM, but not for the harbour's repository.
  defp watch_form(repo) do
    target = &%{"kind" => &1, "ref" => &2, "name" => &3, "of" => "Tunnel", "mark" => nil}
    pm = target.("agent", Ontic.Agents.get("triage-pm").id, "Triage PM")
    digger = target.("thread", "t-dig", "Dig the tunnel")

    %{
      "repos" =>
        for(
          name <- ~w(harbour tunnel),
          do: %{"slug" => "org/" <> name, "domain" => "work", "project" => name}
        ),
      "targets" => if(repo == "org/harbour", do: [digger], else: [pm, digger])
    }
  end

  # annex with this machine's own Triage PM. `tabs` answers a tab, or the real one.
  defp annex!(
         tabs \\ fn name -> RemoteTabs.json(Thread.load("triage-pm"), name, :all) end,
         snapshot \\ %{},
         fields \\ %{}
       ) do
    test = self()
    thread = OnticWeb.ThreadLive.Remote.thread_json(Thread.load("triage-pm"), nil)
    thread = Map.merge(thread, fields)
    page = %{"thread" => thread, "entries" => [], "cursor" => nil, "status" => "idle"}

    FleetStub.online!("annex", Map.merge(FleetStub.snapshot(), snapshot), fn conn ->
      case {conn.method, String.replace_prefix(conn.request_path, @base, "")} do
        {"GET", "/stream"} ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        {"GET", "/activity"} ->
          Req.Test.json(conn, %{"turn" => nil})

        {"GET", "/lineage"} ->
          Req.Test.json(conn, %{})

        {"GET", "/peer/v1/operator/pr_watches/form"} ->
          asked = Plug.Conn.fetch_query_params(conn).query_params
          send(test, {:form, asked["repo"], asked["target"]})
          Req.Test.json(conn, watch_form(asked["repo"]))

        {"GET", "/artifacts"} ->
          Req.Test.json(conn, %{"rows" => []})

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
              path =~ "/operator/approvals/" -> %{"outcome" => "kept"}
              path =~ "/pr_watches/watch" -> %{"repo_slug" => "org/tunnel", "pr_number" => 14}
              path =~ "/act/take_back" -> %{"message_id" => "m-hook", "text" => "Dig on"}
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

  @tag spec: "ontic.web.threads.req.workbench_place"
  test "on the phone the header has the one button of the panel, and More has Activity", c do
    off_phone = "[class*='max-desk:hidden']"
    annex!(fn _name -> 503 end, %{"waiting" => []})
    {:ok, view, _html} = live(c.conn, @path)
    refute has_element?(view, "#workbench-toggle#{off_phone}")
    assert has_element?(view, "#thread-more-activity", "Activity")

    item = %{
      "id" => "decision-h-31",
      "kind" => "decision_ask",
      "group" => "decide",
      "title" => "Waits",
      "who" => "Triage PM",
      "thread" => "triage-pm"
    }

    Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["waiting"], [item]))
    {:ok, view, _html} = live(c.conn, @path)
    assert has_element?(view, "#workbench-toggle[aria-label='Workbench, 1 waiting']")
    refute has_element?(view, "#workbench-toggle#{off_phone}")

    assert has_element?(view, "#thread-more-activity", "Activity")
    render_hook(view, "inspect_tab", %{"tab" => "evidence"})
    assert_patch(view, @path <> "?evidence=latest")
  end

  defp waits(c, fields \\ %{}) do
    payload = %{
      "topic" => "Which way",
      "question" => "Left or right?",
      "impact" => "Left takes a week longer.",
      "recommendation" => "Left",
      "options" => ["Left", "Right"]
    }

    hold = %{c.hold | payload: payload}
    detail = %{"hold" => OnticWeb.Peer.OperatorController.hold_json(hold)}

    Map.merge(
      %{
        "id" => "decision-h-9312",
        "kind" => "decision_ask",
        "group" => "decide",
        "title" => "Which way",
        "thread" => "triage-pm",
        "detail" => detail,
        "digest" => Ontic.Fleet.Remote.digest(detail)
      },
      fields
    )
  end

  defp ledger!(c, item) do
    annex!(fn name -> RemoteTabs.json(Thread.load("triage-pm"), name, :all) end, %{
      "waiting" => [item]
    })

    {:ok, view, _html} = live(c.conn, @path)
    tab!(view, "ledger")
    refute has_element?(view, "#ledger-hold-home-#{c.hold.id}")
    view
  end

  @tag spec: "ontic.web.threads.req.linked_answers"
  test "Ledger answers a decision in place, with what it means and their words", c do
    view = ledger!(c, waits(c))
    card = "#ledger-decision-ask-#{c.hold.id}"
    assert has_element?(view, card, "Left or right?")
    assert has_element?(view, card, "Left takes a week longer.")
    assert has_element?(view, card, "Recommended choice · Left")
    # Their draft is the one of the same card on Home and in the workbench.
    assert has_element?(view, "#{card} [data-row^='peer-annex']")

    view
    |> element("#ledger-dec-opt-#{c.hold.id}-1", "Right")
    |> render_click(%{"note" => "Rain"})

    path = "/peer/v1/operator/approvals/decision_ask/decision-h-9312"
    digest = waits(c)["digest"]

    assert_receive {:posted, ^path,
                    %{
                      "decision" => "decide",
                      "choice" => "Right",
                      "note" => "Rain",
                      "digest" => ^digest
                    }}

    render_async(view)
    refute has_element?(view, card)
  end

  @tag spec: "ontic.web.threads.req.panel_tabs"
  test "on the phone Close and Back under Activity close all of the panel", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)
    render_hook(view, "workbench_room", %{"room" => "phone"})
    open = "#thread-workbench[data-state=open]"

    for leave <- [:close, :back] do
      view |> element("#workbench-toggle") |> render_click()
      view |> element("#workbench-panel-tabs-logs") |> render_click()
      # A tab of the phone has no address, or each change would add to the browser's history.
      refute has_element?(view, "#evidence-drawer[data-close*=patch]")
      assert has_element?(view, "#evidence-drawer #logs-panel-tabs-logs[aria-checked=true]")
      assert has_element?(view, open)

      if leave == :close,
        do: view |> element("#evidence-close") |> render_click(),
        else: render_patch(view, @path)

      refute has_element?(view, "#evidence-drawer")
      refute has_element?(view, open)
    end

    # Back from a turn leads to the tab it was opened from, and Close on it closes all.
    view |> element("#workbench-toggle") |> render_click()
    view |> element("#workbench-panel-tabs-logs") |> render_click()
    render_patch(view, @path <> "?evidence=turn-1")
    render_patch(view, @path)
    assert has_element?(view, "#evidence-drawer #logs-panel-tabs-logs[aria-checked=true]")
    render_patch(view, @path <> "?evidence=turn-1")
    view |> element("#evidence-close") |> render_click()
    refute has_element?(view, "#evidence-drawer")
    refute has_element?(view, open)

    # Another tab closes Activity alone.
    view |> element("#workbench-toggle") |> render_click()
    view |> element("#workbench-panel-tabs-logs") |> render_click()
    view |> element("#logs-panel-tabs-work") |> render_click()
    refute has_element?(view, "#evidence-drawer")
    assert has_element?(view, "#{open}:not([data-under])")
  end

  test "Ledger shows what annex's thread has, and its buttons run there", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)
    render_click(view, "toggle_inspector")
    view |> element("#evidence-drawer [data-value=ledger]") |> render_click()
    assert_patch(view, @path <> "?evidence=overview")
    assert_patch(view, @path)
    render_async(view)

    assert has_element?(view, "#thread-inspector #ledger-hold-card-#{c.hold.id}", "Which way")
    assert has_element?(view, "#ledger-hold-home-#{c.hold.id}[href='/']")
    assert has_element?(view, "#ledger-commitment-#{c.promise.id}", "Tell the crew")
    assert has_element?(view, "#ledger-watch-#{c.watch.id}", "Look at the tunnel")
    assert has_element?(view, "#ledger-pr-watches", "Dig the tunnel")
    # All of them, narrowed to what annex watches for this thread.
    mine = URI.encode_www_form("peer:annex:agent:#{c.s.pm.id}")
    assert has_element?(view, "#ledger-pr-all[href='/prs?instance=annex&target=#{mine}']")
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

  @tag spec: "ontic.web.threads.req.linked_panels"
  test "each panel closes when annex no longer shows the thread", c do
    annex!()

    for query <- ["", "?evidence=latest"], status <- [403, 404] do
      {:ok, view, _html} = live(c.conn, "/instances/annex/chat/triage-pm" <> query)
      render_async(view)
      if query == "", do: render_hook(view, "inspect_tab", %{"tab" => "ledger"})
      render_async(view)
      panel = if query == "", do: "#thread-inspector", else: "#evidence-drawer"
      assert has_element?(view, panel)

      %{ref: ref} = :sys.get_state(view.pid).socket.assigns.remote
      send(view.pid, {:remote_thread, ref, {:closed, {:status, status}}})
      if query != "", do: assert_patch(view, "/instances/annex/chat/triage-pm")
      refute has_element?(view, panel)
      refute has_element?(view, "#thread-inspector")
    end
  end

  test "Context shows what carries over on annex, and no way into this machine's settings", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)
    tab!(view, "context")
    assert has_element?(view, "#context-rotate-session")
    assert has_element?(view, "#context-commitment-#{c.promise.id}", "Tell the crew")
    assert has_element?(view, "#context-watch-#{c.watch.id}", "Look at the tunnel")
    assert has_element?(view, "#context-pr-#{c.pr.id}", "Dig the tunnel")
    settings = "#context-autonomy-settings"
    assert has_element?(view, settings <> "[href='/instances/annex/projects/triage']")
    refute has_element?(view, "#context-facts-all, #context-mcp")

    view |> element("#context-pr-open-#{c.pr.id}") |> render_click()
    render_async(view)
    assert has_element?(view, "#ledger-pr-detail-#{c.pr.id}", "Dig the tunnel")
  end

  test "Context of an agent's own chat with no project leads to its page of annex", c do
    context = fn name -> RemoteTabs.json(Thread.load("triage-pm"), name, :all) end
    annex!(context, %{}, %{"project" => nil})
    {:ok, view, _html} = live(c.conn, @path)
    tab!(view, "context")
    settings = "#context-autonomy-settings[href='/instances/annex/agents/triage-pm']"
    assert has_element?(view, settings, "Agent settings")
  end

  test "a decision to review and the facts lead to the thread's project on annex", c do
    decision = %{subject: %{id: Ecto.UUID.generate(), name: "Two tubes"}, value_text: "Not one."}

    fact = %{
      id: Ecto.UUID.generate(),
      ref: "f-1",
      subject: "The tunnel",
      predicate: "has",
      value_text: "two tubes",
      review: nil,
      agent_changed: false
    }

    annex!(fn name ->
      json = "triage-pm" |> Thread.load() |> RemoteTabs.json(name, :all)

      if name == "ledger",
        do: put_in(json, ["ledger", :decisions], [decision]),
        else: %{json | "facts" => [fact]}
    end)

    {:ok, view, _html} = live(c.conn, @path)
    tab!(view, "ledger")
    row = "#ledger-decision-" <> decision.subject.id
    there = "/instances/annex/projects/triage"

    assert has_element?(
             view,
             "#{row} a[href='#{there}?tab=truth&view=attention']",
             "Review decision"
           )

    tab!(view, "context")
    assert has_element?(view, "#context-facts", "two tubes")
    assert has_element?(view, "#context-facts-all[href='#{there}']", "Open memory")
  end

  @tag spec: "ontic.web.threads.req.edge_commands"
  test "a linked thread has the commands at the right edge", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)

    for {id, press} <- [
          {"turns", "turn-index-toggle"},
          {"watch-pr", "thread-watch-pr"},
          {"annotate", "thread-more-annotate"},
          {"info", "more-thread-info"}
        ] do
      assert has_element?(view, "#thread-commands-strip #edge-#{id}[phx-click*='##{press}']"), id
      assert has_element?(view, "#thread-more ##{press}"), press
    end

    assert has_element?(view, "#thread-col > #thread-commands:first-child")
    assert has_element?(view, "#edge-copy-link[data-copy='#{@path}']")
    view |> element("#more-thread-info") |> render_click()
    assert has_element?(view, "#edge-info[aria-expanded=true]")
  end

  test "Watch PR asks annex to watch for this thread, and a refusal stays in the sheet", c do
    annex!()
    Ontic.FleetStub.older!("annex")
    {:ok, view, _html} = live(c.conn, @path)
    view |> element("#thread-watch-pr") |> render_click()
    assert has_element?(view, "#watch-pr-sheet", "Triage PM")
    # An older Ontic takes a link for this thread alone.
    refute has_element?(view, "#watch-pr-mode")
    assert has_element?(view, "#watch-pr-note", "annex runs an older Ontic")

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

  @tag spec: "ontic.web.threads.req.linked_watch_form"
  test "Watch PR takes a repository and a number, and wakes somebody else on annex", c do
    pm = c.s.pm.id
    own = "agent:" <> pm
    watched = %{"id" => c.pr.id, "repo_slug" => "org/tunnel", "pr_number" => 12}
    watched = Map.merge(watched, %{"target_kind" => "agent", "target_ref" => pm})
    watched = Map.merge(watched, %{"status" => "active", "wake_on" => ["checks_failed"]})

    annex!(fn _name -> 503 end, %{
      "capabilities" => %{"pr_watch_form" => true},
      "pr_watches" => [watched]
    })

    {:ok, view, _html} = live(c.conn, @path)
    view |> element("#thread-watch-pr") |> render_click()
    render_async(view)
    assert_receive {:form, "", ^own}
    refute has_element?(view, "#watch-pr-note")
    view |> element("#watch-pr-mode-repo") |> render_click()

    change = fn fields ->
      view |> element("#watch-pr-form") |> render_change(%{"watch" => fields})
      render_async(view)
    end

    change.(%{"repo" => "org/tunnel", "number" => "12", "target" => own})
    assert_receive {:form, "org/tunnel", ^own}
    assert has_element?(view, "#watch-pr-sheet-title", "Renew")

    # A new number asks nobody again. The harbour's repository cannot wake the PM.
    change.(%{"repo" => "org/tunnel", "number" => "14", "target" => own})
    refute_received {:form, _repo, _target}
    assert has_element?(view, "#watch-pr-sheet-title", "Watch pull request")
    change.(%{"repo" => "org/harbour", "number" => "14", "target" => own})
    assert has_element?(view, "#watch-pr-target-cleared", "Triage PM can't watch org/harbour")

    fields = %{"mode" => "repo", "repo" => "org/harbour", "number" => "14"}
    save = &(view |> element("#watch-pr-form") |> render_submit(%{"watch" => &1}))
    save.(Map.put(fields, "target", ""))
    assert has_element?(view, "#watch-pr-refusal", "Choose who should wake")

    save.(Map.put(fields, "target", "thread:t-dig"))
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/pr_watches/watch",
                    %{
                      "target_kind" => "thread",
                      "target_ref" => "t-dig",
                      "repo" => "org/harbour",
                      "number" => 14
                    }}

    refute has_element?(view, "#watch-pr-sheet")
  end

  test "a machine that does not answer says so in the tab, and what was read stays", c do
    {:ok, answers} = Agent.start_link(fn -> 503 end)
    real = RemoteTabs.json(Thread.load("triage-pm"), "ledger", :all)
    annex!(fn _name -> Agent.get(answers, & &1) end)
    {:ok, view, _html} = live(c.conn, @path)
    tab!(view, "ledger")

    assert has_element?(
             view,
             "#remote-tab-state",
             "annex did not answer. Try again once it is back."
           )

    refute has_element?(view, "#inspector-ledger")
    refute has_element?(view, "#toast-info, #toast-error")

    Agent.update(answers, fn _ -> real end)
    tab!(view, "ledger")
    assert has_element?(view, "#ledger-watch-#{c.watch.id}")
    refute has_element?(view, "#remote-tab-state")

    Agent.update(answers, fn _ -> 503 end)
    tab!(view, "ledger")

    assert has_element?(
             view,
             "#remote-tab-state",
             "annex did not answer. Try again once it is back."
           )

    assert has_element?(view, "#ledger-watch-#{c.watch.id}")
  end

  test "an open tab reads again while it is seen, and a closed or hidden one reads nothing", c do
    FleetStub.use_stub!(thread_backoff: [20], tab_ms: 50)
    annex!()
    {:ok, view, _html} = live(c.conn, @path)
    render_async(view)
    refute_receive {:read, _tab}, 200

    tab!(view, "ledger")
    render_click(view, "open_pr_details", %{"id" => c.pr.id})
    for _again <- 1..3, do: assert_receive({:read, "ledger"}, 2_000)
    # What they opened in it stays.
    assert has_element?(view, "#ledger-pr-detail-back")

    render_hook(view, "visibility", %{"hidden" => true})
    quiet!(view)
    render_hook(view, "visibility", %{"hidden" => false})
    assert_receive {:read, "ledger"}, 2_000

    view |> element("#inspector-close") |> render_click()
    quiet!(view)
  end

  test "an open tab reads at once when annex counts something else", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)
    tab!(view, "context")
    assert_receive {:read, "context"}
    %{ref: ref} = :sys.get_state(view.pid).socket.assigns.remote
    counts = {:remote_thread, ref, {:data, sse("counts", %{"waiting" => 3})}}

    send(view.pid, counts)
    assert_receive {:read, "context"}, 2_000
    render_async(view)
    send(view.pid, counts)
    refute_receive {:read, _tab}, 200
  end

  # A read that was on its way may still come in.
  defp quiet!(view) do
    render_async(view)
    drain()
    refute_receive {:read, _tab}, 300
  end

  defp drain do
    receive do
      {:read, _tab} -> drain()
    after
      0 -> :ok
    end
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

  # What an event of a hook needs to reach its own clause.
  @sent %{
    "send" => %{"text" => "Dig on", "message_id" => "m-hook"},
    "copy_reply" => %{"id" => "run-a-0"},
    "last_sent_missing" => %{"why" => "none"},
    "msg_ctx_open" => %{"kind" => "you", "id" => "m-hook"},
    "palette-scope" => %{"all" => false},
    "panel_tab" => %{"tab" => "logs"},
    "shown_near" => %{"id" => "part-hook"},
    "workbench_room" => %{"room" => "both"}
  }

  @tag spec: "ontic.web.threads.req.thread_acts"
  test "every event the browser sends from a linked thread has an answer", c do
    annex!()
    {:ok, view, _html} = live(c.conn, @path)

    # The rail's folds go to the rail itself. A link to an artifact that nobody knows ends the page
    # a moment after the answer, so LinkedFilesTest opens one that is there.
    assert has_element?(view, "#rail [data-trees-target]:not([data-trees-target=''])")
    sent = (view |> render() |> pushes()) -- ["open_trees", "open_artifact"]

    # A hook that is no longer read here would pass in silence.
    for event <- ~w(pr_entries_removed open_import_cli toggle_diff send msg_ctx_open),
        do: assert(event in sent)

    # The page of this machine's thread reports it once more as the linked one takes over.
    for event <- ["visibility" | sent] do
      {:ok, view, _html} = live(c.conn, @path)

      case render_hook(view, event, Map.get(@sent, event, %{})) do
        {:error, {:live_redirect, %{to: to}}} ->
          assert {event, to} == {"open_import_cli", "/sessions?import=1"}

        _html ->
          refute has_element?(view, "#toast-error", "does not work on a thread"),
                 "no answer for #{event}"
      end
    end
  end

  # What the hooks in `html` send to the page itself, so not what one sends to the component
  # around `this.el`. A hook's name holds its module.
  defp pushes(html) do
    for hook <-
          html
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("[phx-hook]")
          |> LazyHTML.attribute("phx-hook"),
        source = hook_source(hook),
        source != nil,
        [event] <-
          Regex.scan(
            ~r/push(?:Event|Aside)\("([^"]+)"(?!.*, this\.el\))/,
            source,
            capture: :all_but_first
          ),
        uniq: true,
        do: event
  end

  # The scroll hook has its own file. The other hooks of `assets/js` are not read here.
  defp hook_source("ThreadScroll"), do: File.read!("assets/js/thread_scroll.js")

  defp hook_source(hook) do
    case Regex.run(~r/^(OnticWeb\..+)(\.\w+)$/, hook, capture: :all_but_first) do
      [module, name] ->
        OnticWeb.HookSource.read!(Module.concat([module]).module_info(:compile)[:source], name)

      nil ->
        nil
    end
  end
end
