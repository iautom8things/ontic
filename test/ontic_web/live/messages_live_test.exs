defmodule OnticWeb.MessagesLiveTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [start!: 1, start!: 2, await_event: 2, eventually: 1]

  alias Ontic.{FakeHarness, Ledger, Pending, Repo, Runtime, Tools, ToolsHelpers}
  alias Ontic.Agents.HouseLines
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context
  alias OnticWeb.ThreadCost
  alias OnticWeb.ThreadLive.Entries

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{seeded: seeded}
  end

  # The PM runs work and the chief of staff personal, so the PM's session
  # pre-allows the cross-domain notice (Ontic.Messages.CrossDomainTest).
  defp allow_personal(session_id) do
    Rows.allow_cross_domain!(session_id, :personal)
    session_id
  end

  @tag spec: "ontic.runtime.session.req.agent_message_sender"
  test "owner card reads personal title with legacy fallback, and PM chat shows sending thread title",
       %{conn: conn, seeded: s} do
    {:ok, home} =
      Ontic.Threads.create_standalone(%{agent: s.chief, title: "Home notes"}, by: :owner)

    sender = ToolsHelpers.session!(s.pm) |> Context.for_session()

    hold =
      %{ref: ref} =
      ToolsHelpers.held_message!(sender.session, home.id, "Check queue",
        name: s.chief.name,
        owner_name: home.title
      )

    assert hold.payload["target"] == "Chief of staff"

    for {card, label} <- [
          {hold, home.title},
          {%{hold | payload: Map.delete(hold.payload, "owner_target")}, "Chief of staff"}
        ] do
      html =
        render_component(&OnticWeb.ObjectComponents.cross_domain_object/1, hold: card)
        |> LazyHTML.from_fragment()

      assert LazyHTML.text(LazyHTML.query(html, "#cross-#{ref}-if-allow")) =~
               label <> " gets it now"

      assert LazyHTML.text(html) =~ "Nothing reaches " <> label
    end

    title = "Productization & Self-Hosting Lead"
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: title}, by: :owner)
    thread_sender = ToolsHelpers.session!(s.pm, thread_id: thread.id) |> Context.for_session()
    receiver = start!(s.pm)
    await_event(receiver, {:session_started, _})
    {:ok, view, _} = live(conn, ~p"/chat/#{s.pm.slug}")
    render_async(view, 5_000)

    assert {:ok, %{message_id: mid, to: %{agent: name}}} =
             Ontic.Messages.send(thread_sender, receiver, "Check the queue.", "messages.send")

    assert name == s.pm.name
    assert Repo.get_by!(Ontic.Runtime.Inbox.Row, message_id: mid).sender_name == title

    assert eventually(fn ->
             has_element?(view, "#entries [data-sender=peer]", "From " <> title)
           end)
  end

  @tag spec: "ontic.web.threads.req.agent_traffic"
  test "a second thread with the same mark gives the first message its name", %{
    conn: conn,
    seeded: s
  } do
    receiver = start!(s.pm)
    await_event(receiver, {:session_started, _})
    {:ok, view, _html} = live(conn, ~p"/chat/#{s.pm.slug}")
    render_async(view, 5_000)

    write = fn title ->
      {:ok, thread} = Ontic.Threads.create(s.triage, %{title: title}, by: :owner)
      from = ToolsHelpers.session!(s.pm, thread_id: thread.id) |> Context.for_session()
      {:ok, _} = Ontic.Messages.send(from, receiver, "About " <> title, "messages.send")
    end

    row = "[data-row=traffic] > [data-author='Seed bench'] "
    write.("Seed bench")
    assert eventually(fn -> has_element?(view, row <> "[data-name=hover]", "Seed bench") end)

    write.("Pump login")
    assert eventually(fn -> has_element?(view, row <> "[data-name=rest]", "Seed bench") end)
    assert has_element?(view, "[data-author='Pump login'] [data-name=rest]", "Pump login")
  end

  @tag spec: ["ontic.web.threads.req.agent_message_link", "ontic.web.threads.req.sent_messages"]
  test "the sender's live thread links the call to the recipient, and Grok strips launch instructions",
       %{conn: conn, seeded: s} do
    sender = start!(s.pm) |> allow_personal()
    receiver = start!(s.chief)
    await_event(sender, {:session_started, _})
    :ok = Runtime.send_message(receiver, "busy", "!approval Bash")

    assert %{event: {:approval_requested, %{request_id: busy}}} =
             await_event(receiver, {:approval_requested, _})

    {:ok, view, _html} = live(conn, ~p"/chat/#{s.pm.slug}")
    render_async(view, 5_000)

    say = "!tool mcp__ontic__messages_send Chief of staff\n!approval Bash\n!tool_done Sent."
    :ok = Runtime.send_message(sender, "first", say)

    assert %{event: {:tool_started, %{call_id: call_id}}} =
             await_event(sender, {:tool_started, _})

    assert %{event: {:approval_requested, %{request_id: request}}} =
             await_event(sender, {:approval_requested, _})

    ctx = Session |> Repo.get!(sender) |> Context.for_session()

    assert {:ok, _} =
             Tools.call(ctx, "messages_send", %{"to" => receiver, "text" => "Check the queue."})

    :ok = Runtime.answer_waiting(sender, request, :allow)
    await_event(sender, {:turn_done, _})

    selector = "#sent-#{call_id}"
    assert eventually(fn -> has_element?(view, selector, "Sent to #{s.chief.name}") end)

    # Whether it was read is an icon of its own shape, with words for the tooltip and a screen reader.
    assert has_element?(view, selector <> " [data-read=false] .hero-envelope-micro")
    assert has_element?(view, selector <> " [data-read=false] .sr-only", "Not read yet")
    :ok = Runtime.answer_waiting(receiver, busy, :allow)
    assert eventually(fn -> has_element?(view, selector <> " [data-read=true]") end)
    assert has_element?(view, selector <> " [data-read=true] .hero-check-micro")
    assert has_element?(view, selector <> " [data-read=true] .sr-only", "Read ")
    refute has_element?(view, selector, "Not read yet")
    assert has_element?(view, "#sent-#{call_id} [data-mark=pick]")
    refute has_element?(view, selector <> " a")
    view |> element(selector <> " button[phx-click=toggle]") |> render_click()
    jump = ~s(#{selector} [data-opened] a[href="/sessions/#{receiver}"])
    assert has_element?(view, ~s(#{jump}[aria-label="Open thread: #{s.chief.name}"]))
    assert has_element?(view, selector <> " [data-opened]", "The text cannot be read from here.")
    assert has_element?(view, "[data-chips] " <> selector <> " [data-name=hover]", s.chief.name)
    assert has_element?(view, selector <> " [data-tip-name]", s.chief.name)

    header =
      "[Ontic: Triage PM, session #{Ecto.UUID.generate()}, sent this with messages.send. Not from Owner.]"

    context = "\n\n<ontic-context>\nNotes\n</ontic-context>\n\n"

    for instructions <- [HouseLines.provenance(), HouseLines.append("Base.", ["messages.*"])] do
      text = instructions <> context <> header <> "\n\nHi"

      assert [%{type: :sent, text: "Hi"}] =
               Entries.stored([%{role: :user, message_id: "first", text: text}])
    end
  end

  @tag spec: "ontic.attention.message_loop"
  test "the loop item links both threads and settles like a note", %{conn: conn, seeded: s} do
    a = ToolsHelpers.session!(s.chief, status: :ended)
    b = ToolsHelpers.session!(s.pm, status: :ended)
    actor = {:system, :runtime}

    {:ok, {_change, item}} =
      Ledger.transact(actor, "Agents exchanged messages", fn _change ->
        {:ok,
         Pending.open!(actor, %{
           kind: :message_loop,
           summary: "10 messages in 10 minutes between Chief of staff and Triage PM.",
           refs: %{"pair" => a.id <> ":" <> b.id, "session_a" => a.id, "session_b" => b.id}
         })}
      end)

    {:ok, view, _html} = live(conn, ~p"/")
    render_async(view, 5_000)
    object = "#object-item-#{item.id}"
    assert has_element?(view, object <> ~s( a[href="/sessions/#{a.id}"]), "Open #{s.chief.name}")
    assert has_element?(view, object <> ~s( a[href="/sessions/#{b.id}"]), "Open #{s.pm.name}")
    assert has_element?(view, object <> " p", "Messages between them are still going through.")
    assert has_element?(view, object <> ~s( a[href="/sessions/#{a.id}"] [data-mark=pick]))
    assert has_element?(view, object <> ~s( a[href="/sessions/#{b.id}"] [data-mark=pick]))
    view |> element(object <> "-settle") |> render_click()
    assert Pending.get(item.id).status == :settled
    refute has_element?(view, object)
  end

  test "one diagram survives repeat watches and live wakes while distinct PRs stay visible", %{
    conn: conn,
    seeded: s
  } do
    alias Ontic.PrWatcher.Watch
    sender = start!(s.pm)
    await_event(sender, {:session_started, _})

    [first, second] =
      for number <- [133, 134] do
        Repo.insert!(%Watch{
          repo_slug: "example/quarry",
          pr_number: number,
          domain: :work,
          target_kind: :agent,
          target_ref: s.pm.id,
          status: :active,
          checks_state: :pending,
          review_state: :review_required,
          mergeable: :mergeable,
          details: %{"title" => "Build"},
          wake_on: Watch.default_wake_on(),
          expires_at: DateTime.add(DateTime.utc_now(), 86400, :second)
        })
      end

    history =
      for {w, i} <- Enum.with_index([first, second, first]) do
        %{
          role: :assistant,
          message_id: "reply-#{i}",
          text: "Watching",
          at: DateTime.to_iso8601(DateTime.utc_now()),
          tools: [
            %{
              call_id: "watch-#{i}",
              name: "mcp__ontic__pr_watch",
              input: %{},
              output: Jason.encode!(%{watch: %{id: w.id}})
            }
          ]
        }
      end

    FakeHarness.put_env(FakeHarness, history: history)
    {:ok, view, _} = live(conn, ~p"/chat/#{s.pm.slug}")
    render_async(view, 5_000)

    ids = fn ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#entries [data-pr-receipt]")
      |> LazyHTML.attribute("id")
    end

    anchors = ids.()
    assert length(anchors) == 2
    Repo.update!(Ecto.Changeset.change(first, checks_state: :failure))
    for _ <- 1..5, do: send(view.pid, {:pr_watch, {:agent, s.pm.id}})

    :ok =
      Runtime.send_system(
        sender,
        "PR watch: Example/Clay#133 build failed",
        "pr.watch",
        "pr-watch-#{first.id}-failed"
      )

    await_event(sender, {:turn_done, _})
    assert eventually(fn -> has_element?(view, "#entries", "build failed") end)
    assert ids.() == anchors

    # Simulate the stream limit dropping both confirmations. The remaining
    # wake takes over without reinserting a confirmation from scrollback.
    doc = view |> render() |> LazyHTML.from_fragment()
    [seq] = doc |> LazyHTML.query("#thread-body") |> LazyHTML.attribute("data-history-seq")

    removed =
      doc
      |> LazyHTML.query("#entries > [data-pr-entry]")
      |> LazyHTML.attribute("data-pr-entry")
      |> Enum.reject(&String.starts_with?(&1, "sent-"))

    assert removed != []
    wake = "#entries > [data-pr-entry^='sent-'] [data-pr-receipt]"
    refute has_element?(view, wake)

    render_hook(view, "pr_entries_removed", %{
      "ids" => removed,
      "thread" => s.pm.slug,
      "history" => String.to_integer(seq)
    })

    assert has_element?(view, wake, "#133")

    # Rewatch while the old notification is still in the transcript.
    Repo.update!(Ecto.Changeset.change(first, status: :stopped))

    replacement =
      first
      |> Ecto.put_meta(state: :built)
      |> Map.put(:id, Ecto.UUID.generate())
      |> Repo.insert!()

    send(view.pid, {:pr_watch, {:agent, s.pm.id}})
    assert eventually(fn -> not has_element?(view, wake) end)

    :ok =
      Runtime.send_system(
        sender,
        "PR watch: Example/Clay#133 checks passed",
        "pr.watch",
        "pr-watch-#{replacement.id}-ok"
      )

    await_event(sender, {:turn_done, _})

    assert eventually(fn ->
             has_element?(
               view,
               "#entries > [data-pr-entry*='#{replacement.id}'] [data-pr-receipt]",
               "#133"
             )
           end)

    refute has_element?(view, "#entries > [data-pr-entry*='#{first.id}'] [data-pr-receipt]")
  end

  test "rejoining and trimming a failed launch keeps it out of unrelated refreshes", %{
    conn: conn,
    seeded: s
  } do
    sender = start!(s.pm)
    await_event(sender, {:session_started, _})
    ref = "failed-launch"

    {:ok, _} =
      Ledger.transact({:system, :test}, "Record launch failure", fn _ ->
        {:ok,
         Repo.insert!(%Ontic.Workers.Worker{
           ticket_ref: ref,
           title: "Launch check",
           project_id: s.triage.id,
           domain: :work,
           started_by_agent_id: s.pm.id,
           board: "chat",
           repo: "/tmp/chat",
           harness: :claude,
           status: :failed,
           error: "Checkout failed"
         })}
      end)

    launch = %{
      call_id: "launch",
      name: "mcp__ontic__workers_start",
      input: %{},
      output: Jason.encode!(%{ticket_ref: ref})
    }

    history =
      for i <- 1..110 do
        %{
          role: :assistant,
          message_id: "reply-#{i}",
          text: "Progress #{i}",
          at: DateTime.to_iso8601(DateTime.utc_now()),
          tools: if(i == 1, do: [launch], else: [])
        }
      end

    FakeHarness.put_env(FakeHarness, history: history)
    conn = put_connect_params(conn, %{"_mounts" => 1})
    {:ok, view, _} = live(conn, ~p"/chat/#{s.pm.slug}")
    render_async(view, 15_000)
    card = "#entries #worker-card-#{ref}"
    assert has_element?(view, card)
    :ok = Runtime.send_message(sender, "trim", Enum.map_join(1..20, "\n", &"!reply Update #{&1}"))
    await_event(sender, {:turn_done, _})

    assert eventually(fn ->
             has_element?(view, "#entries", "Update 20") and not has_element?(view, card)
           end)

    assert Enum.count(LazyHTML.query(LazyHTML.from_fragment(render(view)), "#entries > div")) ==
             120

    send(view.pid, {:workers, :activity, "unrelated"})
    refute has_element?(view, card)
  end

  test "exact history sends expand independently and never navigate on disclosure", %{
    conn: conn,
    seeded: s
  } do
    %{project: project, agent: agent} = Ontic.RuntimeCase.env_pm!()
    sender = start!(agent)
    await_event(sender, {:session_started, _})
    ctx = Session |> Repo.get!(sender) |> Context.for_session()

    receiver =
      start!(s.worker,
        profile: "work",
        project: project,
        kind: :worker,
        ticket_ref: "chat-123",
        worktree: System.tmp_dir!()
      )

    await_event(receiver, {:session_started, _})

    {:ok, _} =
      Ledger.transact({:system, :test}, "Record recipient task", fn _ ->
        {:ok,
         Repo.insert!(%Ontic.Workers.Worker{
           ticket_ref: "chat-123",
           title: "Audit retries",
           project_id: project.id,
           domain: :work,
           board: "chat",
           repo: "/tmp/chat",
           harness: :claude,
           status: :started,
           session_id: receiver,
           session_ids: [receiver]
         })}
      end)

    tools =
      for {id, text} <- [
            {"command", "/compact"},
            {"short", "Read <only>"},
            {"long", String.duplicate("long ", 75) <> "last line"},
            {"capped", String.duplicate("x", 65537) <> "unseen tail"}
          ] do
        input = %{"to" => receiver, "text" => text}

        assert {:ok, %{message_id: _} = answer} =
                 Ontic.Messages.send(ctx, receiver, text, "messages.send")

        %{
          call_id: id,
          name: "mcp__ontic__messages_send",
          input: input,
          output: Jason.encode!(answer)
        }
      end

    assert ctx.session.domain == :personal
    assert Repo.get!(Session, receiver).domain == :work

    refute Enum.any?(
             Ontic.Messages.sent(
               [sender],
               Enum.map(tools, &Ontic.Messages.result_id(&1.output)),
               [],
               :work
             ),
             & &1.visible
           )

    {:ok, other} = Ontic.Threads.create(s.triage, %{title: "Private destination"}, by: :owner)
    unrelated = ToolsHelpers.session!(s.pm, thread_id: other.id)

    Repo.insert!(%Ontic.Runtime.Inbox.Row{
      sender_session_id: sender,
      session_id: unrelated.id,
      by: :peer,
      via: "messages.send",
      message_id: "msg-private",
      text: "private body"
    })

    denied = %{
      call_id: "private",
      name: "mcp__ontic__messages_send",
      input: %{"text" => "private body", "to" => unrelated.id},
      output: Jason.encode!(%{message_id: "msg-private"})
    }

    tools = [denied | tools]

    FakeHarness.put_env(FakeHarness,
      history: [
        %{
          role: :assistant,
          message_id: "results",
          text: "",
          at: DateTime.to_iso8601(DateTime.utc_now()),
          tools: Enum.reverse(tools)
        }
      ]
    )

    {:ok, view, _} = live(conn, ~p"/chat/#{agent.slug}")
    render_async(view, 5_000)
    refute has_element?(view, "#sent-private", "Private destination")
    view |> element("#sent-private button") |> render_click()
    refute has_element?(view, "#sent-private", "private body")
    refute has_element?(view, "#sent-private", "Private destination")
    assert has_element?(view, "#sent-private a[aria-label^='Open thread: ']")
    view |> element("#sent-command button") |> render_click()
    assert has_element?(view, "#sent-command", "/compact")
    assert has_element?(view, "#sent-short", "Audit retries")

    refute has_element?(view, "#sent-short a")
    view |> element("#sent-short button[aria-expanded=false]") |> render_click()
    assert has_element?(view, "#sent-short", "Read <only>")

    assert has_element?(
             view,
             "#sent-short [data-opened] a[href='/sessions/#{receiver}'][title='Open thread: Audit retries']"
           )

    view |> element("#sent-long button") |> render_click()
    refute has_element?(view, "#sent-long", "last line")
    view |> element("#sent-long button", "Show full message") |> render_click()
    assert has_element?(view, "#sent-long", "last line")
    view |> element("#sent-long button", "Show less") |> render_click()
    refute has_element?(view, "#sent-long", "last line")
    # A worker wears the mark of the agent that started it, so its name stands beside it.
    assert has_element?(view, "#sent-short [data-name=rest]", "Audit retries")

    replay = Path.join(Ontic.TestTmp.dir!("live-sends"), "calls.jsonl")

    events =
      Enum.flat_map(tools, fn tool ->
        id = "live-" <> tool.call_id

        [
          %{event: "tool_started", call_id: id, name: tool.name, input: tool.input},
          %{event: "tool_updated", call_id: id, status: "completed", output: tool.output}
        ]
      end)

    File.write!(replay, Enum.map_join(events, "\n", &Jason.encode!/1) <> "\n")
    :ok = Runtime.send_message(sender, "live-sends", "!replay " <> replay)
    await_event(sender, {:turn_done, _})
    assert eventually(fn -> has_element?(view, "#sent-live-short button", "Audit retries") end)
    view |> element("#sent-live-short button") |> render_click()
    assert has_element?(view, "#sent-live-short", "Read <only>")
    view |> element("#sent-live-capped button") |> render_click()
    assert has_element?(view, "#sent-live-capped", "The text cannot be read from here.")
    refute has_element?(view, "#sent-live-capped", "Show full message")
    view |> element("#sent-live-private button") |> render_click()
    assert has_element?(view, "#sent-live-private a[aria-label^='Open thread: ']")
    refute has_element?(view, "#sent-live-private", "Private destination")
  end

  test "an ended personal sender can read across personal projects until focus changes", %{
    conn: conn,
    seeded: s
  } do
    %{agent: agent, project: home} = Ontic.RuntimeCase.env_pm!()

    {:ok, other} =
      Ontic.Projects.create(:owner, %{
        name: "Second project",
        slug: "second-project",
        domain: :personal
      })

    {:ok, thread} =
      Ontic.Threads.create_standalone(%{agent: s.chief, title: "Private notes"}, by: :owner)

    {:ok, _} = Ontic.Threads.attach_project(thread, other)

    sender =
      ToolsHelpers.session!(agent,
        status: :ended,
        end_reason: :finished,
        pointer: %{"id" => "personal-history"},
        project_id: home.id
      )

    recipient = ToolsHelpers.session!(s.chief, project_id: other.id, thread_id: thread.id)

    delivery =
      Repo.insert!(%Ontic.Runtime.Inbox.Row{
        sender_session_id: sender.id,
        session_id: recipient.id,
        by: :peer,
        via: "messages.send",
        message_id: "msg-notes",
        text: ""
      })

    tool = %{
      call_id: "notes",
      name: "mcp__ontic__messages_send",
      input: %{"text" => "Read the notebook", "to" => recipient.id},
      output: Jason.encode!(%{message_id: delivery.message_id})
    }

    history = [
      %{
        role: :assistant,
        message_id: "personal",
        text: "Sent",
        at: DateTime.to_iso8601(DateTime.utc_now()),
        tools: [tool]
      }
    ]

    parent = self()

    FakeHarness.put_env(FakeHarness,
      history: fn ->
        send(parent, {:reading, self()})

        receive do
          :continue -> history
        after
          10_000 -> exit(:timeout)
        end
      end
    )

    {:ok, view, _} = live(conn, ~p"/chat/#{agent.slug}")
    assert_receive {:reading, reader}, 5_000
    OnticWeb.DomainFocus.set(:work)
    assert eventually(fn -> :sys.get_state(view.pid).socket.assigns.domain_focus == :work end)
    FakeHarness.put_env(FakeHarness, history: history)
    send(reader, :continue)
    render_async(view, 10_000)
    view |> element("#sent-notes button") |> render_click()
    assert has_element?(view, "#sent-notes a[aria-label^='Open thread: ']")
    refute has_element?(view, "#sent-notes", "Read the notebook")
    refute has_element?(view, "#sent-notes", "Private notes")
    OnticWeb.DomainFocus.set(:all)
    assert eventually(fn -> has_element?(view, "#sent-notes button", "Private notes") end)
    view |> element("#sent-notes button") |> render_click()
    assert has_element?(view, "#sent-notes", "Read the notebook")
    OnticWeb.DomainFocus.set(:work)
    assert eventually(fn -> not has_element?(view, "#sent-notes", "Private notes") end)
    refute has_element?(view, "#sent-notes", "Private notes")
    refute has_element?(view, "#sent-notes", "Read the notebook")
    OnticWeb.DomainFocus.set(:personal)
    assert eventually(fn -> has_element?(view, "#sent-notes button", "Private notes") end)
    refute has_element?(view, "#sent-notes", "Read the notebook")
    view |> element("#sent-notes button") |> render_click()
    assert has_element?(view, "#sent-notes", "Read the notebook")

    Repo.delete!(delivery)
    OnticWeb.DomainFocus.set(:all)
    assert eventually(fn -> not has_element?(view, "#sent-notes", "Private notes") end)
    refute has_element?(view, "#entries", "Read the notebook")
    refute has_element?(view, "#entries", "Private notes")
  end

  @tag spec: "ontic.web.threads.req.agent_message_link"
  test "an open message closes when its recipient's thread moves to a work project", %{
    conn: conn,
    seeded: s
  } do
    %{agent: agent, project: home} = Ontic.RuntimeCase.env_pm!()

    {:ok, thread} =
      Ontic.Threads.create_standalone(%{agent: s.chief, title: "Private notes"}, by: :owner)

    sender =
      ToolsHelpers.session!(agent,
        status: :ended,
        end_reason: :finished,
        pointer: %{"id" => "personal-history"},
        project_id: home.id
      )

    recipient = ToolsHelpers.session!(s.chief, thread_id: thread.id)

    Repo.insert!(%Ontic.Runtime.Inbox.Row{
      sender_session_id: sender.id,
      session_id: recipient.id,
      by: :peer,
      via: "messages.send",
      message_id: "msg-moved",
      text: ""
    })

    FakeHarness.put_env(FakeHarness,
      history: [
        %{
          role: :assistant,
          message_id: "personal",
          text: "Sent",
          at: DateTime.to_iso8601(DateTime.utc_now()),
          tools: [
            %{
              call_id: "moved",
              name: "mcp__ontic__messages_send",
              input: %{"text" => "Read the notebook", "to" => recipient.id},
              output: Jason.encode!(%{message_id: "msg-moved"})
            }
          ]
        }
      ]
    )

    OnticWeb.DomainFocus.set(:personal)
    {:ok, view, _} = live(conn, ~p"/chat/#{agent.slug}")
    render_async(view, 5_000)
    view |> element("#sent-moved button", "Private notes") |> render_click()
    assert has_element?(view, "#sent-moved", "Read the notebook")

    # A change that touches none of its messages draws nothing again.
    ThreadCost.attach()
    send(view.pid, {:ledger_changed, %{tables: ["projects"]}})
    _ = :sys.get_state(view.pid)
    assert ThreadCost.take(view.pid).inserts == %{}

    {:ok, _} = Ontic.Threads.attach_project(thread, s.triage)
    assert eventually(fn -> not has_element?(view, "#sent-moved", "Private notes") end)
    refute has_element?(view, "#sent-moved", "Private notes")
    refute has_element?(view, "#sent-moved", "Read the notebook")
  end

  test "personal sessions keep their sends visible across personal projects", %{seeded: s} do
    %{agent: agent, project: home} = Ontic.RuntimeCase.env_pm!()

    {:ok, other} =
      Ontic.Projects.create(:owner, %{
        name: "Across project",
        slug: "across-project",
        domain: :personal
      })

    source = ToolsHelpers.session!(agent, project_id: home.id)
    target = ToolsHelpers.session!(s.chief, project_id: other.id)

    Repo.insert!(%Ontic.Runtime.Inbox.Row{
      sender_session_id: source.id,
      session_id: target.id,
      by: :peer,
      via: "messages.send",
      message_id: "msg-across",
      text: ""
    })

    assert [%{visible: true}] = Ontic.Messages.sent([source.id], ["msg-across"], [], :personal)
    assert [%{visible: false}] = Ontic.Messages.sent([source.id], ["msg-across"], [], :work)
  end
end
