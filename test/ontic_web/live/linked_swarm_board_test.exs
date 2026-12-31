defmodule OnticWeb.LinkedSwarmBoardTest do
  # The board of a swarm that a thread on another machine coordinates. annex is this machine
  # behind its own peer routes, so both ends are read together.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_swarm_board"

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FakeHarness, FleetStub, Repo, ToolsHelpers}
  alias Ontic.Swarms.{Member, Post, Swarm}
  alias Ontic.Workers.Worker
  alias OnticWeb.Peer.ThreadTabsController
  alias OnticWeb.ThreadLive.{Remote, RemoteSwarm, Thread}

  @base "/peer/v1/operator/threads/triage-pm"
  @path "/instances/annex/chat/triage-pm"
  @diff "Look:\n```diff\n--- a/lib/rates.ex\n+++ b/lib/rates.ex\n@@ -1 +1 @@\n-old\n+new\n```"

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    FleetStub.use_stub!(thread_backoff: [20])
    s = ToolsHelpers.seed!()
    swarm = Repo.insert!(%Swarm{goal: "prices in francs", domain: :work})
    lead = %{handle: "lead", role: :coordinator, target_type: :agent, target_id: s.pm.id}
    Repo.insert!(struct(Member, Map.put(lead, :swarm_id, swarm.id)))
    c = %{s: s, swarm: swarm}
    Map.merge(c, %{rates: member!(c, "rates", :running), review: member!(c, "review", :idle)})
  end

  defp member!(%{s: s, swarm: swarm}, handle, status) do
    ref = "pay-#{System.unique_integer([:positive])}-#{handle}"
    fields = %{kind: :worker, ticket_ref: ref, project_id: s.triage.id, status: status}
    session = ToolsHelpers.session!(Agents.get("worker"), fields)

    {:ok, _change} =
      Ontic.Ledger.transact(:owner, "Add a member's worker", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           board: "/tmp/b",
           repo: "/tmp/b",
           title: "Work of " <> handle,
           project_id: s.triage.id,
           status: :started,
           session_id: session.id,
           session_ids: [session.id]
         })}
      end)

    Repo.insert!(%Member{
      swarm_id: swarm.id,
      handle: handle,
      role: :author,
      target_type: :worker,
      target_id: ref
    })
  end

  defp post!(c, n, text, by \\ :member) do
    author = if by == :member, do: c.rates.id
    Repo.insert!(%Post{swarm_id: c.swarm.id, n: n, by: by, member_id: author, text: text})
  end

  defp line(c) do
    %{
      "id" => "swarm-" <> c.swarm.id,
      "type" => "system",
      "text" => "Started a swarm of 2 agents on prices in francs",
      "at" => DateTime.utc_now(),
      "swarm" => RemoteSwarm.json(c.swarm.id, nil)
    }
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # annex with this machine's own Triage PM. The agent holds what answers in the board's place.
  defp annex!(c, takes \\ nil, snapshot \\ FleetStub.snapshot()) do
    test = self()
    {:ok, answer} = Agent.start_link(fn -> nil end)
    thread = Remote.thread_json(Thread.load("triage-pm"), nil)
    thread = if takes, do: Map.put(thread, "takes", takes), else: thread
    page = %{"thread" => thread, "entries" => [line(c)], "cursor" => nil, "status" => "idle"}

    FleetStub.online!("annex", snapshot, fn conn ->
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

        instead = Agent.get(answer, & &1) ->
          instead.(conn)

        true ->
          send(test, {:read, path})
          ask(conn, String.split(path, "/", trim: true))
      end
    end)

    answer
  end

  defp ask(conn, ["swarms", id | what]) do
    action = %{[] => :swarm, ["found"] => :swarm_found, ["lines"] => :swarm_lines}[what]
    conn = Plug.Conn.fetch_query_params(conn)

    %{conn | params: Map.merge(conn.query_params, %{"slug" => "triage-pm", "id" => id})}
    |> Plug.Conn.assign(:peer_domains, [:work, :personal])
    |> ThreadTabsController.call(action)
  end

  defp shown?(view, selector, text \\ nil),
    do: assert(eventually(fn -> has_element?(view, selector, text) end, 5_000), selector)

  test "it opens from the card and shows what the thread's own page shows", c do
    for n <- 1..52, do: post!(c, n, "Post number #{n}.")
    post!(c, 53, @diff)
    post!(c, 54, "All of you: by Friday.", :owner)
    annex!(c)

    {:ok, here, _html} = live(c.conn, "/chat/triage-pm?swarm=" <> c.swarm.id)
    {:ok, there, _html} = live(c.conn, @path)
    shown?(there, "#swarm-#{c.swarm.id}-open")
    # Nothing is asked before the board is open.
    refute_received {:read, "/swarms" <> _}

    there |> element("#swarm-#{c.swarm.id}-open") |> render_click()
    assert_patch(there, @path <> "?swarm=" <> c.swarm.id)
    shown?(there, "#swarm-post-54", "by Friday")

    same = fn ->
      for view <- [here, there] do
        assert has_element?(view, "#swarm-title", "Swarm on prices in francs")
        assert has_element?(view, "#swarm-post-54", "You")
        assert has_element?(view, "#swarm-post-53", "@rates")
        assert has_element?(view, "#swarm-post-53", "lib/rates.ex")
        assert has_element?(view, "#swarm-post-5", "Post number 5.")
      end
    end

    same.()
    for view <- [here, there], do: refute(has_element?(view, "#swarm-post-4"))
    for view <- [here, there], do: view |> element("#swarm-earlier") |> render_click()
    shown?(there, "#swarm-post-1", "Post number 1.")
    same.()
    for view <- [here, there], do: refute(has_element?(view, "#swarm-earlier"))

    for view <- [here, there], do: render_click(view, "swarm_tab", %{"tab" => "members"})

    for view <- [here, there] do
      assert has_element?(view, "#swarm-member-rates", "Work of rates")
      assert has_element?(view, "#swarm-member-rates", "Working")
      assert has_element?(view, "#swarm-member-review", "Idle")
    end

    ref = c.rates.target_id
    assert has_element?(here, "#swarm-member-rates a[href='/chat/#{ref}']")
    assert has_element?(there, "#swarm-member-rates a[href='/instances/annex/chat/#{ref}']")
    # Its snapshot does not hold the worker, so there is nothing to peek at.
    refute has_element?(there, "#swarm-peek-rates")
  end

  test "a member has Peek when that machine lists its worker and can answer", c do
    away = %{
      handle: "far",
      role: :author,
      target_type: :worker,
      target_id: "far-1",
      peer: "attic"
    }

    Repo.insert!(struct(Member, Map.put(away, :swarm_id, c.swarm.id)))
    answer = annex!(c, nil, listing([c.rates.target_id, "far-1"], true))
    {:ok, view, _html} = live(c.conn, @path <> "?swarm=" <> c.swarm.id <> "&part=members")
    shown?(view, "#swarm-peek-rates")
    # One that its snapshot does not hold, and one on a third machine.
    refute has_element?(view, "#swarm-peek-review")
    refute has_element?(view, "#swarm-peek-far")

    told = %{"calls" => [], "prose" => "Four rates are in.", "live" => false}
    Agent.update(answer, fn _ -> &Req.Test.json(&1, told) end)
    view |> element("#swarm-peek-rates") |> render_click()
    shown?(view, "#worker-peek-drawer", "Four rates are in.")
  end

  test "a member has no Peek when that machine cannot answer one yet", c do
    annex!(c, nil, listing([c.rates.target_id], false))
    {:ok, view, _html} = live(c.conn, @path <> "?swarm=" <> c.swarm.id <> "&part=members")
    shown?(view, "#swarm-member-rates")
    refute has_element?(view, "#swarm-peek-rates")
  end

  defp listing(refs, able) do
    workers =
      for ref <- refs do
        %{
          "ref" => ref,
          "title" => "Work of rates",
          "state" => "working",
          "domain" => "work",
          "harness" => "claude",
          "at" => "2026-12-30T09:00:00Z"
        }
      end

    more = %{"workers" => workers, "capabilities" => %{"worker_peek" => able}}
    Map.merge(FleetStub.snapshot(), more)
  end

  test "new posts come while it is open, and nothing is asked once it is closed", c do
    post!(c, 1, "At six.")
    annex!(c)
    {:ok, view, _html} = live(c.conn, @path <> "?swarm=" <> c.swarm.id)
    shown?(view, "#swarm-post-1", "At six.")
    post!(c, 2, "At seven.")
    send(view.pid, {:remote_board, Ontic.Fleet.Remote.key("annex", "triage-pm"), c.swarm.id})
    shown?(view, "#swarm-post-2", "At seven.")
    assert has_element?(view, "#swarm-post-1")
    # Writing and stopping stay on that machine.
    refute has_element?(view, "#swarm-foot")
    refute has_element?(view, "#swarm-input")

    render_patch(view, @path)
    refute has_element?(view, "#swarm-room")
    flush()
    send(view.pid, {:remote_board, Ontic.Fleet.Remote.key("annex", "triage-pm"), c.swarm.id})
    render(view)
    refute_received {:read, "/swarms" <> _}
  end

  defp flush do
    receive do
      {:read, _path} -> flush()
    after
      0 -> :ok
    end
  end

  test "away keeps the board with a line, and a refusal leaves nothing of it", c do
    post!(c, 1, "At six.")
    answer = annex!(c)
    again = {:remote_board, Ontic.Fleet.Remote.key("annex", "triage-pm"), c.swarm.id}

    for {status, words} <- [
          {404, "is gone, or annex does not share it"},
          {403, "outside"},
          {401, "key"}
        ] do
      Agent.update(answer, fn _ -> nil end)
      {:ok, view, _html} = live(c.conn, @path <> "?swarm=" <> c.swarm.id)
      shown?(view, "#swarm-post-1", "At six.")

      Agent.update(answer, fn _ -> &Req.Test.transport_error(&1, :timeout) end)
      send(view.pid, again)
      shown?(view, "#swarm-failure", "annex did not answer")
      assert has_element?(view, "#swarm-post-1", "At six.")

      no = %{
        404 => "The thread has no such swarm.",
        403 => "This is outside.",
        401 => "No such key."
      }

      Agent.update(answer, fn _ ->
        &(&1 |> Plug.Conn.put_status(status) |> Req.Test.json(%{error: no[status]}))
      end)

      view |> element("#swarm-failure button") |> render_click()
      shown?(view, "#swarm-failure", words)
      refute has_element?(view, "#swarm-post-1")
      refute has_element?(view, "#swarm-title")
    end
  end

  test "an older Ontic there has a card without a link, and the address says why", c do
    annex!(c, ["files", "activity"])
    {:ok, view, _html} = live(c.conn, @path)
    shown?(view, "#swarm-" <> c.swarm.id, "Swarm on prices in francs")
    refute has_element?(view, "#swarm-#{c.swarm.id}-open")
    render_patch(view, @path <> "?swarm=" <> c.swarm.id)
    shown?(view, "#swarm-failure", "annex runs an older Ontic")
    refute_received {:read, "/swarms" <> _}
  end

  test "only the thread that coordinates it has it, and a link for the other domain hears nothing",
       c do
    post!(c, 1, "At six.")
    thread = Thread.load("triage-pm")
    id = c.swarm.id
    assert %{"posts" => [%{"text" => "At six."}]} = RemoteSwarm.board_json(thread, id, %{}, :work)

    for read <- [
          &RemoteSwarm.board_json(&1, id, %{}, &2),
          &RemoteSwarm.found_json(&1, id, &2),
          &RemoteSwarm.lines_json(&1, id, %{"by" => "rates", "path" => "a.ex"}, &2)
        ] do
      assert read.(thread, :personal) == nil
      assert read.(Thread.load("chief-of-staff"), nil) == nil
    end

    assert RemoteSwarm.board_json(thread, "no id", %{}, nil) == nil
  end

  test "over a link for one domain a member of the other has its handle alone, and nothing it wrote",
       c do
    {:ok, garden} =
      Ontic.Projects.create(:owner, %{name: "Garden #{c.rates.target_id}", domain: :personal})

    ref = c.review.target_id
    set = &(&1 |> Ecto.Changeset.change(project_id: garden.id) |> Repo.update())

    {:ok, _change} =
      Ontic.Ledger.transact(:owner, "Move it", fn _ ->
        set.(Repo.get_by!(Worker, ticket_ref: ref))
      end)

    away = %{
      handle: "far",
      role: :author,
      target_type: :worker,
      target_id: "far-1",
      peer: "attic"
    }

    Repo.insert!(struct(Member, Map.put(away, :swarm_id, c.swarm.id)))

    post!(c, 1, "At six.")

    image = %{
      "kind" => "image",
      "id" => "work-secret.png",
      "mime" => "image/png",
      "name" => "Plan"
    }

    hidden = %{
      swarm_id: c.swarm.id,
      by: :member,
      member_id: c.review.id,
      shows: %{"items" => [image]}
    }

    Repo.insert!(struct(Post, Map.merge(hidden, %{n: 2, text: "The roses are in."})))

    thread = Thread.load("triage-pm")
    both = RemoteSwarm.board_json(thread, c.swarm.id, %{}, nil)
    assert Enum.map(both["posts"], & &1["n"]) == [1, 2]

    assert %{"first" => 1, "last" => 2} =
             work = RemoteSwarm.board_json(thread, c.swarm.id, %{}, :work)

    assert Enum.map(work["posts"], & &1["n"]) == [1]
    assert work["newest"] == nil

    by = Map.new(work["members"], &{&1["handle"], &1})
    assert by["rates"]["title"] == "Work of rates"

    for handle <- ["review", "far"],
        do:
          assert(for({key, value} <- by[handle], value != nil, do: key) == ["handle", "presence"])

    shown = work |> Jason.encode!() |> Jason.decode!() |> RemoteSwarm.decode("annex")

    assert %{title: "Another agent", path: nil} =
             Enum.find(shown.members, &(&1.handle == "review"))

    told = Jason.encode!([work, RemoteSwarm.found_json(thread, c.swarm.id, :work)])

    for word <- [ref, "Work of review", "roses", "work-secret", "far-1", "attic", "Garden"],
        do: refute(told =~ word)

    lines = %{"by" => "review", "path" => "a.ex"}
    assert RemoteSwarm.lines_json(thread, c.swarm.id, lines, :work) == nil
  end

  test "a post that stays there does not make the board read as cut off", c do
    post!(c, 1, "At six.")
    answer = annex!(c)
    {:ok, view, _html} = live(c.conn, @path <> "?swarm=" <> c.swarm.id)
    shown?(view, "#swarm-post-1", "At six.")
    news = [%{"n" => 4, "handle" => "rates", "text" => "At nine.", "at" => DateTime.utc_now()}]

    board =
      Map.merge(RemoteSwarm.json(c.swarm.id, nil), %{"posts" => news, "first" => 2, "last" => 4})

    Agent.update(answer, fn _ -> &Req.Test.json(&1, board) end)
    send(view.pid, {:remote_board, Ontic.Fleet.Remote.key("annex", "triage-pm"), c.swarm.id})
    shown?(view, "#swarm-post-4", "At nine.")
    assert has_element?(view, "#swarm-post-1", "At six.")
    refute has_element?(view, "#swarm-earlier")
  end

  test "Artifacts reads a member's files there, and a file opens with its lines", c do
    found = %{
      "changes" => [
        %{
          "handle" => "rates",
          "branch" => "pay/rates",
          "files" => [
            %{"path" => "lib/rates.ex", "status" => "modified", "added" => 1, "deleted" => 0}
          ]
        }
      ],
      "failed" => [%{"handle" => "review", "why" => "slow"}],
      "images" => [%{"handle" => "rates", "made" => [%{"key" => "n-abc", "name" => "Chart"}]}]
    }

    answer = annex!(c)
    {:ok, view, _html} = live(c.conn, @path <> "?swarm=" <> c.swarm.id)
    shown?(view, "#swarm-empty", "No posts yet.")
    refute has_element?(view, "#swarm-empty", "ended")

    Agent.update(answer, fn _ ->
      fn conn ->
        case conn.request_path |> String.split("/") |> List.last() do
          "found" -> Req.Test.json(conn, found)
          "lines" -> Req.Test.json(conn, %{"lines" => [["add", nil, 1, "rate = 2"]], "cut" => 0})
          _board -> Req.Test.json(conn, Map.put(RemoteSwarm.json(c.swarm.id, nil), "posts", []))
        end
      end
    end)

    render_click(view, "swarm_tab", %{"tab" => "artifacts"})
    assert_patch(view, @path <> "?swarm=" <> c.swarm.id <> "&part=artifacts")
    shown?(view, "#swarm-changes-rates", "lib/rates.ex")
    assert has_element?(view, "#swarm-failed-review", "took too long")

    assert has_element?(
             view,
             "#swarm-images-rates img[src='/instances/annex/files/artifacts/n-abc']"
           )

    render_click(view, "swarm_file", %{"by" => "rates", "at" => "a", "path" => "lib/rates.ex"})
    shown?(view, "#swarm-changes-rates", "rate = 2")
  end
end
