Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.Peer.SharedProjectAgentsTest do
  # What agents on a machine with a link for work find and write to in the one personal project
  # that the owner opened to it. A closed project sounds like one that does not exist.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.shared_project"

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, FakeHarness, FleetStub, Paths, Projects, Repo, Threads, WorkersHelpers}
  alias Ontic.Runtime.Inbox.Row

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "agent-key", :agent_work)
    path = Ontic.Instances.peers_path()
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: ["work"]}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
    opened = project!("Larkspur")
    {:ok, opened} = Projects.update_autonomy(:owner, opened, %{"linked_messages" => true})
    closed = project!("Quillfeather")
    pm = agent!("larkspur-pm", opened)
    clerk = agent!("quillfeather-pm", closed)
    {:ok, opened: opened, closed: closed, pm: pm, clerk: clerk}
  end

  defp project!(name) do
    {:ok, project} =
      Projects.create(:owner, %{name: name, slug: String.downcase(name), domain: :personal})

    project
  end

  defp agent!(slug, project, name \\ nil) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug,
        name: name || slug <> " agent",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    agent
  end

  defp thread!(project, agent, title) do
    {:ok, thread} = Threads.create(project, %{title: title}, by: :owner)

    thread
    |> Ecto.Changeset.change(agent_id: agent.id, worktree_branch: "feat/quillfeather-import")
    |> Repo.update!()
  end

  defp worker!(project, title, status) do
    ref = "adhoc-" <> Ecto.UUID.generate()

    session =
      WorkersHelpers.worker_session!(ref, %{
        project_id: project.id,
        status: status,
        end_reason: if(status == :ended, do: :finished),
        domain: :work
      })

    WorkersHelpers.insert_worker!(%{
      ticket_ref: ref,
      title: title,
      session_id: session.id,
      project_id: project.id,
      status: :started,
      mode: :prompt,
      repo: "home/quillfeather",
      worktree: "/tmp/quillfeather"
    })
  end

  defp call(method, path, params) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer agent-key")
    |> put_req_header("x-ontic-agent", "coordinator")
    |> put_req_header("x-ontic-session", "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11")
    |> dispatch(OnticWeb.AgentEndpoint, method, "/peer/v1/agent" <> path, params)
  end

  defp threads(params \\ %{}) do
    answer = call(:get, "/threads", params)
    refute answer.resp_body =~ ~r/quillfeather/i
    json_response(answer, 200)["threads"]
  end

  defp refusal(method, path, params), do: json_response(call(method, path, params), 422)["error"]

  defp deliver(to, more \\ %{}) do
    message = %{
      "message_id" => "msg-" <> Ecto.UUID.generate(version: 7),
      "to" => to,
      "text" => "It is ready.",
      "via" => "messages.send",
      "sender_session_id" => "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11",
      "sender_name" => "Coordinator"
    }

    call(:post, "/messages/deliver", Map.merge(message, more))
  end

  @tag leak: 16
  test "status.threads lists the lead, the threads and the workers of the opened project", c do
    plan = thread!(c.opened, c.pm, "A plan")
    hidden = thread!(c.closed, c.clerk, "Quillfeather plan")
    session!(c.clerk, %{thread_id: hidden.id, project_id: c.closed.id, status: :running})
    ref = worker!(c.opened, "Trim the hedge", :running).ticket_ref
    worker!(c.closed, "Quillfeather import", :running)

    rows = Map.new(threads(%{"project" => "larkspur"}), &{&1["to"], &1})
    assert MapSet.new(Map.keys(rows)) == MapSet.new(["larkspur-pm", plan.id, ref])

    assert %{"title" => "A plan", "project" => "larkspur", "kind" => "project_thread"} =
             rows[plan.id]

    assert Map.keys(rows[ref]) ==
             ~w(kind last_active_at path project settled status title to)

    # A filter that finds nothing in what is shown says nothing of the rest.
    assert threads(%{"q" => "quill"}) == []
    assert [_ | _] = threads(%{"agent" => "larkspur-pm"})

    for {key, known, unknown} <- [
          {"project", "quillfeather", "no-such"},
          {"agent", "quillfeather-pm", "no-such"}
        ] do
      assert refusal(:get, "/threads", %{key => known}) ==
               String.replace(refusal(:get, "/threads", %{key => unknown}), unknown, known)
    end

    {:ok, _} = Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => false})
    refute Enum.any?(threads(), &(&1["project"] == "larkspur"))
  end

  @tag leak: 17
  test "workers.status says of an opened worker what it does and how it stands", c do
    ref = worker!(c.opened, "Trim the hedge", :running).ticket_ref
    closed = worker!(c.closed, "Quillfeather import", :running).ticket_ref

    for params <- [%{}, %{"ticket_ref" => ref}] do
      answer = call(:get, "/workers/status", params)
      refute answer.resp_body =~ ~r/quillfeather/i

      assert json_response(answer, 200)["workers"] == [
               %{
                 "ticket" => ref,
                 "title" => "Trim the hedge",
                 "project" => "larkspur",
                 "state" => "running"
               }
             ]
    end

    assert call(:get, "/workers/status", %{"ticket_ref" => closed}) |> json_response(200) ==
             %{"workers" => []}

    for {verb, act} <- [get: "read", post: "stop"] do
      assert refusal(verb, "/workers/#{act}", %{"ticket_ref" => ref}) == "#{ref} has no worker."
    end
  end

  test "the general agent sounds like nobody, also while it leads the opened project", c do
    plain = Agents.get(Threads.plain_slug())
    {:ok, _} = Projects.update(:owner, c.opened, %{lead_agent_id: plain.id})
    id = session!(plain, %{status: :idle}).id

    for to <- [plain.slug, plain.name, id],
        do: assert(json_response(deliver(to), 422)["error"] =~ "No agent or session goes by")
  end

  @tag leak: 12
  @tag leak: 13
  test "a closed one answers a message as nobody does, also when it ended or shares its name",
       c do
    agent!("quillfeather-two", c.closed, c.clerk.name)
    ended = worker!(c.closed, "Quillfeather import", :ended)
    live = worker!(c.closed, "Quillfeather export", :running)

    # One that was stopped before its first session.
    stopped =
      WorkersHelpers.insert_worker!(%{
        ticket_ref: "adhoc-" <> Ecto.UUID.generate(),
        title: "Quillfeather stop",
        project_id: c.closed.id,
        status: :started,
        mode: :prompt,
        repo: "home/quillfeather",
        stopped_at: DateTime.utc_now()
      })

    for to <- [
          "nobody-here",
          "quillfeather-pm",
          c.clerk.name,
          ended.ticket_ref,
          ended.session_id,
          stopped.ticket_ref,
          live.ticket_ref
        ],
        do:
          assert(json_response(deliver(to), 422)["error"] == "No agent or session goes by #{to}.")
  end

  @tag leak: 13
  test "an opened agent is reached by the name that a closed one has too", c do
    agent!("quillfeather-two", c.closed, "Gardener")
    gardener = agent!("larkspur-gardener", c.opened, "Gardener")
    assert %{"session_id" => id} = deliver("Gardener") |> json_response(200)
    assert Repo.get!(Ontic.Sessions.Session, id).agent_id == gardener.id
    assert [%Row{sender_instance: "annex"}] = Repo.all(from r in Row, where: r.session_id == ^id)
  end

  test "a file for a personal project is refused, and nothing of it stays on disk", c do
    bytes = "a line of a log"
    sha256 = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    for {to, said} <- [
          {"larkspur-pm", "larkspur-pm takes no files over this link. Send text only."},
          {"quillfeather-pm", "No agent or session goes by quillfeather-pm."}
        ] do
      id = "msg-" <> Ecto.UUID.generate(version: 7)
      file = %{"sha256" => sha256, "bytes" => byte_size(bytes)}

      piece =
        Map.merge(file, %{"message_id" => id, "offset" => 0, "data" => Base.encode64(bytes)})

      assert %{"have" => 15} = call(:post, "/messages/file", piece) |> json_response(200)
      files = [Map.put(file, "name", "a.log")]
      answer = deliver(to, %{"message_id" => id, "files" => files})
      assert json_response(answer, 422)["error"] == said
      refute File.exists?(Path.join([Paths.state_dir(), "message_files/from/annex", id]))
    end

    assert Path.wildcard(Path.join(Paths.state_dir(), "attachments/**/*.log")) == []
    assert Repo.all(Row) == []
    assert %{"session_id" => _} = deliver(c.pm.slug) |> json_response(200)
  end
end
