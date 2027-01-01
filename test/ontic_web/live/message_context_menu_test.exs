defmodule OnticWeb.MessageContextMenuTest do
  # A thread message's context menu (stage CTXMENU1) on the fake harness:
  # Quote in reply, Copy message, Copy reference, Ask in side chat,
  # Diagnose, which hands the message to Diagnose's composer, and Send to
  # another agent, which sends nothing and opens the target with the quote
  # on its composer.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]

  alias Ontic.{FakeHarness, FleetStub, Projects, Runtime, Threads}
  alias OnticWeb.ThreadLive.ContextMenu

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded}
  end

  @tag spec: ["ontic.web.threads.req.message_menu", "ontic.ontology.req.project_truth"]
  test "the owner can adopt or contradict a quiet choice and undo either", %{conn: conn, s: s} do
    session = Ontic.ToolsHelpers.session!(s.pm)
    actor = {:agent, s.pm.id, session.id, 1}

    {:ok, %{fact: provisional}} =
      Ontic.Ontology.capture_agreement(actor, s.triage, "Storage", "Storage: SQLite", %{
        "role" => "provisional"
      })

    {:ok, view, _} = live(conn, "/chat/triage-pm")

    for choice <- ["Storage: SQLite", "Storage: Postgres"] do
      view
      |> element("#composer")
      |> render_hook("send", %{
        "text" => "/decide " <> choice,
        "message_id" => Ecto.UUID.generate()
      })

      assert has_element?(view, "#decision-receipt summary", choice)

      assert [%{value: ^choice, review: :confirmed} = current] =
               Ontic.Ontology.Resolver.agreements(s.triage).current

      assert current.subject_id == provisional.subject_id
      assert Ontic.Repo.reload!(provisional).replaced_by_id == current.id
      view |> element("#decision-undo") |> render_click()
      assert Ontic.Ontology.Fact.standing?(Ontic.Repo.reload!(provisional))
      assert Ontic.Ontology.Resolver.agreements(s.triage).current == []
    end
  end

  @tag spec: ["ontic.web.threads.req.message_menu", "ontic.web.threads.req.mobile_composer_dock"]
  test "a finished reply's menu quotes, copies, asks on the side and diagnoses", %{
    conn: conn,
    s: s
  } do
    {view, run} = replied(conn, s, "Ship the poller fix today.")
    refute has_element?(view, "#msg-ctx-menu")
    more = "[data-msg-more='#{run}'][aria-label='More actions']"
    # More lights ink from aria-expanded, which .Overlay sets from data-opener.
    assert has_element?(view, more <> "[aria-haspopup=menu][aria-expanded=false]")
    assert has_element?(view, ".o-copy-row.max-desk\\:gap-5 " <> more)
    # app.js copies on a click anywhere in a [data-copy], so the row must not be one.
    assert has_element?(view, "#entries > [data-copy-row] " <> more)
    refute has_element?(view, "#entries > [data-copy]")

    open_menu(view, %{"kind" => "run", "id" => run})
    assert has_element?(view, "#msg-ctx-menu[phx-hook$=Overlay][data-x='240'][data-y='360']")
    # Over the inspector, which may stand beside the thread.
    assert has_element?(view, "#msg-ctx-menu-menu.layer-toast")
    assert has_element?(view, "#msg-ctx-copy[data-copy-menu='Ship the poller fix today.']")

    comment = view |> element("#msg-ctx-comment") |> render()
    assert comment =~ "ontic:snap"
    assert comment =~ "Triage PM"
    assert comment =~ "/chat/triage-pm?"

    assert view |> element("#msg-ctx-side") |> render() =~
             "/btw Regarding \\&quot;Ship the poller fix today.\\&quot;: "

    more_id = view |> element(more) |> render() |> attr_id()
    open_menu(view, %{"kind" => "run", "id" => run, "opener" => more_id})
    assert has_element?(view, "#msg-ctx-menu[data-opener='#{more_id}']")

    assert has_element?(view, "#composer-dock[phx-hook$='ComposerDock'] #composer-input")

    dock =
      OnticWeb.HookSource.read!("lib/ontic_web/components/thread_components.ex", ".ComposerDock")

    assert dock =~ ~s|e.target.closest?.("#msg-ctx-quote")|
    assert dock =~ ~s({capture: true, signal})

    selection =
      OnticWeb.HookSource.read!(
        "lib/ontic_web/components/thread_components.ex",
        ".SelectionQuote"
      )

    assert selection =~ ~r/dispatchEvent\(new CustomEvent\("composer:reopen".*\n\s*input\?\.focus/

    view |> element("#msg-ctx-quote") |> render_click()
    assert has_element?(view, "#composer-chips [data-chip=quote]", "Triage PM")
    refute has_element?(view, "#msg-ctx-menu")

    open_menu(view, %{"kind" => "run", "id" => run})
    session = :sys.get_state(view.pid).socket.assigns.session_id
    reference = "/chat/triage-pm?turn=1&session=#{session}"

    assert has_element?(
             view,
             "#msg-ctx-reference[data-copy-menu='#{reference}']",
             "Copy reference"
           )

    ids =
      view
      |> element("#msg-ctx-menu")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[role=menuitem]")
      |> LazyHTML.attribute("id")

    assert Enum.take(ids, 4) == ~w(msg-ctx-quote msg-ctx-comment msg-ctx-forward msg-ctx-side)
    assert "msg-ctx-new-thread" in ids
    assert "msg-ctx-turns" in ids

    assert Enum.take(ids, -4) ==
             ~w(msg-ctx-copy msg-ctx-reference msg-ctx-menu-annotate msg-ctx-menu-part)
  end

  @tag spec: "ontic.web.threads.req.image_copy"
  test "an image leads the menu, and a message with no words has its image's items alone", %{
    conn: conn,
    s: s
  } do
    {view, run} = replied(conn, s, "Ship the poller fix today.")
    image = %{"src" => "/files/a/abc", "name" => "Pier.jpg", "open" => "lightbox-YQ-open"}
    open_menu(view, %{"kind" => "run", "id" => run, "image" => image})
    assert has_element?(view, "#msg-ctx-image-copy[data-copy-image='/files/a/abc']", "Copy image")
    assert view |> element("#msg-ctx-image-open", "Open") |> render() =~ "#lightbox-YQ-open"
    download = "#msg-ctx-image-download[href='/files/a/abc'][download='Pier.jpg']"
    assert has_element?(view, download <> ":not([target])", "Download")

    assert ["msg-ctx-image-copy", "msg-ctx-image-open", "msg-ctx-image-download" | rest] =
             items(view)

    assert "msg-ctx-quote" in rest and "msg-ctx-copy" in rest

    open_menu(view, %{"kind" => "you", "id" => "you-none", "text" => "", "image" => image})

    assert [
             "msg-ctx-image-copy",
             _open,
             _download,
             "msg-ctx-menu-annotate",
             "msg-ctx-menu-part"
           ] = items(view)

    # Only a file of this Ontic, and only a plain id, comes back into the page.
    for src <- ["https://example.com/a.png", "//example.com/a.png", "/\\example.com/a.png", nil] do
      open_menu(view, %{"kind" => "run", "id" => run, "image" => %{image | "src" => src}})
      refute has_element?(view, "#msg-ctx-image-copy")
    end

    open_menu(view, %{"kind" => "run", "id" => run, "image" => %{image | "open" => "a, body"}})
    refute has_element?(view, "#msg-ctx-image-open")
  end

  defp items(view) do
    view
    |> element("#msg-ctx-menu")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[role=menuitem]")
    |> LazyHTML.attribute("id")
  end

  @tag spec: ["ontic.web.threads.req.message_menu"]
  test "Send in new thread opens a fresh thread with the message quoted on its composer", %{
    conn: conn,
    s: s
  } do
    {view, run} = replied(conn, s, "Ship the poller fix today.")
    open_menu(view, %{"kind" => "run", "id" => run})

    assert has_element?(view, "#msg-ctx-new-thread", "Send in new thread")
    assert has_element?(view, "#msg-ctx-turns", "Jump to turn")

    view |> element("#msg-ctx-new-thread") |> render_click()
    assert_patch(view)
    assert has_element?(view, "#composer-chips [data-chip=quote]", "Triage PM")
    refute has_element?(view, "#msg-ctx-menu")
  end

  @tag spec: ["ontic.web.threads.req.message_menu"]
  test "Send in new thread preserves the source thread's login, model, permission, and domain", %{
    conn: conn
  } do
    alt_profile = "personal-" <> Ecto.UUID.generate()
    assert {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, alt_profile}, :personal)

    {:ok, source} =
      Threads.create_standalone(
        %{profile: alt_profile, model: "sonnet", permission: :run_free},
        by: :owner
      )

    {:ok, view, _html} = live(conn, "/chat/" <> source.id)
    render_async(view)

    open_menu(view, %{
      "kind" => "you",
      "id" => "you-keep-domain",
      "text" => "Keep this note personal."
    })

    view |> element("#msg-ctx-new-thread") |> render_click()
    path = assert_patch(view)
    "/chat/" <> created_id = path

    created = Threads.get(created_id)
    assert created.id != source.id
    assert created.harness == source.harness
    assert created.profile == alt_profile
    assert created.model == "sonnet"
    assert created.permission == :run_free
    assert Ontic.Domains.domain_of({created.harness, created.profile}) == :personal
    assert has_element?(view, "#composer-chips [data-chip=quote]", "You")
  end

  @tag spec: ["ontic.web.threads.req.message_diagnose", "ontic.web.threads.req.message_reference"]
  test "Ask Operator on a reply puts it and its reference on the Operator's composer and sends nothing",
       %{conn: conn, s: s} do
    diagnose = Ontic.Operator.agent()
    {view, run} = replied(conn, s, "Ship the poller fix today.")
    session = :sys.get_state(view.pid).socket.assigns.session_id

    open_menu(view, %{"kind" => "run", "id" => run})
    view |> element("#msg-ctx-diagnose", "Ask Operator about this") |> render_click()

    assert_patch(view, "/chat/operator")
    # The field stays theirs: the reference rides on the quote chip, which
    # wears Triage PM's mark, not the Operator's.
    refute_push_event(view, "composer:prefill", %{thread: "operator"})

    assert has_element?(
             view,
             "#composer-chips [data-chip=quote]",
             ~r/Triage PM at \d{1,2}:\d\d\x{A0}[AP]M/u
           )

    refute has_element?(view, "#composer-chips", "/chat/")
    refute has_element?(view, "#msg-ctx-menu")

    [chip] = :sys.get_state(view.pid).socket.assigns.chips["operator"]
    reference = "/chat/triage-pm?turn=1&session=#{session}"
    assert chip.meta.ref == reference
    assert chip.meta.mark == Ontic.Agents.Icon.mark_for(Ontic.Agents.get("triage-pm"))
    refute chip.meta.mark == Ontic.Agents.Icon.mark_for(diagnose)

    assert Ontic.Composer.compose([chip], "Why so slow?") =~
             ~r/\A\[Triage PM at \d{1,2}:\d\d\x{A0}[AP]M\]\(#{Regex.escape(reference)}\)\n> Ship the poller fix today\.\n\nWhy so slow\?\z/u

    # Nothing went to the Operator: no session, no brief, no ledger dump.
    assert Ontic.Runtime.lookup({:chat, diagnose.id}) == nil

    refute Ontic.Repo.exists?(
             from(x in Ontic.Sessions.Session, where: x.agent_id == ^diagnose.id)
           )
  end

  @tag spec: "ontic.web.threads.req.message_menu"
  test "Send to another agent puts the quote on the target's composer and opens it", %{
    conn: conn,
    s: s
  } do
    {:ok, target} = Threads.create(s.triage, %{title: "Release notes"}, by: :owner)
    {view, run} = replied(conn, s, "Ship the poller fix today.")

    open_menu(view, %{"kind" => "run", "id" => run})
    view |> element("#msg-ctx-forward") |> render_click()
    assert has_element?(view, "#forward-message-sheet #forward-message-quote", "poller")
    assert has_element?(view, "#forward-target-chief-of-staff")
    refute has_element?(view, "#forward-target-triage-pm")
    assert has_element?(view, "#forward-message-send[disabled]")

    view |> form("#forward-message-form", %{q: "release"}) |> render_change()
    refute has_element?(view, "#forward-target-chief-of-staff")
    view |> element("#forward-target-#{target.id}") |> render_click()
    assert has_element?(view, "#forward-target-#{target.id}[role=option][aria-selected=true]")

    view
    |> form("#forward-message-form", %{q: "release", note: "Add this to the notes."})
    |> render_submit()

    assert_patch(view, "/chat/" <> target.id)
    assert_push_event(view, "composer:prefill", %{thread: thread, text: "Add this to the notes."})
    assert thread == target.id
    assert has_element?(view, "#composer-chips [data-chip=quote]", "Triage PM")
    refute has_element?(view, "#forward-message-sheet")
  end

  @tag spec: "ontic.web.threads.req.message_menu"
  test "Send to another agent opens a linked machine's lead with the quote", %{conn: conn, s: s} do
    FleetStub.use_stub!()

    snapshot = %{
      "capabilities" => %{"thread_tree" => true},
      "agents" => [
        linked_agent("notes", "Release notes", %{"open" => true}),
        linked_agent("garden-pm", "Garden PM", %{"lead" => true})
      ]
    }

    FleetStub.online!("annex", snapshot, fn conn ->
      %{private: %{req_private: %{ontic_thread: {owner, ref}}}} = conn

      page = %{
        "thread" => %{
          "slug" => "garden-pm",
          "kind" => "chat",
          "name" => "Garden PM",
          "takes" => ["files"]
        }
      }

      data = "event: page\ndata: #{Jason.encode!(Map.put(page, "entries", []))}\n\n"
      send(owner, {:remote_thread, ref, {:data, data}})

      receive do
        :close_stream -> Plug.Conn.send_resp(conn, 200, "")
      end
    end)

    {:ok, project} =
      Projects.create(:owner, %{name: "Shed", slug: "shed", domain: :work, repo_key: "acme/shed"})

    {:ok, pm} = Projects.Lead.ensure(:owner, project)
    {:ok, thread} = Threads.create(s.triage, %{title: "Paint the door"}, by: :owner)
    own = %{lead: pm.slug, thread: thread.id}

    {view, run} = replied(conn, s, "Ship the poller fix today.")
    open_menu(view, %{"kind" => "run", "id" => run})
    view |> element("#msg-ctx-forward") |> render_click()
    lead = "#forward-target-peer-annex--garden-pm"
    assert has_element?(view, lead <> " [data-instance=annex]")
    # The lead stands before the thread the machine named first.
    assert has_element?(view, lead <> " ~ #forward-target-peer-annex--notes")
    # So does this machine's own.
    assert has_element?(view, "#forward-target-#{own.lead} ~ #forward-target-#{own.thread}")

    view |> form("#forward-message-form", %{q: "annex garden"}) |> render_change()
    refute has_element?(view, "#forward-target-peer-annex--notes")
    view |> element(lead) |> render_click()

    view
    |> form("#forward-message-form", %{q: "annex garden", note: "Plan this."})
    |> render_submit()

    assert_patch(view, "/instances/annex/chat/garden-pm")
    assert_push_event(view, "composer:prefill", %{thread: thread, text: "Plan this."})
    assert eventually(fn -> has_element?(view, "[data-thread='#{thread}']") end, 2_000)
    assert has_element?(view, "#composer-chips [data-chip=quote]", "Triage PM")
  end

  @tag spec: "ontic.web.threads.req.message_menu"
  test "a linked machine lists its leads and open threads, and one out of reach is off" do
    peer = %{
      name: "annex",
      enabled: true,
      status: :online,
      allowed_domains: [:work],
      last_seen_at: ~U[2026-12-09 09:00:00Z],
      snapshot: %{
        "protocol_version" => Ontic.Fleet.Protocol.version(),
        "agents" => [
          linked_agent("garden-pm", "Garden PM", %{"lead" => true}),
          linked_agent("notes", "Release notes", %{"open" => true}),
          linked_agent("old", "Old notes", %{}),
          linked_agent("diary", "Diary", %{"open" => true, "domain" => "personal"}),
          linked_agent("bw-1", "bw-1", %{"open" => true, "key" => "worker:bw-1"})
        ]
      }
    }

    labels = fn targets -> Enum.map(targets, & &1.label) end
    assert labels.(ContextMenu.linked_targets(nil, [peer])) == ["Garden PM", "Release notes"]
    assert ContextMenu.linked_targets(nil, [%{peer | enabled: false}]) == []

    # The thread the message is in is left out.
    open = "/instances/annex/chat/notes?message=msg-1"
    assert labels.(ContextMenu.linked_targets(open, [peer])) == ["Garden PM"]

    older = %{peer | snapshot: Map.delete(peer.snapshot, "protocol_version")}

    assert [%{label: "annex", off: "Runs an older Ontic"}] =
             ContextMenu.linked_targets(nil, [older])

    down = ContextMenu.linked_targets(nil, [%{peer | status: :offline}])
    assert ["annex"] = labels.(ContextMenu.shown(down, "garden"))

    list =
      render_component(&ContextMenu.target_list/1,
        id: "targets",
        row: "target-",
        targets: down,
        on_pick: "pick"
      )

    assert list =~ "Out of reach"

    assert list |> LazyHTML.from_fragment() |> LazyHTML.query("button[disabled]") |> Enum.count() ==
             1
  end

  @tag spec: "ontic.web.threads.req.message_menu"
  test "a pick that crosses from Personal to Work says so before they open it" do
    work = %{slug: "w", label: "Release notes", mark: :unknown, path: "/chat/w", domain: :work}
    home = %{slug: "p", label: "Reading list", mark: :unknown, path: "/chat/p", domain: :personal}

    forward = %{
      message: %{text: "Read this."},
      from: :personal,
      targets: [work, home],
      q: "",
      note: ""
    }

    crossing =
      render_component(&ContextMenu.forward_sheet/1, forward: Map.put(forward, :picked, "w"))

    assert crossing =~ "Crosses from Personal to Work"
    assert crossing =~ "Open Release notes"

    staying =
      render_component(&ContextMenu.forward_sheet/1, forward: Map.put(forward, :picked, "p"))

    refute staying =~ "Crosses from Personal to Work"
  end

  defp linked_agent(slug, name, fields) do
    Map.merge(
      %{
        "slug" => slug,
        "name" => name,
        "key" => "thread:" <> slug,
        "presence" => "off",
        "open" => false,
        "lead" => false,
        "harness" => "claude",
        "domain" => "work"
      },
      fields
    )
  end

  # Triage PM's thread after one turn that replied `text`, and its run id.
  defp replied(conn, s, text) do
    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    {:ok, view, _html} = live(conn, "/chat/triage-pm")

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             2_000
           )

    view
    |> element("#composer")
    |> render_hook("send", %{
      "text" => "!reply " <> text,
      "message_id" => "m-ctx-#{System.unique_integer([:positive])}"
    })

    await_event(id, {:turn_done, _})

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns.runs |> Map.keys() |> Enum.any?() end,
             2_000
           )

    [run | _] = view.pid |> :sys.get_state() |> then(& &1.socket.assigns.runs) |> Map.keys()
    {view, run}
  end

  defp open_menu(view, params) do
    view
    |> element("#dock-band")
    |> render_hook("msg_ctx_open", Map.merge(%{"x" => 240, "y" => 360}, params))
  end

  defp attr_id(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.attribute("id") |> hd()
end
