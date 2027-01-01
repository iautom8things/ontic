defmodule OnticWeb.EntityLinksTest do
  # Links in a thread's prose (ENTITY_LINKS1) on the fake harness: a project,
  # an agent, a thread and an ended session an agent names open their pages
  # inside Ontic, an unknown id keeps its copy reference, and a right click
  # on a link adds Open and the link's copy actions to the message menu.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]

  alias Ontic.{FakeHarness, Holds, PrWatcher, Repo, Runtime, Spaces, Threads}
  alias Ontic.PrWatcher.Watch
  alias OnticWeb.Entities

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    {:ok, thread} = Threads.create(seeded.triage, %{title: "Release notes"}, by: :owner)

    ended =
      Ontic.ToolsHelpers.session!(seeded.chief, %{
        status: :ended,
        end_reason: :finished,
        ended_at: DateTime.utc_now()
      })

    %{s: seeded, thread: thread, ended: ended}
  end

  @tag spec: "ontic.web.threads.req.entity_links"
  test "an agent named in prose is hidden only under a space its project is not in", %{s: s} do
    on_exit(&Spaces.forget_for_test/0)
    {:ok, inside} = Spaces.create(:work, "Harbor")
    {:ok, outside} = Spaces.create(:work, "Quarry")
    {:ok, _} = Spaces.move_project(s.triage.id, inside.id)
    links = Entities.resolve(Entities.load(), [{:chat, "triage-pm"}])

    for kind <- [:agent, :chat] do
      assert %{name: _} = Entities.lookup(links, kind, "triage-pm", {:space, inside.slug})
      assert Entities.lookup(links, kind, "triage-pm", {:space, outside.slug}) == :hidden
    end
  end

  @unknown "0f3a1db6-709b-4f83-aa7f-74ab55f29c21"

  defp replied(conn, s, text) do
    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    {:ok, view, _html} = live(conn, "/chat/triage-pm")

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             2_000
           )

    replay = Path.join(Ontic.TestTmp.dir!("entity-links"), "events.jsonl")

    events = [
      %{event: "text_delta", message_id: "links", text: text},
      %{event: "message_done", message_id: "links"}
    ]

    File.write!(replay, Enum.map_join(events, "", &(Jason.encode!(&1) <> "\n")))

    view
    |> element("#composer")
    |> render_hook("send", %{
      "text" => "!replay " <> replay,
      "message_id" => "m-links-#{System.unique_integer([:positive])}"
    })

    await_event(id, {:turn_done, _})

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns.runs |> Map.keys() |> Enum.any?() end,
             2_000
           )

    [run | _] = view.pid |> :sys.get_state() |> then(& &1.socket.assigns.runs) |> Map.keys()
    {view, run}
  end

  defp text(thread, ended),
    do:
      "Check **triage** with triage-pm. See #{thread.id}, then " <>
        "[the chief's run](/sessions/#{ended.id}). Not ours: #{@unknown}."

  defp open_menu(view, params) do
    view
    |> element("#dock-band")
    |> render_hook("msg_ctx_open", Map.merge(%{"x" => 240, "y" => 360}, params))
  end

  @tag spec: "ontic.web.threads.req.entity_links"
  test "domain focus hides cross-domain sessions, helpers, prose links, and drawer references", %{
    conn: conn,
    s: s,
    thread: thread
  } do
    work_on_personal =
      Ontic.ToolsHelpers.session!(s.pm, %{
        kind: :helper,
        domain: :personal,
        project_id: s.triage.id
      })

    links =
      Entities.resolve(Entities.load(), [
        {:session, work_on_personal.id},
        {:uuid, work_on_personal.id}
      ])

    assert :hidden = Entities.lookup(links, :session, work_on_personal.id, :personal)
    assert %{kind: :session} = Entities.lookup(links, :session, work_on_personal.id, :work)

    helper =
      Ontic.ToolsHelpers.session!(s.chief, %{
        kind: :helper,
        title: "Private notes",
        domain: :personal,
        project_id: nil
      })

    links = Entities.resolve_text(Entities.load(), thread.id <> " " <> helper.id)
    assert :hidden = Entities.lookup(links, :uuid, thread.id, :personal)
    assert :hidden = Entities.lookup(links, :project, s.triage.slug, :personal)
    assert :hidden = Entities.lookup(links, :uuid, helper.id, :work)
    assert :unknown = Entities.lookup(links, :uuid, @unknown, :work)

    {view, _} =
      replied(
        conn,
        s,
        "See `#{helper.id}`.\n\n## Evidence\n- #{helper.id} - Confidential summary\n- 96dfa23"
      )

    view |> element("[data-activity-row]") |> render_click()
    href = "a[href='/chat/#{helper.id}']"
    assert has_element?(view, "#entries #{href}", "Private notes")
    assert has_element?(view, "#evidence-refs #{href}", "Private notes")
    assert has_element?(view, "#evidence-refs", "Confidential summary")
    OnticWeb.DomainFocus.set(:work)

    assert eventually(
             fn ->
               not has_element?(view, "#entries #{href}") and
                 not has_element?(view, "#evidence-refs #{href}")
             end,
             2000
           )

    assert has_element?(view, "#copy-details [data-copy='96dfa23']")
    refute has_element?(view, "#evidence-refs", "Confidential summary")
    refute has_element?(view, "#evidence-refs", helper.id)
    refute has_element?(view, "[data-copy*='#{helper.id}'], [aria-label*='#{helper.id}']")
    open_menu(view, %{"kind" => "run", "id" => nil, "entity" => "/chat/#{helper.id}"})
    refute has_element?(view, "#msg-ctx-entity-open")
    OnticWeb.DomainFocus.set(:all)

    assert eventually(
             fn ->
               has_element?(view, "#entries #{href}") and
                 has_element?(view, "#evidence-refs #{href}")
             end,
             2000
           )
  end

  @tag spec: ["ontic.web.threads.req.entity_links", "ontic.web.threads.req.message_menu"]
  test "reply entity links open in Ontic and right-clicking groups Open and copy actions", %{
    conn: conn,
    s: s,
    thread: thread,
    ended: ended
  } do
    refute Map.has_key?(Entities.load().vocab, "plain")

    {view, run} = replied(conn, s, text(thread, ended))

    project = "a[data-entity=project][href='/projects/triage'][data-phx-link=redirect]"
    agent = "a[data-entity=agent][href='/agents/triage-pm'][data-phx-link=redirect]"
    chip = "a.o-chip[data-entity=thread][href='/chat/#{thread.id}'][data-phx-link=redirect]"
    session = "a.o-chip[data-entity=session][href='/sessions/#{ended.id}']"

    assert has_element?(view, project <> " span", s.triage.name)
    assert has_element?(view, agent <> " span:last-child", s.pm.name)
    assert has_element?(view, agent <> " [data-mark]")
    assert has_element?(view, chip, "Release notes")
    assert has_element?(view, session, "Chief of staff")
    assert has_element?(view, session <> " .md-entity-meta", "ended")
    refute has_element?(view, "#entries a[data-entity][target]")
    assert has_element?(view, "#entries .md-ref", "0f3a…9c21")

    open_menu(view, %{"kind" => "run", "id" => run, "entity" => "/chat/#{thread.id}"})

    ids =
      view
      |> element("#msg-ctx-menu")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[role=menuitem]")
      |> LazyHTML.attribute("id")

    assert Enum.take(ids, 2) == ~w(msg-ctx-entity-open msg-ctx-quote)

    assert Enum.drop_while(ids, &(&1 != "msg-ctx-entity-link")) ==
             ~w(msg-ctx-entity-link msg-ctx-entity-id msg-ctx-copy msg-ctx-reference msg-ctx-menu-annotate msg-ctx-menu-part)

    assert has_element?(view, "#msg-ctx-entity-open", "Open Release notes")
    assert has_element?(view, "#msg-ctx-entity-id[data-copy-menu='#{thread.id}']")

    assert has_element?(
             view,
             "#msg-ctx-entity-link[data-copy-here][data-copy-menu='/chat/#{thread.id}']"
           )

    open_menu(view, %{"kind" => "run", "id" => run, "entity" => "/projects/triage"})
    assert has_element?(view, "#msg-ctx-entity-open", "Open " <> s.triage.name)
    refute has_element?(view, "#msg-ctx-entity-id")

    open_menu(view, %{"kind" => "run", "id" => run, "entity" => "/projects/nope"})
    refute has_element?(view, "#msg-ctx-entity-open")
    assert has_element?(view, "#msg-ctx-quote")

    open_menu(view, %{"kind" => "run", "id" => nil, "entity" => "/sessions/#{ended.id}"})
    assert has_element?(view, "#msg-ctx-entity-id[data-copy-menu='#{ended.id}']")
    refute has_element?(view, "#msg-ctx-quote")

    assert {:error, {:live_redirect, %{to: "/projects/triage"}}} =
             view |> element("#entries " <> project) |> render_click()
  end

  defp followed!(number, title, fields) do
    Repo.insert!(
      struct!(
        %Watch{
          repo_slug: "northwind/api",
          pr_number: number,
          domain: :work,
          target_kind: :agent,
          target_ref: "triage-pm",
          status: :active,
          details: %{"title" => title},
          last_succeeded_at: DateTime.utc_now(),
          expires_at: DateTime.add(DateTime.utc_now(), 7, :day)
        },
        fields
      )
    )
  end

  defp pulls(view) do
    for a <-
          view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("#entries a[data-entity=pull]"),
        do:
          {LazyHTML.text(LazyHTML.query(a, ".md-entity-title")),
           String.trim(LazyHTML.text(LazyHTML.query(a, ".md-entity-meta")))}
  end

  @tag spec: "ontic.web.threads.req.pull_links"
  test "a pull request that this machine follows opens on the PRs page and says its state", %{
    conn: conn,
    s: s
  } do
    {:ok, _} = Ontic.Projects.update(:owner, s.triage, %{repo_key: "northwind/api"})
    fix = followed!(412, "Pay a refund once", checks_state: :pending)

    lock =
      followed!(398, "Lock the refund row " <> String.duplicate("and wait ", 9), status: :merged)

    {view, _run} =
      replied(
        conn,
        s,
        "Ready: [the refund fix](https://github.com/northwind/api/pull/412). #398 goes first, " <>
          "then #412 and #77. Not ours: https://github.com/northwind/web/pull/9 and " <>
          "[a review](https://github.com/northwind/api/pull/412/files)."
      )

    assert pulls(view) == [
             {"the refund fix", "#412, checks running"},
             {"Lock the refund row and wait and wait and wait and wait and…", "#398, merged"},
             {"#412", ""}
           ]

    assert has_element?(view, "#entries a[href='/prs?item=#{fix.id}'][data-phx-link=redirect]")
    assert has_element?(view, "#entries a[href*='state=ended'][href*='#{lock.id}']")
    assert view |> element("#entries .md-prose") |> render() =~ "and #77. Not ours"

    for url <- ~w(northwind/web/pull/9 northwind/api/pull/412/files),
        do:
          assert(
            has_element?(view, "#entries a[href='https://github.com/#{url}'][target=_blank]")
          )

    Repo.update!(Ecto.Changeset.change(fix, status: :merged))
    Phoenix.PubSub.broadcast(Ontic.PubSub, PrWatcher.topic(), {:pr_watch, {:agent, "someone"}})
    assert eventually(fn -> {"the refund fix", "#412, merged"} in pulls(view) end, 2_000)

    # Another domain's page says nothing of it: the link leads where the agent's did.
    OnticWeb.DomainFocus.set(:personal)
    assert eventually(fn -> pulls(view) == [] end, 2_000)
    refute view |> element("#entries .md-prose") |> render() =~ "Lock the refund row"
    assert has_element?(view, "#entries a[href='https://github.com/northwind/api/pull/412']")
  end

  @tag spec: "ontic.web.threads.req.card_links"
  test "a decision card says its title and the answer, and opens on Home", %{conn: conn, s: s} do
    session = Ontic.ToolsHelpers.session!(s.pm, %{status: :idle})
    row = %{agent_id: s.pm.id, session_id: session.id, project_id: s.triage.id, turn: 1}

    {:ok, card} =
      Holds.open_decision_ask(row, %{
        topic: "Refund amount",
        question: "Pay it back in full?",
        options: [%{"label" => "In full"}, %{"label" => "Half"}]
      })

    {view, _run} = replied(conn, s, "It waits on #{card.ref}, not on h-999999. See #{card.ref}.")

    cards = fn ->
      for a <-
            view
            |> render()
            |> LazyHTML.from_fragment()
            |> LazyHTML.query("#entries a[data-entity=card]"),
          do:
            {LazyHTML.text(LazyHTML.query(a, ".md-entity-title")),
             String.trim(LazyHTML.text(LazyHTML.query(a, ".md-entity-meta")))}
    end

    assert cards.() == [{"Refund amount", "#{card.ref}, waits for you"}, {card.ref, ""}]
    assert has_element?(view, "#entries a[href='/?item=#{card.ref}'][data-phx-link=redirect]")
    assert view |> element("#entries .md-prose") |> render() =~ "not on h-999999"

    {:ok, _hold} = Holds.answer_decision(card.id, "Half")
    # What a committed change sends. The sandbox commits none.
    send(view.pid, {:ledger_changed, %{change_id: Ecto.UUID.generate(), tables: ["holds"]}})
    assert eventually(fn -> {"Refund amount", "#{card.ref}, Half"} in cards.() end, 2_000)

    # A page of the other domain says nothing of it.
    OnticWeb.DomainFocus.set(:personal)
    assert eventually(fn -> cards.() == [] end, 2_000)
    refute view |> element("#entries .md-prose") |> render() =~ "Refund amount"
  end
end
