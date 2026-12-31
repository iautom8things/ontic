defmodule OnticWeb.LinkedCouncilTest do
  # A council of a thread on another machine: its card, its room and one member's answer. annex
  # is this machine behind its own peer routes, so both ends are read together.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_council"

  import Ontic.ToolsHelpers, only: [session!: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FakeHarness, FleetStub, Repo, ToolsHelpers}
  alias Ontic.Sessions.Session
  alias OnticWeb.Peer.ThreadTabsController
  alias OnticWeb.ThreadLive.{Remote, RemoteCouncil, Thread}

  @base "/peer/v1/operator/threads/triage-pm"
  @path "/instances/annex/chat/triage-pm"
  @said "Retry **three** times, as triage-pm did."

  setup :register_and_log_in_owner

  setup do
    owner = self()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    FleetStub.use_stub!(thread_backoff: [20])
    s = ToolsHelpers.seed!()

    FakeHarness.put_env(FakeHarness,
      history: [%{role: :assistant, message_id: "m-1", text: @said, at: nil, tools: []}]
    )

    parent = session!(s.pm, %{status: :idle})
    cid = Ecto.UUID.generate()

    seat = fn position, attrs ->
      session!(
        Ontic.Agents.get("helper"),
        Map.merge(
          %{
            kind: :helper,
            parent_session_id: parent.id,
            project_id: parent.project_id,
            domain: parent.domain,
            council_id: cid,
            council_topic: "the retry plan",
            council_position: position
          },
          attrs
        )
      )
    end

    answered =
      seat.(1, %{
        council_role: "Judge",
        council_outcome: :answered,
        status: :ended,
        pointer: %{"id" => "x"}
      })

    failed = seat.(2, %{council_outcome: :ended, status: :ended, end_reason: :crashed})
    %{cid: cid, answered: answered, failed: failed, seat: seat, domain: parent.domain}
  end

  defp card(c, only \\ nil) do
    entry = %{
      id: "council-" <> c.cid,
      type: :council,
      council_id: c.cid,
      call_id: "c-1",
      at: DateTime.utc_now()
    }

    RemoteCouncil.cards(Thread.load("triage-pm"), [entry], only)
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # annex with this machine's own Triage PM. `change` answers a read in its place.
  defp annex!(entries, change \\ fn _path -> nil end) do
    test = self()
    thread = Remote.thread_json(Thread.load("triage-pm"), nil)
    page = %{"thread" => thread, "entries" => entries, "cursor" => nil, "status" => "idle"}

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      path = String.replace_prefix(conn.request_path, @base, "")

      cond do
        path == "/artifacts" ->
          Req.Test.json(conn, %{"rows" => []})

        path == "/stream" ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        status = change.(path) ->
          Plug.Conn.send_resp(conn, status, "")

        true ->
          send(test, {:read, path})
          ask(conn, String.split(path, "/", trim: true))
      end
    end)
  end

  defp ask(conn, path) do
    {action, params} =
      case path do
        ["councils", id] -> {:council, %{"id" => id}}
        ["councils", id, "answers", m] -> {:council_answer, %{"id" => id, "member" => m}}
      end

    params = Map.put(params, "slug", "triage-pm")

    %{conn | params: params}
    |> Plug.Conn.assign(:peer_domains, [:work, :personal])
    |> ThreadTabsController.call(action)
  end

  @tag spec: "ontic.access.req.shared_project"
  test "a member whose thread the link does not open has no way there", c do
    [card] = card(c)
    annex!([RemoteCouncil.opened_json(card)], fn _path -> nil end)
    {:ok, view, _html} = live(c.conn, @path)

    assert [%{members: members}] = [
             RemoteCouncil.decode(RemoteCouncil.opened_json(card), "annex")
           ]

    assert Enum.map(members, & &1.opens?) == [false, false]
    assert [%{members: [%{opens?: true} | _]}] = [RemoteCouncil.decode(card, "annex")]
    assert render_async(view) =~ "the retry plan"
  end

  @tag spec: "ontic.web.threads.req.entity_links"
  test "the names in its answers open what they name", c do
    other =
      c.seat.(3, %{council_outcome: :answered, status: :ended, pointer: %{"id" => "y"}})

    annex!(card(c))
    {:ok, view, _html} = live(c.conn, @path <> "?council=" <> c.cid)
    render_async(view)
    render_async(view)

    for member <- [c.answered, other] do
      agent = "#pane-#{member.id} a[data-entity=agent][href='/instances/annex/agents/triage-pm']"
      assert has_element?(view, agent)
    end
  end

  test "its card stands in the thread and opens its room and each answer in place", c do
    annex!(card(c))
    {:ok, view, _html} = live(c.conn, @path)

    assert has_element?(view, "#council-#{c.cid}", "Council on the retry plan")
    assert has_element?(view, "#council-#{c.cid}", "1 of 2 answered")
    assert has_element?(view, "#seat-#{c.failed.id}-failure", "before it answered")
    # The Operator of this machine knows nothing of a member there.
    refute has_element?(view, "#seat-#{c.failed.id}-failure button")
    refute_received {:read, "/councils" <> _}

    view |> element("#council-#{c.cid} h3 a") |> render_click()
    assert_patch(view, @path <> "?council=" <> c.cid)
    render_async(view)
    render_async(view)
    assert has_element?(view, "#council-room #pane-#{c.answered.id} strong", "three")
    assert has_element?(view, "#council-room #pane-#{c.failed.id}", "before it answered")

    assert has_element?(
             view,
             "#pane-#{c.answered.id} a[href='/instances/annex/chat/#{c.answered.id}']"
           )

    view |> element("#seat-#{c.answered.id}") |> render_click()
    assert_patch(view)
    refute has_element?(view, "#council-room")
    assert has_element?(view, "#council-drawer strong", "three")
    assert has_element?(view, "#seat-#{c.answered.id}[aria-current=true]")

    render_hook(view, "council_member", %{"member" => c.failed.id})
    assert has_element?(view, "#council-drawer", "before it answered")
    refute has_element?(view, "#seat-#{c.answered.id}[aria-current=true]")

    view |> element("#council-drawer-close") |> render_click()
    assert_patch(view, @path)
    refute has_element?(view, "#council-drawer, #seat-#{c.failed.id}[aria-current=true]")

    # Each answer was read once.
    answer = "/councils/#{c.cid}/answers/#{c.answered.id}"
    assert_received {:read, ^answer}
    refute_received {:read, ^answer}
  end

  test "a link to the room opens it, and what does not come says so with Retry", c do
    {:ok, down} = Agent.start_link(fn -> 503 end)
    annex!([], fn _path -> Agent.get(down, & &1) end)
    {:ok, view, _html} = live(c.conn, @path <> "?council=" <> c.cid)
    render_async(view)
    assert has_element?(view, "#council-failure", "annex")

    Agent.update(down, fn _ -> nil end)
    view |> element("#council-failure button", "Retry") |> render_click()
    render_async(view)
    assert has_element?(view, "#council-room #pane-#{c.answered.id}")

    # One that is not there, and an id that is none.
    render_patch(view, @path <> "?council=" <> Ecto.UUID.generate())
    render_async(view)
    assert has_element?(view, "#council-failure", "This council is not in the thread any more")
    render_patch(view, @path <> "?council=x")
    refute has_element?(view, "#council-room")
  end

  test "a member at work shows what it does, and its answer once it is there", c do
    running = c.seat.(3, %{council_outcome: :running, status: :running})
    thread = Thread.load("triage-pm")

    annex!(card(c))
    {:ok, view, _html} = live(c.conn, @path <> "?council=" <> c.cid)
    render_async(view)
    assert has_element?(view, "#pane-body-#{running.id}[data-live]")

    # No session of it lives here, so only what the page draws of one is tried.
    json = RemoteCouncil.json(thread, c.cid, nil)

    pane = %{
      incomplete?: false,
      earlier: 2,
      steps: ["Read retry.ex"],
      draft: "Three",
      text: "Writing",
      acting?: false,
      waiting?: false
    }

    sent = json |> Map.put("panes", %{running.id => pane}) |> Jason.encode!() |> Jason.decode!()
    assert RemoteCouncil.panes(sent) == %{running.id => pane}

    Repo.update!(
      Ecto.Changeset.change(Repo.get!(Session, running.id),
        council_outcome: :answered,
        status: :ended,
        pointer: %{"id" => "y"}
      )
    )

    # The page reads again while a member works.
    %{remote: %{key: key}} = :sys.get_state(view.pid).socket.assigns
    send(view.pid, {:remote_council, key, c.cid})
    render_async(view)
    render_async(view)
    assert has_element?(view, "#pane-#{running.id} strong", "three")
  end

  test "a link for one domain hears of no member of the other one, nor of their council", c do
    other = if c.domain == :work, do: :personal, else: :work
    thread = Thread.load("triage-pm")

    assert [%{"members" => [_, _]}] = card(c, c.domain)
    assert [] = card(c, other)
    assert %{"topic" => "the retry plan"} = RemoteCouncil.json(thread, c.cid, c.domain)
    assert nil == RemoteCouncil.json(thread, c.cid, other)
    assert {:ok, _} = RemoteCouncil.answer_json(thread, c.cid, c.answered.id, c.domain, c.domain)
    assert nil == RemoteCouncil.answer_json(thread, c.cid, c.answered.id, other, other)
    # Nor is there an answer of a session that sits on no council of the thread.
    stranger = session!(Ontic.Agents.get("helper"), %{status: :ended})
    assert nil == RemoteCouncil.answer_json(thread, c.cid, stranger.id, nil, :all)
  end

  test "a long answer is cut and says so", c do
    FakeHarness.put_env(FakeHarness,
      history: [
        %{
          role: :assistant,
          message_id: "m-1",
          text: String.duplicate("é ", 150_000),
          at: nil,
          tools: []
        }
      ]
    )

    thread = Thread.load("triage-pm")

    assert {:ok, %{"answer" => json}} =
             RemoteCouncil.answer_json(thread, c.cid, c.answered.id, nil, :all)

    assert String.valid?(json["text"]) and byte_size(json["text"]) < 270_000
    assert json["text"] =~ "Cut here. The whole answer is in its own thread."
  end
end
