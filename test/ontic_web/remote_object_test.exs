defmodule OnticWeb.RemoteObjectTest do
  # A peer's waiting row on Home is never a dead card: every kind, with the
  # detail a current peer sends or the bare row an older one sends, offers
  # a control that acts or opens, or says where to decide it. None opens a
  # page that does not show it.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.Attention.Row
  alias Ontic.CommandRoutines.{Routine, Run}
  alias Ontic.Fleet.Remote
  alias Ontic.Holds.Hold
  alias Ontic.Pending.Item
  alias Ontic.Ontology.Fact
  alias Ontic.PrWatcher.Watch
  alias Ontic.Sessions.Session
  alias Ontic.UpdaterStub
  alias Ontic.Updates.Updater
  alias OnticWeb.ObjectComponents

  @id "0b0e7a52-3c1f-4d8e-9a55-2f1f5f0c7d11"
  @at ~U[2026-12-11 09:00:00Z]

  @groups %{
    ask: "allow",
    cross_domain: "allow",
    tool_hold: "sign_off",
    field_change: "sign_off",
    draft: "sign_off",
    card: "sign_off",
    report: "thumbs_up",
    digest: "thumbs_up",
    quota: "retry",
    update_approval: "allow",
    update_failed: "retry"
  }

  defp hold(kind, payload),
    do: %{
      "hold" => %{
        "ref" => "h-1",
        "kind" => kind,
        "tool" => "Bash",
        "target" => payload["command"],
        "payload" => payload,
        "inserted_at" => "2026-12-11T09:00:00Z"
      }
    }

  defp place, do: %{"project_slug" => "support-triage", "path" => "lib/case.ex"}

  # What a current peer's snapshot carries for each kind.
  defp detail(:ask), do: hold("ask", %{"command" => "git push", "offers" => ["allow_session"]})
  defp detail(:tool_hold), do: hold("tool", %{"command" => "rm -rf /srv/old"})

  defp detail(:cross_domain),
    do:
      hold("cross_domain", %{
        "sender" => "Env PM",
        "target" => "Case PM",
        "sender_domain" => "personal",
        "target_domain" => "work",
        "text" => "Can you look at the tunnel?"
      })

  defp detail(:field_change),
    do: hold("field_change", %{"field" => "name", "to" => "Case PM", "table" => "agents"})

  defp detail(:draft) do
    %{"hold" => hold} = hold("draft", %{"body" => "The fix ships tonight."})

    %{
      "hold" => Map.put(hold, "target", "Zuri"),
      "signoff" => %{"facts" => [], "approve" => "Approve", "if_approve" => "", "if_deny" => ""}
    }
  end

  defp detail(:card),
    do: %{
      "card" => %{
        "id" => "c1",
        "digest" => "d1",
        "risk" => "low",
        "label" => "Postgres query",
        "body" => %{"text" => "select 1"}
      }
    }

  defp detail(:bw),
    do: %{
      "ref" => "annex-7k2",
      "board" => "annex",
      "link" => "https://github.com/o/annex/issues/7",
      "project_slug" => "annex"
    }

  defp detail(kind) when kind in [:question, :quota], do: %{"chat_slug" => "triage-pm"}

  defp detail(:agent_changed) do
    Map.merge(place(), %{
      "restore" => true,
      "changes" => [%{"label" => "Name", "from" => "Case PM", "to" => "Triage PM"}]
    })
  end

  defp detail(:handover) do
    Map.merge(place(), %{
      "skip" => true,
      "sources" => [
        %{"kind" => "jira", "name" => "Support open", "reason" => "Every ask"},
        %{"kind" => "slack", "name" => "#support", "reason" => "Named in 31 turns"}
      ]
    })
  end

  defp detail(:conflict) do
    side = fn key, value ->
      %{
        "key" => key,
        "value" => value,
        "source" => "Slack",
        "at" => "2026-12-10T09:00:00Z",
        "added" => "2026-12-11T09:00:00Z",
        "review" => "Unreviewed"
      }
    end

    Map.put(place(), "conflict", %{
      "label" => "status",
      "draft" => "Live since Monday. It is late.",
      "sides" => [side.("a", "Live since Monday"), side.("b", "It is late")]
    })
  end

  defp detail(:note), do: place()
  defp detail(:stuck_session), do: %{"error" => "crashed", "chat_slug" => "triage-pm"}
  defp detail(:failed_routine), do: %{"error" => "Profile rate limited", "run" => "r-1"}

  defp detail(:failed_commitment),
    do: %{"error" => "The PM did not get it", "chat_slug" => "triage-pm"}

  defp detail(:errored_pr_watch) do
    %{
      "error" => "GitHub did not answer.",
      "link" => "https://github.com/acme/pay/pull/7",
      "chat_slug" => "triage-pm"
    }
  end

  defp detail(:pm_proposal),
    do: %{"title" => "Repair the retry", "outcome" => "It ships", "revision" => 0}

  defp detail(:failed_command) do
    run = %{"outcome" => "failed", "reason" => "Exit code 1", "last_line" => "disk full"}
    %{"routine" => %{"name" => "Nightly copy", "failed_runs" => 1}, "run" => run, "said" => nil}
  end

  defp detail(:command_result) do
    said = %{
      "outcome" => "ok",
      "finished_at" => "2026-12-11T09:00:00Z",
      "result" => "All copied\n\nFive of five.",
      "tell" => "home"
    }

    %{"routine" => %{"name" => "Nightly copy"}, "said" => said}
  end

  defp detail(:eval_change) do
    task = %{"name" => "Greet", "counts" => [3, 10, 10, 10], "safe" => 100, "could_hide" => nil}
    %{"part" => "Mumble slowly.", "version" => 2, "changed" => false, "tasks" => [task]}
  end

  defp detail(:paused_watch) do
    %{
      "chat_slug" => "triage-pm",
      "watch" => %{
        "kind" => "interval",
        "status" => "paused",
        "stop_condition" => "the build is green",
        "interval_seconds" => 600,
        "runs_count" => 4
      }
    }
  end

  defp detail(:update_approval),
    do: updater(UpdaterStub.approval())

  defp detail(:update_failed), do: updater(UpdaterStub.failure())
  defp detail(_kind), do: nil

  defp updater(says),
    do: %{runs: %{commit: "b"}} |> Map.merge(says) |> Jason.encode!() |> Jason.decode!()

  defp row(kind, rich?) do
    item = %{
      "id" => "x-#{kind}",
      "kind" => to_string(kind),
      "group" => Map.get(@groups, kind, "decide"),
      "title" => "A #{kind} from annex",
      "source" => Map.get(%{bw: "bw", card: "mcpd"}, kind, "ontic"),
      "at" => "2026-12-11T09:00:00Z"
    }

    detail = if is_map(rich?), do: rich?, else: detail(kind)

    item =
      if rich?,
        do: Map.merge(item, %{"detail" => detail, "digest" => Remote.digest(detail)}),
        else: item

    version = if rich?, do: Ontic.Fleet.Protocol.version()
    capabilities = %{"mcpd_cards" => rich? != false}

    peer = %{
      name: "annex",
      enabled: true,
      status: :online,
      allowed_domains: [:work],
      snapshot: %{
        "waiting" => [item],
        "agents" => [],
        "capabilities" => capabilities,
        "protocol_version" => version
      }
    }

    [row] = Remote.rows([peer])
    row
  end

  defp render(row, detail \\ %{}),
    do:
      render_component(&ObjectComponents.home_object/1,
        row: row,
        detail: detail,
        now: DateTime.utc_now()
      )
      |> LazyHTML.from_fragment()

  defp says_where?(html), do: LazyHTML.text(html) =~ ~r/ on annex(\.| is not connected)/

  # A control that acts or opens: a button that is not off, or a link.
  defp controls(html) do
    buttons = for b <- LazyHTML.query(html, "button:not([disabled])"), do: b
    links = for a <- LazyHTML.query(html, "a[href]"), do: a
    buttons ++ links
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "every kind a peer sends offers a control or says where to decide it, with its detail or without" do
    for kind <- Remote.kinds(), rich? <- [true, false] do
      html = render(row(kind, rich?))

      shape = "#{kind} (#{if rich?, do: "detail", else: "bare"})"
      assert controls(html) != [] or says_where?(html), shape <> " is a dead card"

      # A card or draft whose machine's mcpd takes no decision is off and
      # says why instead; anything else still waits on them.
      off? = Enum.any?(LazyHTML.query(html, "button[disabled]"))

      assert off? or
               LazyHTML.text(html) =~ ~r/Your call|Conflict|Stuck|Paused|Failing|Result|Proposal/,
             shape <> " reads as handled"
    end
  end

  @tag spec: "ontic.attention.signoff_lists_facts"
  test "a linked machine's draft shows the id it goes to and every Jira field" do
    payload = %{
      "kind" => "jira_create",
      "to" => "HARBOR",
      "to_label" => "Kites",
      "body" => "[Task] Sail",
      "assignee" => "zuri",
      "fields" => %{"priority" => "High"}
    }

    html =
      render_component(&ObjectComponents.signoff_object/1,
        id: "draft",
        who: "Case PM",
        remote: "r1",
        view: %{
          hold: %Hold{
            ref: "h-1",
            kind: :draft,
            status: :pending,
            target: "Kites",
            payload: payload
          },
          facts: [],
          pending?: true,
          notices: [],
          approve: "Approve",
          if_approve: "",
          if_deny: "",
          line: nil
        }
      )
      |> LazyHTML.from_fragment()

    assert html |> LazyHTML.query("#draft-to") |> LazyHTML.text() =~ "Kites (HARBOR)"
    fields = html |> LazyHTML.query("#draft-fields") |> LazyHTML.text()
    for text <- ~w(Assignee zuri priority High), do: assert(fields =~ text)
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "a draft takes No while its machine's mcpd is off, a card does not" do
    for {kind, no} <- [
          draft: "button[id$=-deny]:not([disabled])",
          card: "button[id$=-deny][disabled]"
        ] do
      row = row(kind, true)
      html = render(%{row | data: %{row.data | mcpd?: false}})

      assert Enum.any?(LazyHTML.query(html, no)), "Deny on a #{kind}"
      assert Enum.any?(LazyHTML.query(html, "button[id$=-approve][disabled]"))
      assert LazyHTML.text(html) =~ "mcpd on annex is not connected."
    end
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "no row opens a page that does not show it, with or without a thread, a link or a project" do
    thread = %{slug: "triage-pm", name: "Triage PM", path: "/instances/annex/chat/triage-pm"}

    for kind <- Remote.kinds(),
        rich? <- [true, false],
        thread <- [thread, nil],
        without <- [[], [:link], [:project_slug], [:link, :project_slug, :chat_slug]] do
      row = row(kind, rich?)
      data = %{row.data | thread: thread, meta: Map.drop(row.data.meta, without)}
      html = render(%{row | data: data})
      hrefs = for a <- LazyHTML.query(html, "a[href]"), h <- LazyHTML.attribute(a, "href"), do: h
      shape = "#{kind} #{inspect({rich?, thread && :thread, without})}"

      refute Enum.any?(hrefs, &(&1 =~ "/projects/")), shape <> " opens the read-only page"

      if kind not in [:update_approval, :update_failed],
        do:
          refute(Enum.any?(hrefs, &(&1 =~ ~r"^/instances/annex/?$")), shape <> " opens a machine")

      decides? = Enum.any?(LazyHTML.query(html, "button"))
      assert decides? or says_where?(html), shape <> " does not say what to do"
    end
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "the sources, a conflict and a change stand on the card they are decided on" do
    sources = render(row(:handover, true))
    assert LazyHTML.text(sources) =~ "Support open"
    assert LazyHTML.text(sources) =~ "Named in 31 turns"
    card = "#object-peer-annex--x-handover"
    assert Enum.any?(LazyHTML.query(sources, card <> "-approve"))
    refute Enum.any?(LazyHTML.query(sources, card <> "-open"))

    # One source this build cannot read, and the owner would approve it unseen.
    detail = put_in(detail(:handover), ["sources", Access.at(0)], %{"kind" => "new"})
    unread = render(row(:handover, detail))
    refute Enum.any?(LazyHTML.query(unread, card <> "-approve"))
    assert LazyHTML.text(unread) =~ "on this project's Handover tab on annex."

    conflict = render(row(:conflict, true))
    id = "#object-peer-annex--x-conflict"
    assert LazyHTML.text(LazyHTML.query(conflict, id <> "-side-a")) =~ "Live since Monday"
    assert LazyHTML.text(LazyHTML.query(conflict, id <> "-side-b")) =~ "It is late"

    for part <- ~w(-keep-a -keep-b -keep-both -combine),
        do: assert(Enum.any?(LazyHTML.query(conflict, id <> part)), part)

    change = render(row(:agent_changed, true))
    text = LazyHTML.text(LazyHTML.query(change, "#object-peer-annex--x-agent_changed-changes"))
    assert text =~ "Case PM"
    assert text =~ "Triage PM"
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "an older peer's rows offer no decision it cannot take, and Restore only where it undoes" do
    bare = render(row(:agent_changed, false))
    assert LazyHTML.query(bare, "[phx-value-decision]") |> Enum.to_list() == []

    rich = render(row(:agent_changed, true))

    assert for(
             b <- LazyHTML.query(rich, "[phx-value-decision]"),
             do: LazyHTML.attribute(b, "phx-value-decision")
           ) == [["restore"], ["settle"]]

    # Keep the change has the border, as on the card of this machine.
    id = "#object-peer-annex--x-agent_changed"
    assert Enum.any?(LazyHTML.query(rich, id <> "-restore[data-intent=tertiary]"))
    assert Enum.any?(LazyHTML.query(rich, id <> "-settle:not([data-intent=tertiary])"))

    assert LazyHTML.text(LazyHTML.query(rich, "#object-peer-annex--x-agent_changed-settle")) =~
             "Keep the change"

    assert render(row(:handover, false))
           |> LazyHTML.query("[phx-value-decision]")
           |> Enum.empty?()

    # A machine on an older release sends neither skip nor sources for a step.
    old = row(:handover, place())
    assert old |> render() |> LazyHTML.query("[phx-value-decision]") |> Enum.empty?()

    assert LazyHTML.text(
             LazyHTML.query(
               render(row(:handover, true)),
               "#object-peer-annex--x-handover-settle[data-intent=tertiary]"
             )
           ) =~ "Skip"

    note = render(row(:note, true))

    assert for(
             b <- LazyHTML.query(note, "[phx-value-decision]"),
             do: LazyHTML.attribute(b, "phx-value-decision")
           ) == [["settle"]]

    assert LazyHTML.text(LazyHTML.query(note, "#object-peer-annex--x-note-settle")) =~ "Got it"
  end

  @tag spec: "ontic.attention.remote_stopped"
  test "what stopped on a linked machine says why, and keeps the order of its own card" do
    buttons = fn html ->
      for b <- LazyHTML.query(html, "[data-kind] [data-intent]"),
          do: b |> LazyHTML.text() |> String.trim()
    end

    stuck = render(row(:stuck_session, true))
    assert LazyHTML.text(stuck) =~ "crashed"
    assert buttons.(stuck) == ["Start it again", "Open thread", "Dismiss"]
    start = LazyHTML.query(stuck, "button[phx-click=att_retry]")
    assert LazyHTML.attribute(start, "phx-value-row") != []

    # One that its Retry does not take can only be opened or put away.
    cannot = render(row(:stuck_session, Map.put(detail(:stuck_session), "start", false)))
    assert buttons.(cannot) == ["Open thread", "Dismiss"]

    failed = render(row(:failed_routine, true))
    assert LazyHTML.text(failed) =~ "Profile rate limited"
    assert buttons.(failed) == ["Run now", "Dismiss", "Open schedules"]

    paused = render(row(:paused_watch, true))
    assert LazyHTML.text(paused) =~ "Until the build is green."
    assert buttons.(paused) == ["Keep timer", "Stop timer", "Open thread"]

    held = put_in(detail(:paused_watch), ["watch", "status"], "active")
    held = render(row(:paused_watch, put_in(held, ["watch", "held"], "budget")))
    assert buttons.(held) == ["Stop timer", "Open thread"]

    for {kind, words, names} <- [
          {:failed_command, "disk full", ["Run now", "Dismiss", "Open schedules"]},
          {:command_result, "Five of five.", ["Dismiss", "Open schedules"]},
          {:errored_pr_watch, "GitHub did not answer.",
           ["Open in Pull requests", "Open thread", "Open pull request", "Stop watching"]},
          {:failed_commitment, "The PM did not get it", ["Retry", "Dismiss", "Open thread"]},
          {:pm_proposal, "It ships", ["Accept", "Dismiss"]},
          {:eval_change, "Mumble slowly.", ["Save as v3", "Skip"]}
        ] do
      html = render(row(kind, true))
      assert LazyHTML.text(html) =~ words, "#{kind}"
      assert buttons.(html) == names, "#{kind}"
    end

    # The runs behind the counts open on that machine's own page.
    id = "0197a000-0000-7000-8000-00000000000e"
    tested = put_in(detail(:eval_change), ["tasks", Access.at(0), "experiment"], id)
    runs = &LazyHTML.attribute(LazyHTML.query(&1, "a[href*='/evals/']"), "href")
    assert runs.(render(row(:eval_change, tested))) == ["/instances/annex/evals/#{id}"]
    assert runs.(render(row(:eval_change, true))) == []

    changed = render(row(:eval_change, %{detail(:eval_change) | "changed" => true}))
    assert buttons.(changed) == ["Skip"]

    # An older release sends the row bare and takes none of these.
    for kind <- ~w(stuck_session failed_routine paused_watch failed_command command_result
                   errored_pr_watch failed_commitment pm_proposal eval_change)a do
      bare = render(row(kind, false))
      assert LazyHTML.text(bare) =~ "Decide this on annex."
      assert Enum.empty?(LazyHTML.query(bare, "button[phx-value-decision]"))
    end
  end

  # What takes a card off Home: an answer, or putting it away.
  @clears ~w(deny dismiss_question att_ack att_approve att_decide att_deny att_keep att_settle
             att_stop_pr_watch att_stop_watch att_thumbs)
  @clears_there ~w(approve deny dismiss mark_handled remove_flag settle skip stop_watch thumbs_up)

  @tag spec: ["ontic.attention.remote_home_actions", "ontic.attention.every_card_clears"]
  test "every kind of card has a control that clears it, from this machine and from a linked one" do
    kinds = drawn_kinds()
    # Home lists a flagged ticket on a line of its own (ontic.attention.flagged_list) and leaves
    # both updates to the Update button (ontic.web.shell.req.update_button).
    assert Remote.kinds() -- kinds == [:bw, :update_approval, :update_failed]

    for kind <- kinds do
      {data, detail} = least(kind)

      row = %Row{
        id: "x",
        kind: kind,
        group: :decide,
        source: :ontic,
        title: "A #{kind}",
        at: @at,
        who: %{name: "PM"},
        data: data
      }

      assert clears(render(row, detail)) != [], "#{kind} from this machine cannot be cleared"
    end

    for kind <- Remote.kinds() do
      assert kind |> row(sent(kind)) |> render() |> clears() != [],
             "#{kind} from a linked machine cannot be cleared"
    end
  end

  defp clears(html) do
    for button <- LazyHTML.query(html, "button[phx-click]:not([disabled])"),
        [click] = LazyHTML.attribute(button, "phx-click"),
        there = LazyHTML.attribute(button, "phx-value-decision"),
        click in @clears or (click == "att_remote" and hd(there) in @clears_there),
        do: click
  end

  # The kinds in the heads of home_object/1, so a new one cannot miss this test.
  defp drawn_kinds do
    ast =
      "lib/ontic_web/components/object_components.ex" |> File.read!() |> Code.string_to_quoted!()

    {_ast, kinds} =
      Macro.prewalk(ast, [], fn
        {:def, _, [{:when, _, [{:home_object, _, _} = head, guard]}, _]} = node, kinds ->
          {node, named(guard) ++ named(head) ++ kinds}

        {:def, _, [{:home_object, _, _} = head, _]} = node, kinds ->
          {node, named(head) ++ kinds}

        node, kinds ->
          {node, kinds}
      end)

    Enum.uniq(kinds)
  end

  defp named({:in, _, [{:kind, _, _}, kinds]}), do: kinds

  defp named(pattern) do
    {_pattern, kinds} =
      Macro.prewalk(pattern, [], fn
        {:kind, kind} = node, kinds when is_atom(kind) -> {node, [kind | kinds]}
        node, kinds -> {node, kinds}
      end)

    kinds
  end

  # What a linked machine sends of a hold its owner answers.
  defp sent(:question),
    do: hold("question", %{"questions" => [%{"id" => "q", "question" => "Which?"}]})

  defp sent(:decision_ask),
    do: hold("decision_ask", %{"question" => "Which?", "options" => [%{"label" => "This"}]})

  defp sent(:routine_proposal), do: hold("routine_proposal", %{"name" => "Nightly"})
  defp sent(kind), do: detail(kind) || %{}

  # The least a row of this machine holds, as {data, detail}. A new kind needs its line here.
  defp least(:draft) do
    {%{hold: hold}, _} = least_hold(:draft)

    {%{hold: hold},
     Map.take(ObjectComponents.pending_signoff(%{hold: hold, who: "PM"}, nil), [:signoff])}
  end

  defp least(:tool_hold), do: least_hold(:tool)

  defp least(kind)
       when kind in ~w(field_change cross_domain ask question routine_proposal)a,
       do: least_hold(kind)

  defp least(:decision_ask) do
    {data, detail} = least_hold(:decision_ask)
    {Map.put(data, :options, [%{"label" => "This"}]), detail}
  end

  defp least(:conflict) do
    side =
      &%{
        key: &1,
        source: "Slack",
        at: @at,
        fact: %Fact{id: &1, value_text: &1, review: :unreviewed, inserted_at: @at}
      }

    {data, _} = least_item(:conflict)
    {data, %{conflict: %{label: "status", draft: nil, sides: [side.("a"), side.("b")]}}}
  end

  defp least(:handover), do: least_item(:handover_step)
  defp least(:note), do: least_item(:unguarded_session)

  defp least(kind) when kind in ~w(report digest proposal agent_changed)a, do: least_item(kind)

  # The instructions changed since the test, so Skip is all that is left.
  defp least(:eval_change),
    do: {%{waiting: %{part: "- A rule.", tasks: [], changed?: true, version: 1}, path: "/"}, %{}}

  defp least(:card), do: {%{card: %{"id" => "c1", "digest" => "d1"}}, %{}}

  defp least(:quota) do
    session = %Session{
      id: @id,
      end_reason: :quota,
      ended_at: @at,
      harness: :claude,
      profile: "work"
    }

    {%{session: session, agent: %{slug: "pm", name: "PM"}}, %{}}
  end

  defp least(:failed_command),
    do: {%{routine: routine(), run: nil, said: nil, agent: nil, reader: nil}, %{}}

  defp least(:command_result),
    do: {%{routine: routine(), run: %Run{id: @id, finished_at: @at}, reader: nil}, %{}}

  defp least(:errored_pr_watch),
    do: {%{pr_watch: %Watch{id: @id, repo_slug: "o/a", pr_number: 1, status: :errored}}, %{}}

  defp least(:failed_login),
    do: {%{login: %Ontic.Events.Source{id: @id, provider: "slack", login: "robin"}}, %{}}

  defp least(:update_approval) do
    here = %{
      name: "here",
      peer: nil,
      down: false,
      here?: true,
      status: update(UpdaterStub.approval())
    }

    {%{
       machines: [here],
       commit: here.status.waiting.commit,
       files: [],
       compare: [],
       waits?: true
     }, %{}}
  end

  defp least(:update_failed), do: {%{update: update(UpdaterStub.failure())}, %{}}

  defp least(kind)
       when kind in ~w(pm_proposal failed_commitment failed_routine paused_watch stuck_session)a,
       do: {%{}, %{}}

  defp least_hold(kind),
    do: {%{hold: %Hold{id: @id, ref: "h-1", kind: kind, payload: %{}, inserted_at: @at}}, %{}}

  defp least_item(kind),
    do: {%{item: %Item{id: @id, kind: kind, summary: "Look", refs: %{}}}, %{}}

  defp routine, do: %Routine{id: @id, name: "Nightly", failed_runs: 1, failing_since: @at}

  defp update(says) do
    {:ok, status} = says |> updater() |> Updater.parse()
    status
  end
end
