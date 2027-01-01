defmodule OnticWeb.Peer.SharedTurnFilesTest do
  # Which files of a turn a link for work names, in a thread of the one personal project that the
  # owner shares with it, and that no link gets the whole path of one. The turns are read from Claude's own conversation file, whose calls hold
  # the whole paths, while a page shows two parts of each.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.shared_project"

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, ClaudeTranscript, FleetStub, Projects, Repo, Threads}

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FleetStub.use_stub!()
    allow!(%{shared_projects: "files"})
    folder = "shared" |> Ontic.TestTmp.physical_dir!() |> Ontic.TestTmp.board!(beadwork: false)

    {:ok, opened} =
      Projects.create(:owner, %{name: "Larkspur", slug: "larkspur", domain: :personal})

    {:ok, opened} = Projects.update(:owner, opened, %{workdir: folder})
    {:ok, opened} = Projects.update_autonomy(:owner, opened, %{"linked_messages" => true})

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "larkspur-pm",
        name: "Larkspur PM",
        kind: :chat,
        project_id: opened.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    {:ok, thread} = Threads.create(opened, %{title: "A plan"}, by: :owner)
    bound = %{agent_id: pm.id, worktree: folder, worktree_state: :ready}
    thread = thread |> Ecto.Changeset.change(bound) |> Repo.update!()
    {:ok, folder: folder, opened: opened, pm: pm, thread: thread}
  end

  defp allow!(more \\ %{}) do
    FleetStub.link!("annex", [:work])
    path = Ontic.Instances.peers_path()
    [entry] = path |> File.read!() |> Jason.decode!()
    File.write!(path, Jason.encode!([Map.merge(entry, more)]))
    FleetStub.write_key!("annex", "operator-key")
  end

  # The page of the thread as annex reads it, over the request that this machine would send.
  defp call(:get, path) do
    Req.Test.stub(Ontic.Req, fn conn ->
      conn
      |> put_req_header("x-ontic-peer", "annex")
      |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
    end)

    {:ok, key} = File.read(Ontic.Fleet.Peer.key_path("annex", :operator))
    options = [plug: {Req.Test, Ontic.Req}, retry: false, decode_body: false]
    Req.get!([url: "http://127.0.0.1" <> path, auth: {:bearer, key}] ++ options)
  end

  defp thread_path(slug), do: "/peer/v1/operator/threads/#{slug}"

  # A real conversation, whose turn wrote `paths`.
  defp wrote!(c, paths) do
    at = DateTime.to_iso8601(DateTime.utc_now())

    calls =
      for {path, n} <- Enum.with_index(paths),
          input = %{"file_path" => path, "content" => "one\n"},
          record <- [
            ClaudeTranscript.thinks_and_calls("m-#{n}", "Look.", "c-#{n}", "Write", input, at),
            ClaudeTranscript.result("c-#{n}", "File written.", at)
          ],
          do: record

    records =
      [ClaudeTranscript.prompt("Where do the beds go?", at)] ++
        calls ++ [ClaudeTranscript.said("m-end", "By the wall.", at)]

    {id, pointer} = ClaudeTranscript.write!(records)

    session!(c.pm, %{
      domain: c.opened.domain,
      thread_id: c.thread.id,
      project_id: c.opened.id,
      harness: :claude,
      harness_session_id: id,
      pointer: pointer,
      status: :ended,
      end_reason: :finished
    })
  end

  # The first read can come before the conversation is read from the disk.
  defp turn(c) do
    runs = fn ->
      answer = call(:get, thread_path(c.thread.id))
      {for(%{"type" => "run"} = run <- Jason.decode!(answer.body)["entries"], do: run), answer}
    end

    assert eventually(fn -> match?({[_ | _], _answer}, runs.()) end)
    {[run], answer} = runs.()
    {run, answer.body}
  end

  test "names no file that a turn changed outside the folder of the project, nor counts it",
       c do
    wrote!(c, ["#{c.folder}/beds.md", "/srv/quillfeather/notes.md"])
    {run, body} = turn(c)
    assert run["edited"] == %{"files" => ["beds.md"], "count" => 1, "adds" => 0, "dels" => 0}
    assert run["label"] =~ "Edited 1 file"
    refute run["label"] =~ "2 files"
    refute body =~ "quillfeather"
    refute body =~ c.folder

    # A link with less hears of no file and of no number.
    allow!()
    {run, body} = turn(c)
    refute is_map_key(run, "edited")
    refute run["label"] =~ "Edited"
    refute body =~ "notes.md" or body =~ "beds.md"
  end

  test "names none when it cannot tell where a file is", c do
    wrote!(c, ["shared/beds.md", "../quillfeather/notes.md"])
    {run, body} = turn(c)
    assert run["edited"] == nil
    refute run["label"] =~ "Edited"
    refute body =~ "notes.md"
  end

  for {link, domains, own} <- [
        {"a link for work", [:work], :work},
        {"a link for both domains", [:work, :personal], :personal}
      ] do
    test "gives #{link} the names of its own threads' files, and no whole path", c do
      FleetStub.link!("annex", unquote(domains))
      {:ok, own} = Projects.update(:owner, c.opened, %{domain: unquote(own)})
      session = wrote!(%{c | opened: own}, ["/srv/trees/harbor/plans/beds.md"])

      {run, page} = turn(c)
      assert %{"files" => ["plans/beds.md"], "count" => 1} = run["edited"]

      session = call(:get, "/peer/v1/sessions/#{session.id}").body
      assert session =~ ~s("files":["plans/beds.md"])

      for body <- [page, session] do
        refute body =~ "edited_paths"
        refute body =~ "/srv/trees/harbor"
      end
    end
  end

  describe "a link that also sees the steps of a turn" do
    setup c do
      allow!(%{shared_projects: "full"})
      session = wrote!(c, ["#{c.folder}/beds.md"])
      {run, _body} = turn(c)
      {:ok, run: run, session: session}
    end

    defp activity(c, rest), do: call(:get, thread_path(c.thread.id) <> rest)

    test "opens Activity from the line, and each call with what came back", c do
      assert %{"tally" => %{"refs" => _}, "label" => "" <> _} = c.run
      page = c.thread.id |> thread_path() |> then(&call(:get, &1)) |> Map.fetch!(:body)
      assert %{"thread" => %{"takes" => takes}} = Jason.decode!(page)
      assert "activity" in takes and "work" in takes

      assert %{"turn" => turn} =
               c
               |> activity("/activity?run=#{c.run["id"]}")
               |> Map.fetch!(:body)
               |> Jason.decode!()

      assert turn["id"] == c.run["id"]
      assert [%{"call_id" => "c-0"}] = turn["calls"]
      assert activity(c, "/calls/c-0").body =~ "File written."
      assert activity(c, "/work/w-1?kind=job").status == 200

      assert "artifacts" in takes
      assert activity(c, "/artifacts").status == 200

      for rest <- ["/context", "/sources/r-1/0"],
          do: assert(activity(c, rest).status == 403, rest)
    end

    test "has the marks of the owner's turns, and the page around one of them", c do
      # The turn began before its first message.
      Ontic.Sessions.Turn
      |> Repo.get_by!(session_id: c.session.id, seq: 1)
      |> Ecto.Changeset.change(started_at: DateTime.add(DateTime.utc_now(), -60))
      |> Repo.update!()

      marks = c |> activity("/marks") |> Map.fetch!(:body) |> Jason.decode!()
      assert %{"total" => 1, "marks" => [%{"n" => 0, "words" => "Where do the beds go?"}]} = marks

      page = c |> activity("?turn=0") |> Map.fetch!(:body) |> Jason.decode!()
      assert "" <> _ = page["turn"]
      assert %{"entry" => _} = c |> activity("/turns/1") |> Map.fetch!(:body) |> Jason.decode!()

      turn = c |> activity("/activity") |> Map.fetch!(:body) |> Jason.decode!() |> Map.get("turn")
      assert turn["reader"] == %{"session" => c.session.id, "turn" => 1}

      allow!(%{shared_projects: "files"})
      assert activity(c, "/marks").status == 403
      refute is_map_key(c |> activity("?turn=0") |> Map.fetch!(:body) |> Jason.decode!(), "turn")
    end

    test "names the helpers that work, and none for a closed project", c do
      {:ok, closed} =
        Projects.create(:owner, %{name: "Quillfeather", slug: "quillfeather", domain: :personal})

      for {title, project} <- [{"Measures the wall", c.opened}, {"Quillfeather helper", closed}] do
        helper =
          session!(Agents.get("helper"), %{
            kind: :helper,
            parent_session_id: c.session.id,
            project_id: project.id,
            title: title,
            domain: :personal
          })

        watched = Ontic.Helpers.Watcher.key(helper.id)
        {:ok, _} = Registry.register(Ontic.Runtime.Registry, watched, nil)
      end

      assert %{status: 200, body: body} = activity(c, "/activity")
      refute body =~ "Quillfeather"
      assert %{"helpers" => [%{"title" => "Measures the wall"}]} = Jason.decode!(body)
    end

    test "opens nothing of a thread that was in a closed project", c do
      {:ok, closed} =
        Projects.create(:owner, %{name: "Quillfeather", slug: "quillfeather", domain: :personal})

      {:ok, thread} = Threads.attach_project(c.thread, closed)
      {:ok, _back} = Threads.attach_project(thread, c.opened)

      for rest <- ["", "/activity", "/calls/c-0", "/work/w-1"],
          do: assert(activity(c, rest).status == 403, rest)
    end

    test "a link with less gets the steps no more", c do
      allow!(%{shared_projects: "files"})
      for rest <- ["/activity", "/calls/c-0"], do: assert(activity(c, rest).status == 403, rest)
      {run, _body} = turn(c)
      for field <- ~w(tally command pinned receipt), do: refute(is_map_key(run, field), field)
    end
  end

  test "has the lines too when every file is in the folder", c do
    wrote!(c, ["#{c.folder}/beds.md", "#{c.folder}/plans/wall.md"])
    {run, _body} = turn(c)
    assert %{"files" => ["beds.md", "plans/wall.md"], "count" => 2, "adds" => 2} = run["edited"]
  end
end
