defmodule OnticWeb.Peer.WorkLinkPrivacyTest do
  # What another machine learns over a link for one domain of a thread that was in a project of the
  # other one, that an agent of the other one runs, and of the folders here.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.one_domain_link"

  import Ontic.ClaudeTranscript

  alias Ontic.{Agents, FleetStub, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Sessions.Session

  @key "over-there"

  setup do
    ToolsHelpers.clean_secrets(%{})
    FleetStub.use_stub!(heartbeat_ms: 50)
    FleetStub.write_key!("annex", @key)
    link!(["work"])
    work = project!("Harbor", :work)
    home = project!("Garden", :personal)
    agent = agent!("Dockhand", work)
    {:ok, work} = Projects.update(:owner, work, %{lead_agent_id: agent.id})
    {:ok, thread} = Threads.create(work, %{title: "Crane slots"}, by: :owner)
    start = DateTime.add(DateTime.utc_now(), -1, :day)
    %{thread: thread, agent: agent, work: work, home: home, start: start}
  end

  defp link!(domains) do
    path = Ontic.Instances.peers_path()
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp project!(name, domain) do
    slug = "#{String.downcase(name)}-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})
    project
  end

  defp agent!(name, project) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: String.downcase(name),
        name: name,
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    agent
  end

  # A transcript in which the owner wrote each text at its hour.
  defp transcript!(c, texts),
    do: write!(for({hour, text} <- texts, do: prompt(text, at(c, hour))))

  defp at(c, hour), do: DateTime.to_iso8601(time(c, hour))
  defp time(c, hour), do: DateTime.add(c.start, hour, :hour)

  defp session!(c, hour, {id, pointer}, attrs \\ %{}) do
    Repo.insert!(
      struct!(
        %Session{
          kind: :chat,
          agent_id: c.agent.id,
          agent_version_id: Agents.current_version(c.agent).id,
          project_id: c.work.id,
          thread_id: c.thread.id,
          domain: :work,
          harness: :claude,
          model: "claude-opus",
          profile: "work",
          status: :ended,
          end_reason: :idle,
          started_at: time(c, hour),
          harness_session_id: id,
          pointer: pointer
        },
        attrs
      )
    )
  end

  defp call(method, path, params \\ nil) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{@key}")
    |> dispatch(OnticWeb.AgentEndpoint, method, path, params)
  end

  defp find(text) do
    %{"hits" => hits, "failed" => 0} =
      :get |> call("/peer/v1/messages?q=#{text}") |> json_response(200)

    hits
  end

  defp said(text), do: for(hit <- find(text), do: hit["snippet"])

  describe "what was said before a thread moved between the domains" do
    test "in a session of its own is found from the other project's side alone", c do
      session!(c, 0, transcript!(c, [{0, "The wombat likes roses"}]), %{project_id: c.home.id})
      session!(c, 2, transcript!(c, [{2, "The wombat books a crane"}]))

      assert said("wombat") == ["The wombat books a crane"]

      # A thread with no project now was in one all the same.
      c.thread |> Ecto.Changeset.change(project_id: nil) |> Repo.update!()
      assert said("wombat") == ["The wombat books a crane"]

      assert said("roses") == []
      link!(["work", "personal"])
      assert said("roses") == ["The wombat likes roses"]
    end

    test "is not shown as what the owner asked before a reply", c do
      store = {id, %{"store" => path}} = transcript!(c, [{0, "The wombat likes roses"}])
      reply = Ontic.ClaudeTranscript.said("m-1", "The wombat books a crane", at(c, 2))
      File.write!(path, Jason.encode!(reply) <> "\n", [:append])
      session!(c, 0, store, %{project_id: c.home.id})
      session!(c, 1, {id, elem(store, 1)})

      assert [%{"text" => "The wombat books a crane", "asked" => nil}] = find("wombat")
    end

    test "is not among the conversations a search counts", c do
      session!(c, 0, transcript!(c, [{0, "The wombat books a crane"}]))
      session!(c, 2, transcript!(c, [{2, "The wombat likes roses"}]), %{project_id: c.home.id})

      # The first of two is passed over, and of one that leaves none.
      after_one = fn ->
        :get |> call("/peer/v1/messages?q=wombat&from=1") |> json_response(200) |> Map.get("hits")
      end

      assert after_one.() == []
      link!(["work", "personal"])
      assert [%{"snippet" => "The wombat books a crane"}] = after_one.()
    end

    test "in another project of the link's domain is found, but not on a login of the other", c do
      other = project!("Quay", :work)
      store = transcript!(c, [{0, "The wombat books a crane"}])
      session = session!(c, 0, store, %{project_id: other.id})
      assert said("wombat") == ["The wombat books a crane"]

      session |> Ecto.Changeset.change(domain: :personal) |> Repo.update!()
      assert said("wombat") == []
    end

    test "in a login of the other domain, with no project, stays here", c do
      session!(c, 0, transcript!(c, [{0, "The wombat likes roses"}]), %{
        project_id: nil,
        domain: :personal
      })

      assert said("wombat") == []
    end

    test "stays here in a conversation that came along, and the rest is found", c do
      store =
        transcript!(c, [
          {0, "The wombat likes roses"},
          {2, "The wombat books a crane"},
          {4, "The wombat and the badger plant tulips"}
        ])

      before = session!(c, 0, store, %{project_id: c.home.id})
      moved = session!(c, 2, store, %{parent_session_id: before.id})
      assert said("roses") == []
      assert "The wombat books a crane" in said("crane")

      # It went back to the garden after that, and what was said there stays too.
      session!(c, 4, store, %{project_id: c.home.id, parent_session_id: moved.id})
      assert said("tulips") == []
      assert said("wombat") == ["The wombat books a crane"]

      link!(["work", "personal"])
      assert [_ | _] = find("roses")
      assert [_ | _] = find("tulips")
    end

    test "stays here when the harness went on in a file of its own", c do
      old = [{0, "The wombat likes roses"}]
      before = session!(c, 0, transcript!(c, old), %{project_id: c.home.id})
      went_on = transcript!(c, old ++ [{2, "The wombat books a crane"}])
      session!(c, 2, went_on, %{parent_session_id: before.id})

      assert said("roses") == []
      assert said("wombat") == ["The wombat books a crane"]
    end
  end

  describe "an agent whose own project is of the other domain" do
    setup c do
      %{agent: agent!("Quillfeather", c.home)}
    end

    test "goes unnamed in a hit, and the thread by its title or its project", c do
      c.thread |> Ecto.Changeset.change(agent_id: c.agent.id) |> Repo.update!()
      session!(c, 0, transcript!(c, [{0, "The wombat books a crane"}]))

      assert [%{"name" => "Crane slots", "agent" => "Another agent"} = hit] = find("wombat")
      assert hit["id"] == c.thread.id
      refute inspect(hit) =~ ~r/quillfeather/i

      c.thread |> Repo.reload!() |> Ecto.Changeset.change(title: nil) |> Repo.update!()
      assert [%{"name" => "Harbor", "agent" => "Another agent"}] = find("wombat")

      link!(["work", "personal"])
      assert [%{"name" => "Quillfeather", "agent" => "Quillfeather"}] = find("wombat")
    end

    test "goes unnamed in a hit of its own chat, which opens as a session", c do
      %{id: id} =
        session!(c, 0, transcript!(c, [{0, "The wombat books a crane"}]), %{thread_id: nil})

      assert [%{"name" => "Another agent", "place" => "session", "id" => ^id} = hit] =
               find("wombat")

      refute inspect(hit) =~ ~r/quillfeather/i
      assert :get |> call("/peer/v1/sessions/#{id}") |> json_response(200)

      link!(["work", "personal"])
      assert [%{"place" => "chat", "id" => "quillfeather"}] = find("wombat")
    end

    test "goes unnamed on the page of a session, which has no way into its own chat", c do
      store = transcript!(c, [{0, "The wombat books a crane"}])
      threaded = session!(c, 0, store)
      own = session!(c, 1, store, %{thread_id: nil})

      asked = %{
        kind: :helper,
        thread_id: nil,
        title: "Count",
        harness_session_id: "h"
      }

      helper = session!(c, 2, store, Map.put(asked, :parent_session_id, own.id))

      read = fn session ->
        :get |> call("/peer/v1/sessions/#{session.id}") |> json_response(200)
      end

      thread = c.thread.id

      assert %{"name" => "Another agent", "agent" => nil, "thread" => ^thread} =
               page = read.(threaded)

      refute inspect(page) =~ ~r/quillfeather/i

      assert %{"name" => "Another agent", "thread" => nil, "way" => nil} = page = read.(own)
      refute inspect(page) =~ ~r/quillfeather/i
      assert %{"asker" => %{"name" => "Another agent", "thread" => nil}} = page = read.(helper)
      refute inspect(page) =~ ~r/quillfeather/i

      go_on = "/peer/v1/operator/sessions/#{own.id}/continue"
      assert :post |> call(go_on, %{}) |> json_response(404)

      link!(["work", "personal"])
      assert %{"name" => "Quillfeather", "agent" => "Quillfeather"} = read.(own)
      assert %{"asker" => %{"name" => "Quillfeather"}} = read.(helper)
    end
  end

  test "a login that the link may not use has no name on the page of a session", c do
    session = session!(c, 0, transcript!(c, [{0, "Hello"}]), %{profile: "my-garden"})
    read = fn -> :get |> call("/peer/v1/sessions/#{session.id}") |> json_response(200) end
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "my-garden"}, :personal)
    assert %{"profile" => nil, "domain" => nil} = read.()
    link!(["work", "personal"])
    assert %{"profile" => "my-garden"} = read.()
  end

  test "an agent of the link's domain keeps its name", c do
    session!(c, 0, transcript!(c, [{0, "The wombat books a crane"}]))
    assert [%{"name" => "Crane slots", "agent" => name}] = find("wombat")
    assert name == c.agent.name
  end

  describe "a folder here" do
    setup c do
      root = Ontic.TestTmp.dir!("secret-shelf")
      folder = Path.join(root, "cranes")
      File.mkdir_p!(folder)
      c.thread |> Ecto.Changeset.change(folder: folder) |> Repo.update!()
      session!(c, 0, transcript!(c, [{0, "Hello"}]), %{cwd: folder})
      %{folder: folder, root: root, url: "/peer/v1/operator/threads/#{c.thread.id}"}
    end

    test "goes by its name on the page", c do
      %{"thread" => thread} = page = :get |> call(c.url) |> json_response(200)
      assert %{"cwd" => nil, "folder" => "cranes", "record" => %{"folder" => "cranes"}} = thread
      refute Jason.encode!(page) =~ c.root

      link!(["work", "personal"])
      assert %{"cwd" => cwd} = json_response(call(:get, c.url), 200)["thread"]
      assert cwd == c.folder
    end

    test "goes by its name in what a move says", c do
      error = "fatal: '#{c.folder}/tree' is taken, see https://example.com/a/b"

      c.thread
      |> Repo.reload!()
      |> Ecto.Changeset.change(
        worktree_error: error,
        carry_from_id: Threads.Place.last(c.thread).id,
        away: %{"state" => "failed", "instance" => "annex", "words" => "No #{c.folder} there."}
      )
      |> Repo.update!()

      body = call(:get, c.url).resp_body
      refute body =~ c.root
      assert body =~ "No cranes there."

      c.thread |> Repo.reload!() |> Ecto.Changeset.change(away: nil) |> Repo.update!()
      body = call(:get, c.url).resp_body
      refute body =~ c.root
      assert body =~ "'tree' is taken, see https://example.com/a/b"
    end

    test "is picked in the place menu by a name that tells no path", c do
      act = &(:post |> call("#{c.url}/act/#{&1}", &2) |> json_response(&3))
      {:ok, work} = Projects.update(:owner, c.work, %{workdir: c.root})

      place = act.("place", %{}, 200)
      assert %{"name" => "cranes", "own" => false, "path" => "" <> _ = now} = place
      refute Jason.encode!(place) =~ c.root

      %{"folders" => [%{"path" => pick, "name" => name}]} =
        folders = act.("place_folders", %{"project" => work.id}, 200)

      refute Jason.encode!(folders) =~ c.root
      assert name == Path.basename(c.root)
      refute pick == now

      # The folder it is in leaves nothing behind, and the other one takes it.
      assert %{"notes" => []} = act.("place_left", %{"project" => work.id, "path" => now}, 200)
      params = %{"project" => work.id, "path" => pick}
      assert %{"record" => %{"folder" => ^name}} = act.("place_go", params, 200)
      assert Repo.reload!(c.thread).folder == c.root

      # One they typed reads back as they typed it, and one that is gone by its name.
      typed = %{"project" => work.id, "path" => "/nowhere/x"}
      assert %{"error" => "There is no folder at /nowhere/x" <> _} = act.("place_go", typed, 422)
      File.rm_rf!(c.root)
      assert %{"error" => words} = act.("place_go", %{"project" => work.id}, 422)
      assert words =~ name
      refute words =~ c.root

      made_up = %{"project" => work.id, "path" => "folder:none"}
      assert %{"error" => "That folder" <> _} = act.("place_go", made_up, 422)
    end
  end
end
