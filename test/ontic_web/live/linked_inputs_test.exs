Code.require_file("../../ontic/backfill/backfill_helper.exs", __DIR__)

defmodule OnticWeb.LinkedInputsTest do
  # The sessions and the sources that a backfill on the linked machine annex reads. annex is this
  # machine behind its own peer routes, so both ends run.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_inputs"

  import Ontic.BackfillHelper, only: [record: 3]
  import Phoenix.LiveViewTest

  alias Ontic.{Archive, Domains, FleetStub, Instances, Projects, Repo, Sources}
  alias Ontic.Backfill.SessionDiscovery
  alias Ontic.Evals.Question
  alias Ontic.Harness.History.Claude
  alias Ontic.Jobs.Backfill.ImportSessions
  alias Ontic.Repos.Catalog
  alias OnticWeb.{AgentEndpoint, LinkedBackfill}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.seed!()
    root = Ontic.TestTmp.dir!("linked-inputs")
    Ontic.TestEnv.put(SessionDiscovery, catalog_wait_ms: 0)
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: Path.join(root, "registry"))
    Ontic.TestEnv.put(Ontic.Harness.Antigravity, home: Path.join(root, "gemini"))

    n = System.unique_integer([:positive])
    repo = folder!(root, "pier", :work, "acme/pier-#{n}")
    logins = %{work: "wk-#{n}", personal: "home-#{n}"}
    registry = Path.join([root, "registry", "claude-profiles"])
    File.mkdir_p!(registry)

    profiles =
      for {domain, name} <- logins, into: %{} do
        {:ok, _login} = Domains.set_profile_domain(:owner, {:claude, name}, domain)
        {name, %{"config_dir" => Path.join(root, name)}}
      end

    File.write!(Path.join(registry, "config.json"), Jason.encode!(%{"profiles" => profiles}))
    session = &session!(Path.join(root, logins[&1]), repo)
    pier = project!("Pier", :work, %{repo_key: "acme/pier-#{n}"})

    %{root: root, pier: pier, work: session.(:work), home: session.(:personal), logins: logins}
  end

  defp project!(name, domain, more \\ %{}) do
    slug = "#{String.downcase(name)}-#{System.unique_integer([:positive])}"
    fields = Map.merge(%{slug: slug, name: name, domain: domain}, more)
    {:ok, project} = Projects.create(:owner, fields)
    project
  end

  # A repo of the domain, as the catalog has it.
  defp folder!(root, name, domain, key) do
    path = Path.join(root, name)
    File.mkdir_p!(path)

    :ok =
      Catalog.put_for_test(%{
        repo_key: key,
        remote_owner: "acme",
        basename: name,
        display_name: name,
        path: path,
        alternate_paths: [],
        domain: domain,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    path
  end

  # A settled session of two days ago in `repo`.
  defp session!(home, repo) do
    id = Ecto.UUID.generate()
    dir = Path.join([home, "projects", Claude.project_dir(repo)])
    File.mkdir_p!(dir)
    at = DateTime.add(DateTime.utc_now(), -2, :day)

    lines =
      for n <- 1..3 do
        said =
          record(n, "turn #{n} of #{id}", at: DateTime.add(at, n * 60), extra: %{"cwd" => repo})

        Jason.encode!(said) <> "\n"
      end

    path = Path.join(dir, id <> ".jsonl")
    File.write!(path, lines)
    File.touch!(path, System.os_time(:second) - 3_600)
    id
  end

  defp link!(domains) do
    FleetStub.write_key!("homebox", "key-for-annex")
    entry = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp annex!(project, domains \\ [:work, :personal], answer \\ & &1) do
    link!(domains)
    domain = to_string(project.domain)
    entry = %{"slug" => project.slug, "name" => project.name, "domain" => domain, "lead" => nil}
    caps = %{"project_backfill" => true}
    entry = Map.put(entry, "no_repo", true)
    snapshot = Map.merge(FleetStub.snapshot(), %{"leads" => [entry], "capabilities" => caps})

    FleetStub.online!("annex", snapshot, fn conn ->
      conn
      |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
      |> Plug.Conn.register_before_send(answer)
      |> AgentEndpoint.call(AgentEndpoint.init([]))
    end)
  end

  defp open!(conn, project, tab \\ "backfill") do
    {:ok, view, _html} = live(conn, "/instances/annex/projects/#{project.slug}?tab=#{tab}")
    settle(view)
    view
  end

  defp settle(view), do: for(_read <- 1..4, do: render_async(view, 5_000))

  defp press(view, selector) do
    view |> element(selector) |> render_click()
    settle(view)
  end

  defp add(view, value) do
    view |> form("#bf-source-form", source: %{value: value}) |> render_submit()
    settle(view)
  end

  defp read_again(view) do
    send(view.pid, :read_linked_backfill)
    settle(view)
  end

  defp act(project, step, params),
    do: LinkedBackfill.act("annex", project.slug, Map.put(params, "step", step))

  defp names(project) do
    list = Sources.proposed_list(project) || Sources.approved_list(project)
    for source <- (list && list.sources) || [], do: source["name"]
  end

  test "the sessions there are found, picked and imported from here", ctx do
    %{conn: conn, pier: pier, work: work, home: home} = ctx
    annex!(pier)
    view = open!(conn, pier)
    refute has_element?(view, "#linked-backfill-rest")
    refute has_element?(view, "#bf-sessions-elsewhere")
    assert has_element?(view, "#bf-sessions-lamp", "None imported")

    press(view, "#bf-scan")
    assert has_element?(view, "#bf-host-annex", "2 sessions")
    assert has_element?(view, "#bf-pick-claude-#{work}[checked]")
    assert has_element?(view, "#bf-s-claude-#{home}", "From a personal profile")
    refute render(view) =~ ctx.root

    press(view, "#bf-import")
    assert has_element?(view, "#bf-import-status", "Importing 1 of 1")

    [%{args: args} = job] = all_enqueued(worker: ImportSessions)
    assert [%{"session_id" => ^work}] = args["sessions"]
    assert :ok = ImportSessions.perform(job)
    Repo.update_all(Oban.Job, set: [state: "completed"])

    read_again(view)
    assert has_element?(view, "#bf-import-status", "Imported 1 session.")
    assert has_element?(view, "#bf-sessions-lamp", "1 imported")
    assert has_element?(view, "#bf-s-claude-#{work}", "Imported")
    refute has_element?(view, "#bf-pick-claude-#{work}")
    assert has_element?(view, "#bf-estimate", "1 session")
  end

  test "a session there opens as a thread there", %{conn: conn, pier: pier, work: work} do
    annex!(pier)
    view = open!(conn, pier)
    press(view, "#bf-scan")
    view |> element("#bf-open-thread-claude-#{work}") |> render_click()
    {path, _flash} = assert_redirect(view, 5_000)
    assert path =~ "/instances/annex/"
  end

  test "a link for one domain gets that machine's own sessions of its logins alone", ctx do
    %{conn: conn, pier: pier, work: work, home: home, logins: logins} = ctx
    annex!(pier, [:work])

    assert {:ok, [%{host: "annex", sessions: [%{session_id: ^work}]} = host]} =
             LinkedBackfill.scan("annex", pier.slug)

    assert host.skipped_ontic_sessions == 0

    view = open!(conn, pier)
    line = "Sessions of other machines are listed on annex."
    assert has_element?(view, "#bf-sessions-elsewhere", line)

    # A session of the other domain and one of another machine read the same.
    for {id, login, host} <- [{home, :personal, nil}, {work, :work, "elsewhere"}] do
      named = %{
        "host" => host,
        "harness" => "claude",
        "profile" => logins[login],
        "session_id" => id
      }

      assert {:error, "Those sessions are not there any more. Scan again."} =
               act(pier, "import", %{"sessions" => [named]})
    end

    assert all_enqueued(worker: ImportSessions) == []
  end

  test "a link for one domain hears of an import what it may see of it", ctx do
    %{pier: pier, work: work, home: home, logins: logins} = ctx
    garden = project!("Garden", :personal)
    path = Path.wildcard(Path.join([ctx.root, logins.work, "projects", "*", work <> ".jsonl"]))
    held = %{host: Instances.name(), harness: :claude, profile: logins.work, session_id: work}

    assert {:ok, _archive} =
             Archive.import(garden, path, append: true, sessions: [held], actor: :owner)

    sessions = [held, %{held | profile: logins.personal, session_id: home}]
    {:ok, job} = ImportSessions.enqueue(pier, sessions)
    annex!(pier, [:work])

    assert {:ok, %{inputs: %{importing?: true, import: %{total: 1}}}} =
             LinkedBackfill.read("annex", pier.slug)

    assert :ok = ImportSessions.perform(job)
    Repo.update_all(Oban.Job, set: [state: "completed"])

    assert {:ok, %{inputs: %{importing?: false, import: import}}} =
             LinkedBackfill.read("annex", pier.slug)

    assert %{imported: [], failed: [%{host: "annex", session_id: ^work, why: why}]} = import
    assert why == "Another project already holds this session."

    link!([:work, :personal])
    assert {:ok, %{inputs: %{import: import}}} = LinkedBackfill.read("annex", pier.slug)
    assert %{imported: [_one], failed: [%{why: "Garden already holds this session."}]} = import
  end

  test "a source there is added and removed from here, and a full path never comes back", ctx do
    %{conn: conn, pier: pier, root: root} = ctx
    notes = folder!(root, "pier-notes", :work, "acme/pier-notes")
    annex!(pier)
    view = open!(conn, pier)

    press(view, "#bf-kind-artifacts")
    add(view, "")
    assert has_element?(view, "#bf-source-error", "Type the folder's path.")
    add(view, Path.join(root, "nowhere"))
    assert has_element?(view, "#bf-source-error", "No folder at nowhere.")

    add(view, notes)
    refute has_element?(view, "#bf-source-error")
    assert has_element?(view, "#bf-source-0", "pier-notes")
    assert names(pier) == [notes]
    refute render(view) =~ root

    # A list that changed there meanwhile takes no step of the older one.
    assert {:error, "That is not there any more." <> _} =
             act(pier, "remove-source", %{"list" => Ecto.UUID.generate(), "i" => "0"})

    press(view, "#bf-remove-0")
    refute has_element?(view, "#bf-source-0")
    assert names(pier) == []
  end

  test "a link for one domain adds no folder of the other one and does not hear if it is there",
       ctx do
    %{pier: pier, root: root} = ctx
    letters = folder!(root, "letters", :personal, "acme/letters")
    annex!(pier, [:work])

    said =
      for path <- [letters, Path.join(root, "nowhere")], kind <- ~w(artifacts bw) do
        assert {:error, why} = act(pier, "add-source", %{"kind" => kind, "value" => path})
        why
      end

    assert Enum.uniq(said) == ["Add that folder on #{Instances.name()}."]
    assert names(pier) == []
  end

  test "a link for personal projects alone does not use the Slack login there" do
    garden = project!("Garden", :personal)
    annex!(garden, [:personal])
    assert {:ok, %{inputs: %{kinds: kinds}}} = LinkedBackfill.read("annex", garden.slug)
    assert kinds == ~w(bw artifacts)

    assert {:error, "That is not there any more." <> _} =
             act(garden, "add-source", %{"kind" => "slack", "value" => "#general"})
  end

  test "a question Ontic missed is added there, and it says when no PM got it", %{conn: conn} do
    quay = project!("Quay", :work, %{handover_from: "Ana"})
    annex!(quay)
    view = open!(conn, quay, "handover")
    assert has_element?(view, "#hs-missed-lamp", "Any time")
    refute has_element?(view, "#linked-handover-rest")
    # Nobody there could take the ask.
    refute has_element?(view, "#ask-pm-propose")

    view |> form("#missed-form", missed: %{text: "Who has the key?"}) |> render_change()
    view |> form("#missed-form", missed: %{text: "Who has the key?"}) |> render_submit()
    settle(view)

    assert %{text: "Who has the key?", missed: true} = Repo.get_by!(Question, project_id: quay.id)
    assert has_element?(view, "#hs-missed-lamp", "1 added")
    assert render(view) =~ "Added, but the PM did not get it: this project has no PM."
    refute has_element?(view, "#missed-text", "Who has the key?")
  end

  test "the PM there is asked for sources" do
    %{triage: triage} = Ontic.BackfillHelper.fresh_project!()
    annex!(triage)
    assert {:ok, %{inputs: %{ask?: true}}} = LinkedBackfill.read("annex", triage.slug)

    # No chat session starts in a test. A link for one domain does not hear why, only where to look.
    assert {:error, "The PM did not get your request: its chat session did not start." <> _} =
             act(triage, "ask-pm", %{})

    link!([:work])
    where = "The PM did not get your request: look at its thread on #{Instances.name()}."
    assert {:error, ^where} = act(triage, "ask-pm", %{})
  end

  test "an older Ontic there sends its run without the sessions and sources",
       %{conn: conn, pier: pier} do
    annex!(pier, [:work, :personal], fn conn ->
      case Jason.decode(conn.resp_body || "") do
        {:ok, %{"inputs" => _new} = body} ->
          %{conn | resp_body: body |> Map.delete("inputs") |> Jason.encode!()}

        _other ->
          conn
      end
    end)

    view = open!(conn, pier)
    assert has_element?(view, "#hs-backfill")
    refute has_element?(view, "#bf-sessions")
    line = "annex runs an older Ontic, so its sessions and sources are not shown."
    assert has_element?(view, "#linked-backfill-rest", line)
  end

  test "a machine that refuses takes the sessions off the page", %{conn: conn, pier: pier} do
    annex!(pier)
    view = open!(conn, pier)
    press(view, "#bf-scan")
    assert has_element?(view, "#bf-list")

    File.write!(Instances.peers_path(), "[]")
    press(view, "#bf-scan")
    assert has_element?(view, "#linked-backfill-failed")
    refute has_element?(view, "#bf-sessions")
  end
end
