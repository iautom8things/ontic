defmodule OnticWeb.LinkedAgentTest do
  # Edit agent on a thread of another machine. annex is this machine behind its own peer
  # routes, so both ends are read together.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_agent"

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FleetStub, Threads}
  alias OnticWeb.Peer.EditController
  alias OnticWeb.ThreadLive.{Remote, RemoteAgent, Thread}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    %{agent: Agents.get("triage-pm")}
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  defp annex!(slug, change \\ & &1, more \\ %{}) do
    thread = Thread.load(slug)
    json = change.(Remote.thread_json(thread, nil))
    page = %{"thread" => json, "entries" => [], "cursor" => nil, "status" => "idle"}
    page = Map.merge(page, more)

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      case {conn.method, conn.request_path |> String.split("/") |> List.last()} do
        {_get, "stream"} ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        {"GET", "agent"} ->
          answer(conn, :agent, %{"slug" => slug})

        {"POST", "agent"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          answer(conn, :save_agent, body |> Jason.decode!() |> Map.put("slug", slug))

        _other ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)
  end

  defp answer(conn, action, params) do
    %{conn | params: params}
    |> Plug.Conn.assign(:peer_domains, [:work, :personal])
    |> Plug.Conn.assign(:peer_name, "homebox")
    |> EditController.call(action)
  end

  defp open!(conn, slug) do
    {:ok, view, _html} = live(conn, "/instances/annex/chat/#{slug}")
    render_async(view)
    view
  end

  defp sheet!(conn, slug) do
    view = open!(conn, slug)
    view |> element("#thread-definition") |> render_click()
    render_async(view)
    view
  end

  describe "who speaks" do
    @describetag spec: "ontic.web.threads.req.linked_speaker"

    setup c do
      entry = %{"id" => "a-1", "type" => "agent", "text" => "All sent.", "head" => true}
      %{thread: thread!(c), page: %{"entries" => [Map.put(entry, "done", true)]}}
    end

    defp speaks!(view, name, field) do
      assert view |> element("#entry-a-1 b") |> render() =~ ">#{name}<"
      assert has_element?(view, "[data-quote-author='#{name}']")
      assert has_element?(view, "#composer-input[placeholder='#{field}']")
    end

    test "is the agent, and the thread keeps its title", c do
      annex!(c.thread.id, & &1, c.page)
      view = open!(c.conn, c.thread.id)
      speaks!(view, "Triage PM", "Message the Triage PM")
      assert has_element?(view, "#thread-title", "Fix")
    end

    test "is the title of a thread that leads its project", c do
      annex!(c.thread.id, &Map.put(&1, "leads", true), c.page)
      speaks!(open!(c.conn, c.thread.id), "Fix", "Message Fix")
    end

    test "is the title when an older Ontic names no agent", c do
      annex!(c.thread.id, &Map.drop(&1, ~w(speaker placeholder agent)), c.page)
      speaks!(open!(c.conn, c.thread.id), "Fix", "Message Fix")
    end

    test "is not named over a link that may not see the agent", c do
      thread = Thread.load(c.thread.id)
      other = if thread.project.domain == :work, do: :personal, else: :work
      assert %{"speaker" => nil, "placeholder" => nil} = Remote.thread_json(thread, nil, other)

      assert %{"speaker" => "Triage PM"} =
               Remote.thread_json(thread, nil, thread.project.domain)
    end
  end

  defp thread!(c) do
    {:ok, thread} = Threads.create(Thread.load(c.agent.slug).project, %{title: "Fix"}, by: :owner)
    thread
  end

  defp type!(view, text),
    do: view |> element("#edit-agent-form") |> render_change(%{"instructions" => text})

  defp save!(view) do
    view |> element("#edit-agent-form") |> render_submit()
    render_async(view)
  end

  defp click!(view, id) do
    view |> element("#" <> id) |> render_click()
    render_async(view)
  end

  test "an edit is saved there as the next version, and Undo brings the last one back", c do
    before = Agents.current_version(c.agent)
    annex!(c.agent.slug)
    view = sheet!(c.conn, c.agent.slug)
    assert has_element?(view, "#edit-agent-version", "v#{before.n} on")
    assert has_element?(view, "#edit-agent-save[disabled]")

    type!(view, "Sort the inbox.\r\nThen stop.")
    other = if before.permission == :ask, do: :run_free, else: :ask
    view |> element("#edit-agent-permission") |> render_click()
    save!(view)
    assert has_element?(view, "#edit-agent-saved", "Saved as v#{before.n + 1}.")

    saved = Agents.current_version(Agents.get(c.agent.slug))
    assert %{instructions: "Sort the inbox.\nThen stop.", permission: ^other} = saved

    assert Map.take(saved, [:harness, :profile, :model, :effort, :tools, :skills]) ==
             Map.take(before, [:harness, :profile, :model, :effort, :tools, :skills])

    click!(view, "edit-agent-undo")

    assert has_element?(
             view,
             "#edit-agent-saved",
             "Undone. v#{saved.n + 1} is v#{before.n} again."
           )

    refute has_element?(view, "#edit-agent-undo")
    back = Agents.current_version(Agents.get(c.agent.slug))
    assert {back.n, back.instructions} == {before.n + 2, before.instructions}

    click!(view, "edit-agent-done")
    refute has_element?(view, "#edit-agent")
  end

  test "the sheet leads to the agent's page there, which has its versions", c do
    page = "/instances/annex/agents/#{c.agent.slug}"
    # The slug of a project's thread is not the one of its agent.
    thread = thread!(c)
    annex!(thread.id)
    view = sheet!(c.conn, thread.id)
    link = "#edit-agent-history[href='#{page}']"
    assert has_element?(view, link, "Version history and Restore")
  end

  test "an agent that changed there meanwhile is not overwritten, and the edit stays", c do
    annex!(c.agent.slug)
    view = sheet!(c.conn, c.agent.slug)

    {:ok, %{version: newer}} =
      Agents.update(:owner, c.agent, %{instructions: "Theirs"}, c.agent.version)

    type!(view, "Mine")
    save!(view)

    assert has_element?(
             view,
             "#edit-agent-stale",
             "Nothing saved. The agent is at v#{newer.n} on annex"
           )

    assert has_element?(view, "#edit-agent-instructions", "Mine")
    assert Agents.current_version(Agents.get(c.agent.slug)).instructions == "Theirs"

    refute has_element?(view, "#edit-agent-save")
    click!(view, "edit-agent-reload")
    assert has_element?(view, "#edit-agent-instructions", "Theirs")
  end

  test "a close with an edit asks first", c do
    annex!(c.agent.slug)
    view = sheet!(c.conn, c.agent.slug)
    type!(view, "Mine")
    click!(view, "edit-agent-close")
    assert has_element?(view, "#edit-agent-leaving")
    click!(view, "edit-agent-stay")
    assert has_element?(view, "#edit-agent-save")
    click!(view, "edit-agent-close")
    click!(view, "edit-agent-discard")
    refute has_element?(view, "#edit-agent")
  end

  test "the agent is archived there at once, and Undo or Restore brings it back", c do
    archived? = fn -> Agents.get(c.agent.slug).archived_at != nil end
    annex!(c.agent.slug)
    view = sheet!(c.conn, c.agent.slug)

    # An edit comes first.
    type!(view, "Mine")
    refute has_element?(view, "#edit-agent-archive")
    type!(view, Agents.current_version(c.agent).instructions)

    click!(view, "edit-agent-archive")
    assert archived?.()
    assert has_element?(view, "#edit-agent-saved", "Archived #{c.agent.name}.")
    assert has_element?(view, "#edit-agent-archived")

    click!(view, "edit-agent-undo")
    refute archived?.()
    assert has_element?(view, "#edit-agent-saved", "Restored #{c.agent.name}.")
    refute has_element?(view, "#edit-agent-undo")
    refute has_element?(view, "#edit-agent-archived")
    click!(view, "edit-agent-done")

    # One that is archived already is brought back from its sheet.
    {:ok, _agent} = Agents.archive(:owner, c.agent)
    view |> element("#thread-definition") |> render_click()
    render_async(view)
    view |> element("#edit-agent-archive", "Restore") |> render_click()
    render_async(view)
    refute archived?.()
    assert Agents.get(c.agent.slug).version == c.agent.version
  end

  test "after an archive that machine says how many threads left the sidebar with it", c do
    thread!(c)
    {:ok, _settled} = c |> thread!() |> Threads.settle()
    annex!(c.agent.slug)
    view = sheet!(c.conn, c.agent.slug)

    click!(view, "edit-agent-archive")
    left = "Archived #{c.agent.name}. 1 thread left the sidebar with it."
    assert has_element?(view, "#edit-agent-saved", left)

    click!(view, "edit-agent-undo")
    refute has_element?(view, "#edit-agent-saved", "left the sidebar")
  end

  test "a core agent and one of an Ontic that cannot do it have no Archive", c do
    refused = RemoteAgent.save_json(Agents.get("worker"), %{"archive" => true}, nil, :owner)
    assert refused == {:error, "Core system agents cannot be archived."}

    json = RemoteAgent.read_json(c.agent, nil)
    older = json |> Map.delete("archived") |> Jason.encode!()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, older)
    end)

    assert {:ok, %{archived?: nil, threads_left: 0}} = RemoteAgent.load("annex", c.agent.slug)
  end

  test "a project's thread names its agent and keeps its own login", c do
    thread = thread!(c)
    annex!(thread.id)
    view = sheet!(c.conn, thread.id)
    assert has_element?(view, "#thread-agent", c.agent.name)
    assert has_element?(view, "#edit-agent-note", "This thread keeps its own login")
  end

  test "an older Ontic gets no button", c do
    thread = thread!(c)
    annex!(thread.id, &Map.delete(&1, "agent"))
    view = open!(c.conn, thread.id)
    refute has_element?(view, "#thread-definition")
    refute has_element?(view, "#thread-definition-phone")
  end
end
