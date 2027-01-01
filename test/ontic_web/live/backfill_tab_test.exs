Code.require_file("../../ontic/backfill/backfill_helper.exs", __DIR__)
Code.require_file("../../ontic/backfill/harness_sessions_helper.exs", __DIR__)

defmodule OnticWeb.BackfillTabTest do
  # The Backfill tab on a project with no handover: scan, pick and import
  # Claude sessions, add sources, and start the backfill only on Start.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [clean_secrets: 1, put_env: 2]

  alias Ontic.{Archive, Backfill, Domains, Instances, Projects, Repo, Sources}
  alias Ontic.Backfill.{Chunk, SessionDiscovery}
  alias Ontic.Harness.History.Claude
  alias Ontic.Jobs.Backfill.ImportSessions
  alias Ontic.Repos.Catalog
  alias OnticWeb.ProjectLive.Backfill, as: BackfillTab

  setup :register_and_log_in_owner
  setup :clean_secrets

  setup do
    %{triage: project} = fresh_project!()
    room!()
    put_env(Ontic.Backfill, extractor: Ontic.BackfillHelper.FakeExtractor)
    %{project: project, path: "/projects/" <> project.slug}
  end

  # The repo, a profile of the project's domain and one settled session of
  # it on this Mac.
  defp repo_world!(project) do
    domain = project.domain
    u = System.unique_integer([:positive])
    root = Ontic.TestTmp.dir!("bf-tab")
    Ontic.TestEnv.put(SessionDiscovery, catalog_wait_ms: 0)
    repo = Path.join(root, "harbor")
    File.mkdir_p!(repo)
    key = "acme/harbor-#{u}"
    {:ok, project} = Projects.update(:owner, project, %{repo_key: key})

    :ok =
      Catalog.put_for_test(%{
        repo_key: key,
        remote_owner: "acme",
        basename: "harbor",
        display_name: "harbor",
        path: repo,
        alternate_paths: [],
        domain: domain,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    profile = "wk-#{u}"
    home = Path.join(root, "home")
    File.mkdir_p!(Path.join([root, "registry", "claude-profiles"]))

    File.write!(
      Path.join([root, "registry", "claude-profiles", "config.json"]),
      Jason.encode!(%{"profiles" => %{profile => %{"config_dir" => home}}})
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: Path.join(root, "registry"))
    Ontic.TestEnv.put(Ontic.Harness.Antigravity, home: Path.join(root, "gemini"))
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, profile}, domain)

    id = Ecto.UUID.generate()
    dir = Path.join([home, "projects", Claude.project_dir(repo)])
    File.mkdir_p!(dir)
    at = DateTime.add(DateTime.utc_now(), -2, :day)

    lines =
      for n <- 1..3,
          do: record(n, "turn #{n}", at: DateTime.add(at, n * 60), extra: %{"cwd" => repo})

    path = Path.join(dir, id <> ".jsonl")
    File.write!(path, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
    File.touch!(path, System.os_time(:second) - 3_600)
    %{project: project, session_id: id, root: root, repo: repo, path: path}
  end

  @tag spec: "ontic.repo_backfill.tab"
  test "a project with no handover has a Backfill tab, a handover project keeps its Handover tab",
       %{conn: conn, path: path} do
    {:ok, view, _} = live(conn, path)
    assert has_element?(view, "#tab-backfill")
    refute has_element?(view, "#tab-handover")

    %{triage: handover} = fresh_project!(handover_from: "triage-chief")
    {:ok, view, _} = live(conn, "/projects/#{handover.slug}?tab=handover")
    render_async(view)
    assert has_element?(view, "#tab-handover[aria-selected=true]")
    refute has_element?(view, "#tab-backfill")
    assert has_element?(view, "#hs-questions")
  end

  @tag spec: "ontic.repo_backfill.sources"
  test "a Slack channel is found by name through mcpd and saved with its id, and Start is the only start",
       %{conn: conn, project: project, path: path} do
    test = self()
    put_env(Ontic.Identity, display_name: "Rae")

    put_env(Ontic.BackfillHelper.FakeMcpd,
      test: test,
      answer: fn "slack_channels_list", _args ->
        {:ok,
         "conversations.list — count=2\nC0LSH0YG5\t#random\tpublic_channel\tmembers=1\nC0LSLFMU2\t#general\tpublic_channel\tmembers=3\n"}
      end
    )

    put_env(Ontic.Mcpd.Client, impl: Ontic.BackfillHelper.FakeMcpd)
    {:ok, view, _} = live(conn, path <> "?tab=backfill")
    render_async(view)
    assert has_element?(view, "#bf-slack-note", "Reads the newest 1,000 messages per channel.")
    assert has_element?(view, "#bf-kind-jira")

    view |> form("#bf-source-form", source: %{value: "#nowhere"}) |> render_submit()
    render_async(view)
    assert has_element?(view, "#bf-source-error", "No Slack channel matches #nowhere")

    view |> form("#bf-source-form", source: %{value: "General"}) |> render_submit()
    render_async(view)
    assert has_element?(view, "#bf-source-0", "#general")

    assert %{sources: [%{"kind" => "slack", "id" => "C0LSLFMU2", "name" => "#general"}]} =
             Sources.proposed_list(project)

    # An id or a link finds the same channel.
    for typed <- ["C0LSLFMU2", "https://acme.slack.com/archives/C0LSLFMU2/p1"] do
      assert {:ok, %{"id" => "C0LSLFMU2", "name" => "#general", "reason" => "Added by Rae"}} =
               BackfillTab.resolve_slack(typed)
    end

    assert Backfill.run_for(project) == nil

    # Start approves the waiting list and starts the one run.
    view |> element("#bf-start") |> render_click()
    assert Sources.approved_list(project)
    assert Backfill.run_for(project)
    assert has_element?(view, "#sources-locked")
  end

  # A repo the catalog knows, off the bw board list.
  defp unlisted_repo!(domain) do
    repo = Path.join(Ontic.TestTmp.dir!("bf-board"), "notes")
    File.mkdir_p!(repo)

    :ok =
      Catalog.put_for_test(%{
        repo_key: "acme/notes-#{System.unique_integer([:positive])}",
        remote_owner: "acme",
        basename: "notes",
        display_name: "notes",
        path: repo,
        alternate_paths: [],
        domain: domain,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    repo
  end

  @tag spec: "ontic.repo_backfill.sources"
  test "a personal project offers no Jira, and a board of the other domain is refused", %{
    conn: conn,
    path: path
  } do
    {:ok, personal} =
      Projects.create(:owner, %{
        name: "Diary",
        slug: "diary-#{System.unique_integer([:positive])}",
        domain: :personal
      })

    {:ok, view, _} = live(conn, "/projects/#{personal.slug}?tab=backfill")
    render_async(view)
    refute has_element?(view, "#bf-kind-jira")

    view |> element("#bf-kind-bw") |> render_click()
    view |> form("#bf-source-form", source: %{value: unlisted_repo!(:work)}) |> render_submit()

    assert has_element?(
             view,
             "#bf-source-error",
             "That is a work board, and this is a personal project."
           )

    view |> element("#bf-kind-artifacts") |> render_click()
    view |> form("#bf-source-form", source: %{value: "/nowhere/at/all"}) |> render_submit()
    assert has_element?(view, "#bf-source-error", "No folder at /nowhere/at/all.")
    assert Sources.proposed_list(personal) == nil

    # A work project refuses a personal repo the catalog knows, though no
    # board list names it.
    {:ok, view, _} = live(conn, path <> "?tab=backfill")
    render_async(view)
    view |> element("#bf-kind-bw") |> render_click()

    view
    |> form("#bf-source-form", source: %{value: unlisted_repo!(:personal)})
    |> render_submit()

    assert has_element?(
             view,
             "#bf-source-error",
             "That is a personal board, and this is a work project."
           )
  end

  @tag spec: ["ontic.repo_backfill.tab", "ontic.repo_backfill.harness_discovery"]
  test "the scan lists every harness's sessions with its mark, and a filter shows one harness",
       %{conn: conn, project: project} do
    %{project: project, session_id: claude, root: root, repo: repo, path: claude_path} =
      repo_world!(project)

    home =
      Ontic.HarnessSessionsHelper.profile!(
        Path.join(root, "registry"),
        :codex,
        "cx-tab",
        Path.join(root, "codex"),
        project.domain
      )

    # Only a session of the last 90 days is picked, so its words are from now.
    now = DateTime.to_iso8601(DateTime.utc_now())

    lines =
      for line <- Ontic.HarnessSessionsHelper.codex_turn("Why?"), do: %{line | "timestamp" => now}

    {codex, _} = Ontic.HarnessSessionsHelper.codex_rollout!(home, repo, lines: lines)
    {:ok, view, _} = live(conn, "/projects/#{project.slug}?tab=backfill")
    render_async(view)
    assert has_element?(view, "#bf-sessions-lead [data-harness=codex]")

    view |> element("#bf-scan") |> render_click()
    render_async(view)
    assert has_element?(view, "#bf-pick-claude-#{claude}[checked]")
    assert has_element?(view, "#bf-pick-codex-#{codex}[checked]")
    assert has_element?(view, "#bf-s-codex-#{codex} [data-harness=codex]")

    # Each harness option wears its mark; All wears none.
    assert has_element?(view, "#bf-harness-claude [data-harness=claude]")
    assert has_element?(view, "#bf-harness-codex [data-harness=codex]")
    refute has_element?(view, "#bf-harness-all [data-harness]")
    refute has_element?(view, "#bf-filtered")

    view |> element("#bf-harness-codex") |> render_click()
    assert has_element?(view, "#bf-harness-codex[aria-checked=true]")
    assert has_element?(view, "#bf-s-codex-#{codex}")
    refute has_element?(view, "#bf-s-claude-#{claude}")

    # The filter says what it hides, picks included.
    assert has_element?(view, "#bf-filtered", "Showing 1 of 2 sessions.")
    assert has_element?(view, "#bf-filtered", "1 picked session this filter hides")

    # Import takes both picks, whatever the filter shows.
    assert has_element?(view, "#bf-import", "Import 2 sessions")
    view |> element("#bf-import") |> render_click()
    assert [job] = all_enqueued(worker: ImportSessions)

    assert Enum.sort(Enum.map(job.args["sessions"], & &1["harness"])) == ["claude", "codex"]

    # A rescan that finds one harness hides the filter, so it goes back to All.
    File.rm!(claude_path)
    view |> element("#bf-scan") |> render_click()
    render_async(view)
    assert has_element?(view, "#bf-s-codex-#{codex}")
    refute has_element?(view, "#bf-harness")
    refute has_element?(view, "#bf-filtered")
  end

  @tag spec: ["ontic.repo_backfill.incremental", "ontic.repo_backfill.source_refresh"]
  test "after a done run, new sessions and sources wait for Backfill new inputs", %{
    conn: conn,
    project: project,
    path: path
  } do
    a = Path.join(Ontic.Paths.downloads_dir(), "a.jsonl")
    File.mkdir_p!(Path.dirname(a))
    File.write!(a, Jason.encode!(record(1, "the poller runs every 15 minutes")) <> "\n")
    s = fn id -> [%{host: Instances.name(), harness: :claude, profile: "p", session_id: id}] end
    {:ok, _} = Archive.import(project, [a], append: true, sessions: s.("s-a"))
    read = notes!()
    approved_sources!(project, [%{"kind" => "artifacts", "name" => read, "reason" => "Notes"}])
    _run = started_run!(project)
    drain!()

    b = Path.join(Ontic.Paths.downloads_dir(), "b.jsonl")
    File.write!(b, Jason.encode!(record(2, "the poller backs off")) <> "\n")
    {:ok, _} = Archive.import(project, [b], append: true, sessions: s.("s-b"))

    {:ok, view, _} = live(conn, path <> "?tab=backfill")
    render_async(view)
    refute has_element?(view, "#bf-fresh")
    assert has_element?(view, "#bf-continue", "Backfill 1 new session")
    # The step's lamp names what waits, not the last pass's Done.
    assert has_element?(view, "#hs-backfill-lamp[data-lamp=quiet]", "1 new ready")
    refute has_element?(view, "#hs-backfill-lamp", "Done")
    assert has_element?(view, "#backfill-done", "The last pass finished at")
    assert has_element?(view, "#bf-read-0", "Read")
    assert has_element?(view, "#bf-remove-0")

    # A new source joins the list beside the read one.
    view |> element("#bf-kind-artifacts") |> render_click()
    view |> form("#bf-source-form", source: %{value: notes!()}) |> render_submit()
    assert has_element?(view, "#bf-remove-1")
    assert has_element?(view, "#bf-continue", "Backfill 1 new session and 1 new source")

    # Removing it again leaves the approved list and no proposal to approve.
    proposed = Sources.proposed_list(project)
    view |> element("#bf-remove-1") |> render_click()
    assert Sources.proposed_list(project) == nil
    assert %{status: :settled} = Ontic.Pending.get(proposed.item_id)
    assert [%{"name" => ^read}] = Sources.approved_list(project).sources
    assert has_element?(view, "#bf-continue", "Backfill 1 new session")
    refute has_element?(view, "#bf-continue", "source")

    view |> form("#bf-source-form", source: %{value: notes!()}) |> render_submit()
    assert has_element?(view, "#bf-remove-1")

    # The switch adds the source it already read to the pass.
    assert has_element?(view, "#bf-refresh[aria-checked=false]")
    view |> element("#bf-refresh") |> render_click()
    assert has_element?(view, "#bf-refresh[aria-checked=true]")

    view |> element("#bf-continue") |> render_click()
    assert %{status: :starting} = run = Backfill.run_for(project)

    assert %{status: :pending} =
             Repo.get_by!(Chunk, run_id: run.id, source: :artifacts, target: read, n: 1)

    assert Sources.proposed_list(project) == nil
    assert has_element?(view, "#bf-sessions-locked")
    assert has_element?(view, "#sources-locked")
  end

  @tag spec: ["ontic.repo_backfill.tab", "ontic.repo_backfill.grown_tail"]
  test "a grown session can be picked for its new part, and a rescan clears a filter that hides everything",
       %{conn: conn, project: project} do
    %{project: project, session_id: id, repo: repo, path: path} = repo_world!(project)
    params = %{repo_key: project.repo_key, workdir: nil, domain: project.domain}
    {:ok, %{sessions: [found]}} = SessionDiscovery.discover(params)
    {:ok, _} = Archive.import(project, [path], append: true, sessions: [found])

    grown = Jason.encode!(record(4, "turn 4", extra: %{"cwd" => repo})) <> "\n"
    File.write!(path, File.read!(path) <> grown)
    File.touch!(path, System.os_time(:second) - 3_600)

    {:ok, view, _} = live(conn, "/projects/#{project.slug}?tab=backfill")
    render_async(view)
    # A filter on a harness the next scan does not find goes back to All.
    render_hook(view, "bf-harness", %{"harness" => "grok"})
    view |> element("#bf-scan") |> render_click()
    render_async(view)

    assert has_element?(view, "#bf-s-claude-#{id}")
    assert has_element?(view, "#bf-grew-claude-#{id} [data-lamp=quiet]", "Grew by")
    assert has_element?(view, "#bf-pick-claude-#{id}")
    refute has_element?(view, "#bf-pick-claude-#{id}[checked]")
    refute has_element?(view, "#bf-glyph-claude-#{id}")

    view |> element("#bf-pick-claude-#{id}") |> render_click()
    view |> element("#bf-import") |> render_click()
    assert [job] = all_enqueued(worker: ImportSessions)
    assert :ok = perform_job(ImportSessions, job.args)
    assert %{files: [_, _] = files} = Archive.for_project(project)
    assert Enum.any?(files, &(&1.name =~ "__claude__#{found.profile}__#{id}__from"))
  end

  @tag spec: "ontic.repo_backfill.queue_fairness"
  test "a run waiting behind another project's backfill says so instead of Running", %{
    conn: conn,
    project: project,
    path: path
  } do
    {:ok, cedar} =
      Projects.create(:owner, %{
        name: "Cedar",
        slug: "cedar-#{System.unique_integer([:positive])}",
        domain: :work
      })

    chunk!(run!(cedar), :archive, 0, [{uuid(1), ~U[2026-11-20 09:00:00Z]}], status: :running)
    approved_sources!(project)
    run = run!(project)
    chunk!(run, :artifacts, 0, [], status: :pending, target: notes!())

    {:ok, view, _} = live(conn, path <> "?tab=backfill")
    render_async(view)
    assert has_element?(view, "#hs-backfill-lamp[data-lamp=quiet]", "Queued behind Cedar")
    refute has_element?(view, "#hs-backfill-lamp", "Running")

    assert has_element?(
             view,
             "#backfill-queued",
             "Waiting for a backfill slot while Cedar finishes its current parts."
           )

    # Sessions and sources stay open, with no reading claim.
    assert has_element?(view, "#bf-sessions[data-state=active]")
    assert has_element?(view, "#bf-sessions-lamp[data-lamp=quiet]", "None imported")

    assert has_element?(
             view,
             "#bf-sessions-locked",
             "Queued. What you import now is for the next pass."
           )

    assert has_element?(view, "#bf-remove-0")
    assert has_element?(view, "#hs-sources-lamp[data-lamp=quiet]", "1 added")

    assert has_element?(
             view,
             "#sources-locked",
             "Queued for backfill. What you change now is for the next pass."
           )

    refute has_element?(view, "#sources-locked", "reading")
  end

  test "Open as thread attaches a discovered CLI session and navigates to its chat thread", %{
    conn: conn,
    project: project
  } do
    %{project: project, session_id: id} = repo_world!(project)

    {:ok, view, _} = live(conn, "/projects/#{project.slug}?tab=backfill")
    render_async(view)
    view |> element("#bf-scan") |> render_click()
    render_async(view)

    assert has_element?(view, "#bf-open-thread-claude-#{id}", "Open as thread")

    assert {:error, {:live_redirect, %{to: "/chat/" <> thread_id}}} =
             view |> element("#bf-open-thread-claude-#{id}") |> render_click()

    thread = Ontic.Threads.get(thread_id)
    assert thread != nil
    assert thread.project_id == project.id
    assert thread.harness == :claude
  end

  @tag spec: "ontic.backfill.stopped_merge_retries"
  test "a merge that stopped offers Retry, which starts it again", %{
    conn: conn,
    project: project,
    path: path
  } do
    run = run!(project)
    system!(fn -> run |> Ecto.Changeset.change(status: :merging) |> Repo.update!() end)

    {:ok, view, _html} = live(conn, path <> "?tab=backfill")
    render_async(view)
    assert has_element?(view, "#backfill-error", "Ontic stopped before it added every fact.")
    assert has_element?(view, "#hs-backfill-lamp", "Your call")

    view |> element("#retry-merge", "Retry") |> render_click()
    refute has_element?(view, "#backfill-error")
    assert_enqueued(worker: Ontic.Jobs.Backfill.Merge, args: %{"run_id" => run.id})
  end
end
