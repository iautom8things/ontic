defmodule OnticWeb.Peer.AgentThreadsTest do
  # POST /peer/v1/agent/threads and GET /peer/v1/agent/sessions/:id (TG3):
  # an agent on another machine opens a project thread here and reads a
  # session, only with an agent key, in that key's domain, once per
  # idempotency key. The opened thread runs on the fake harness.
  use Ontic.RuntimeCase, async: true

  @moduletag :web_platform

  import OnticWeb.ConnCase, only: [build_conn: 0]

  import Phoenix.ConnTest,
    only: [dispatch: 5, json_response: 2, response: 2]

  import Plug.Conn, only: [put_req_header: 3]

  alias Ontic.{FakeHarness, FleetStub, Repo, ToolsHelpers}
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Threads.Thread

  @session "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11"

  setup do
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    FleetStub.write_key!("annex", "operator-key", :operator)
    FleetStub.link!("annex")
    :ok
  end

  defp call(endpoint \\ OnticWeb.AgentEndpoint, key, method, path, params) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("x-ontic-agent", "coordinator")
    |> put_req_header("x-ontic-session", @session)
    |> dispatch(endpoint, method, path, params)
  end

  defp brief do
    %{
      "title" => "Check retries",
      "brief" => "Read the retry module.",
      "project" => "triage",
      "idempotency_key" => "idem-1",
      "opener" => "thread:t-7"
    }
  end

  @tag spec: ["ontic.platform.peer_thread_open", "ontic.tools.thread_open"]
  test "a work key opens a work project's thread once per idempotency key, with the caller in its inbox",
       %{log: log, seeded: s} do
    answer = call("work-key", :post, "/peer/v1/agent/threads", brief()) |> json_response(200)
    assert %{"thread_id" => id, "session_id" => session_id, "key" => key} = answer
    assert key == "thread:" <> id
    assert Repo.get!(Thread, id).project_id == s.triage.id

    assert call("work-key", :post, "/peer/v1/agent/threads", brief()) |> json_response(200) ==
             answer

    assert Repo.aggregate(
             from(t in Thread,
               where: t.title == "Check retries" and t.project_id == ^s.triage.id
             ),
             :count
           ) == 1

    assert %Row{sender_instance: "annex", sender_session_id: @session, via: "thread.open"} =
             Repo.get_by!(Row, session_id: session_id)

    assert %{started_by: :agent, starter_name: "coordinator", parent_thread_id: nil} =
             thread = Repo.get!(Thread, id)

    assert thread.opener == "annex:thread:t-7" and thread.owner_last_wrote_at == nil

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &String.ends_with?(
                 &1["text"],
                 "[Ontic: coordinator on annex, session annex/#{@session}, sent this with thread.open. Not from Owner.]\n\nRead the retry module."
               )
             )
           end)
  end

  @tag spec: "ontic.workers.keeps_ask"
  test "a thread opened with the word ask asks, though its PM runs free", %{seeded: s} do
    assert Ontic.Agents.current_version(s.pm).permission == :run_free

    for {said, permission} <- [{%{"ask" => true}, :ask}, {%{}, :run_free}] do
      params = brief() |> Map.merge(said) |> Map.put("idempotency_key", "idem-#{permission}")

      %{"thread_id" => id} =
        call("work-key", :post, "/peer/v1/agent/threads", params) |> json_response(200)

      assert Repo.get!(Thread, id).permission == permission
    end
  end

  @tag spec: "ontic.platform.peer_thread_open"
  test "retries that overlap open one thread and send its brief once", %{log: log, seeded: s} do
    ask = fn -> call("work-key", :post, "/peer/v1/agent/threads", brief()) end
    answers = for _ <- 1..3, do: Task.async(ask)
    answers = for task <- answers, do: task |> Task.await(30_000) |> json_response(200)
    assert [%{"thread_id" => id}] = Enum.uniq(answers)
    assert [%{id: ^id}] = Repo.all(from t in Thread, where: t.title == "Check retries")
    assert Repo.get!(Thread, id).project_id == s.triage.id

    briefs = fn ->
      Enum.count(FakeHarness.prompts(log), &(&1["text"] =~ "Read the retry module."))
    end

    assert eventually(fn -> briefs.() == 1 end)

    # Another request of the same machine is not held up by it, and opens its own.
    other = Map.put(brief(), "idempotency_key", "idem-2")

    assert %{"thread_id" => two} =
             call("work-key", :post, "/peer/v1/agent/threads", other) |> json_response(200)

    assert two != id
  end

  @tag spec: "ontic.platform.peer_thread_open"
  test "the other domain's project answers 409, the operator key 403, the browser port 404, and invalid sessions 422" do
    assert %{"domain" => "work"} =
             call("personal-key", :post, "/peer/v1/agent/threads", brief())
             |> json_response(409)

    call("operator-key", :post, "/peer/v1/agent/threads", brief()) |> response(403)

    call(OnticWeb.Endpoint, "work-key", :post, "/peer/v1/agent/threads", brief())
    |> response(404)

    for session <- [nil, "bad", "1234567890123456"] do
      conn =
        build_conn()
        |> put_req_header("x-ontic-peer", "annex")
        |> put_req_header("authorization", "Bearer work-key")

      conn = if session, do: put_req_header(conn, "x-ontic-session", session), else: conn

      assert %{"error" => "A valid sender session ID is required."} =
               conn
               |> dispatch(OnticWeb.AgentEndpoint, :post, "/peer/v1/agent/threads", brief())
               |> json_response(422)
    end

    assert Repo.aggregate(from(t in Thread, where: t.title == "Check retries"), :count) == 0
  end

  describe "a personal project that the owner opened to a link for work" do
    setup do
      # The login "work" has no mark, which fits a link for work. To mark it would hold up each
      # other test that does.
      {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)
      opened = opened!("Larkspur", %{"linked_messages" => true})
      shares!("full")
      {:ok, opened: opened, closed: opened!("Quillfeather", %{})}
    end

    # Its PM runs on a personal login.
    defp opened!(name, autonomy) do
      {:ok, project} =
        Ontic.Projects.create(:owner, %{
          name: name,
          slug: String.downcase(name),
          domain: :personal
        })

      {:ok, %{agent: pm}} =
        Ontic.Agents.create(:owner, %{
          slug: String.downcase(name) <> "-pm",
          name: name <> " PM",
          kind: :chat,
          project_id: project.id,
          harness: :claude,
          model: "opus",
          profile: "home",
          permission: :ask
        })

      {:ok, project} = Ontic.Projects.update(:owner, project, %{lead_agent_id: pm.id})
      {:ok, project} = Ontic.Projects.update_autonomy(:owner, project, autonomy)
      project
    end

    defp shares!(level) do
      FleetStub.link!("annex", [:work])
      path = Ontic.Instances.peers_path()
      [entry] = path |> File.read!() |> Jason.decode!()
      File.write!(path, Jason.encode!([Map.put(entry, "shared_projects", level)]))
    end

    defp start(slug, more \\ %{}) do
      params =
        brief() |> Map.merge(%{"project" => slug, "idempotency_key" => slug}) |> Map.merge(more)

      call("work-key", :post, "/peer/v1/agent/threads", params)
    end

    @tag spec: "ontic.access.req.shared_project"
    test "takes a thread over the work key, on a work login and with no caution", c do
      answer = start("larkspur") |> json_response(200)
      assert %{"thread_id" => id, "project" => "larkspur"} = answer
      thread = Repo.get!(Thread, id)
      assert {thread.project_id, thread.profile} == {c.opened.id, "work"}

      # The conversation that opened it puts it away, too.
      assert eventually(fn ->
               match?(%{"done" => [_]}, "thread.archive" |> change([id]) |> changed())
             end)
    end

    @tag spec: "ontic.access.req.shared_project"
    test "refuses a personal login, which it does not name", c do
      assert %{"error" => "This link is for Work only." <> _} =
               start("larkspur", %{"profile" => "home"}) |> json_response(422)

      assert Repo.all(from t in Thread, where: t.project_id == ^c.opened.id) == []
    end

    @tag spec: "ontic.access.req.shared_project"
    test "answers for a closed one as for one that is not there, and takes none at a lower level",
         c do
      missing = &%{"error" => "No project here is named #{&1}. projects.list shows them."}
      assert start("quillfeather") |> json_response(422) == missing.("quillfeather")
      assert start("no-such") |> json_response(422) == missing.("no-such")

      # Its PM leads the closed one too, so a thread of it would not be seen there.
      {:ok, _} = Ontic.Projects.update(:owner, c.closed, %{lead_agent_id: c.opened.lead_agent_id})
      assert start("larkspur") |> json_response(422) == missing.("larkspur")

      shares!("files")
      assert %{"domain" => "personal"} = start("larkspur") |> json_response(409)
      assert Repo.all(from t in Thread, where: t.project_id == ^c.opened.id) == []
    end
  end

  defp change(action, ids, extra \\ %{}, key \\ "work-key", session \\ @session) do
    params = Map.merge(%{"action" => action, "threads" => ids, "opener" => "thread:t-7"}, extra)

    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("x-ontic-agent", "coordinator")
    |> put_req_header("x-ontic-session", session)
    |> dispatch(OnticWeb.AgentEndpoint, :post, "/peer/v1/agent/threads/change", params)
  end

  defp changed(conn), do: json_response(conn, 200)

  defp move!(project, domain),
    do: {:ok, _} = Ontic.Projects.update(:owner, project, %{domain: domain})

  @tag spec: "ontic.tools.threads_there"
  test "a conversation there settles, renames and archives the thread it opened here, once each",
       %{seeded: s, log: log} do
    %{"thread_id" => id} =
      call("work-key", :post, "/peer/v1/agent/threads", brief()) |> json_response(200)

    assert eventually(fn -> FakeHarness.prompts(log) != [] end)

    assert eventually(fn ->
             match?(
               %{"done" => [%{"settled" => true}]},
               "thread.settle" |> change([id]) |> changed()
             )
           end)

    settled_at = Repo.get!(Thread, id).settled_at
    assert settled_at
    assert %{"done" => [_same]} = "thread.settle" |> change([id]) |> changed()
    assert Repo.get!(Thread, id).settled_at == settled_at

    # A later session of the same conversation still reaches it.
    later = Ecto.UUID.generate()

    assert %{"done" => [%{"settled" => false}]} =
             "thread.unsettle" |> change(["thread:" <> id], %{}, "work-key", later) |> changed()

    assert %{"done" => [%{"title" => "Retries, checked"}]} =
             "thread.rename" |> change([id], %{"title" => "Retries, checked"}) |> changed()

    assert %{"left_alone" => [%{"why" => "Use a single line" <> _}]} =
             "thread.rename" |> change([id], %{"title" => "Two\nlines"}) |> changed()

    Repo.update!(Ecto.Changeset.change(Repo.get!(Thread, id), pinned_at: DateTime.utc_now()))

    assert %{"done" => [], "left_alone" => [%{"why" => "Left alone. It is pinned."}]} =
             "thread.settle" |> change([id]) |> changed()

    # Any other conversation, thread, machine or domain reads as an id that is not here.
    {:ok, other} = Ontic.Threads.create(s.triage, %{title: "Not yours"}, by: :owner)

    none = %{
      "done" => [],
      "left_alone" => [%{"thread" => id, "why" => "No thread in your project has that id."}]
    }

    unknown = Ecto.UUID.generate()

    for action <- ~w(thread.settle thread.unsettle thread.rename thread.archive thread.unarchive) do
      extra = %{"title" => "Mine now"}
      strange = Map.put(extra, "opener", "thread:t-8")
      assert action |> change([id], strange, "work-key", later) |> changed() == none

      for one <- [other.id, unknown] do
        assert %{"done" => [], "left_alone" => [%{"why" => why}]} =
                 action |> change([one], extra) |> changed()

        assert why == "No thread in your project has that id."
      end
    end

    assert %{title: "Not yours", settled_at: nil, archived_at: nil} = Repo.get!(Thread, other.id)

    # A thread that the owner moved to the other domain is gone for the work key.
    move!(s.triage, :personal)

    assert "thread.archive" |> change([id]) |> changed() == none

    move!(s.triage, :work)

    assert %{"done" => [%{"archived" => true}]} = "thread.archive" |> change([id]) |> changed()
    assert %{"done" => [%{"archived" => true}]} = "thread.archive" |> change([id]) |> changed()
    assert %{"done" => [%{"archived" => false}]} = "thread.unarchive" |> change([id]) |> changed()

    assert "thread.delete" |> change([id]) |> json_response(422)
    assert "thread.settle" |> change([id], %{}, "operator-key") |> response(403)
  end

  @tag spec: "ontic.tools.remote_conversations"
  test "a work key reads no personal session", %{seeded: s} do
    personal = ToolsHelpers.session!(s.pm, %{domain: :personal})

    assert %{"error" => error} =
             call("work-key", :get, "/peer/v1/agent/sessions/#{personal.id}", %{})
             |> json_response(422)

    assert error =~ "personal domain"
  end
end
