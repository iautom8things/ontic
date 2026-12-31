defmodule OnticWeb.LinkedImportTest do
  # Import CLI session on /sessions for the linked machine annex. annex is this machine behind its
  # own peer routes, so both ends run and the same transcripts are read here and over the link.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.shell.req.linked_import"

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Domains, FleetStub, Instances, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Harness.History.Claude
  alias Ontic.Sessions.Session
  alias OnticWeb.{AgentEndpoint, LinkedCliSessions}

  @routes "/peer/v1/operator/cli_sessions"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
    root = Ontic.TestTmp.dir!("linked-import")
    n = System.unique_integer([:positive])

    homes =
      for kind <- [:work, :personal, :unmarked], into: %{} do
        {kind, {"#{kind}-#{n}", Path.join(root, "home-#{kind}")}}
      end

    File.mkdir_p!(Path.join([root, "profiles", "claude-profiles"]))
    profiles = for {_kind, {name, home}} <- homes, into: %{}, do: {name, %{"config_dir" => home}}

    File.write!(
      Path.join([root, "profiles", "claude-profiles", "config.json"]),
      Jason.encode!(%{"profiles" => profiles})
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: Path.join(root, "profiles"))
    Ontic.TestEnv.put(Ontic.Harness.Antigravity, home: Path.join(root, "gemini"))

    for kind <- [:work, :personal] do
      {:ok, _} = Domains.set_profile_domain(:owner, {:claude, elem(homes[kind], 0)}, kind)
    end

    %{root: root, homes: homes}
  end

  # A session that a CLI wrote on the login `kind`, in the folder `name`.
  defp cli!(c, kind, name, said) do
    {_profile, home} = c.homes[kind]
    cwd = Path.join([c.root, "code", name])
    File.mkdir_p!(cwd)
    id = Ecto.UUID.generate()
    path = Path.join([home, "projects", Claude.project_dir(cwd), id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    at = DateTime.to_iso8601(DateTime.utc_now())

    lines = [
      %{type: "user", uuid: Ecto.UUID.generate(), sessionId: id, cwd: cwd, timestamp: at}
      |> Map.put(:message, %{role: "user", content: said}),
      %{type: "assistant", uuid: Ecto.UUID.generate(), sessionId: id, timestamp: at}
      |> Map.put(:message, %{role: "assistant", content: [%{type: "text", text: "On it."}]})
    ]

    File.write!(path, Enum.map_join(lines, "\n", &Jason.encode!/1) <> "\n")
    %{id: id, path: path, cwd: cwd}
  end

  # annex, whose link to this machine serves `domains`.
  defp annex!(domains, caps \\ %{"cli_sessions" => true}) do
    test = self()
    link!(domains)
    snapshot = Map.put(FleetStub.snapshot(), "capabilities", caps)

    FleetStub.online!("annex", snapshot, fn conn ->
      send(test, {:asked, conn.method, conn.request_path})

      conn
      |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
      |> AgentEndpoint.call(AgentEndpoint.init([]))
    end)
  end

  defp link!(domains) do
    FleetStub.write_key!("homebox", "key-for-annex")
    entry = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp sheet!(conn) do
    {:ok, view, _html} = live(conn, ~p"/sessions?import=1")
    render_async(view, 5_000)
    view
  end

  defp on_annex!(conn) do
    view = sheet!(conn)
    pick(view, "annex")
    view
  end

  defp pick(view, machine) do
    view |> element("#import-cli-inspect-form") |> render_change(change(%{"machine" => machine}))
  end

  defp change(params), do: %{"import_cli" => params}

  defp search(view) do
    view |> element("#import-cli-search-there") |> render_click()
    render_async(view, 5_000)
  end

  defp prompts({:ok, found}), do: found.entries |> Enum.map(& &1.first_prompt) |> Enum.sort()

  test "annex is searched only when the owner asks, and its session opens there",
       %{conn: conn} = c do
    session = cli!(c, :work, "harbour", "Paint /srv/yard/harbour/crane.md")
    annex!([:work, :personal])
    view = on_annex!(conn)

    assert has_element?(view, "#import-cli-empty", "Search annex to see its CLI sessions.")
    refute has_element?(view, "#import-cli-list")
    refute has_element?(view, "#import-cli-refresh")
    refute_received {:asked, "GET", @routes}

    html = search(view)
    assert_received {:asked, "GET", @routes}
    assert has_element?(view, "#import-cli-row-0", "Paint crane.md")
    assert has_element?(view, "#import-cli-row-0", "harbour")
    refute html =~ c.root
    refute html =~ "/srv/yard"

    view |> element("#import-cli-open-0") |> render_click()
    {path, _flash} = assert_redirect(view, 5_000)
    assert "/instances/annex/chat/" <> id = path
    assert Threads.get(id).profile == elem(c.homes.work, 0)
    assert Repo.get_by!(Session, thread_id: id).external_path == session.path
  end

  test "a file or an id of annex is found there, goes to a project there and opens once",
       %{conn: conn} = c do
    {:ok, yard} = Projects.create(:owner, %{name: "Yard", domain: :work})
    session = cli!(c, :work, "quay", "Plan the quay")
    annex!([:work, :personal])

    for source <- [session.id, session.path] do
      view = on_annex!(conn)

      view
      |> form("#import-cli-inspect-form", change(%{"source" => source}))
      |> render_submit()

      render_async(view, 5_000)
      assert has_element?(view, "#import-cli-inspected", "Plan the quay")

      view
      |> element("#import-cli-inspect-form")
      |> render_change(change(%{"project_id" => yard.slug}))

      view |> element("#import-cli-open-inspected") |> render_click()
      {"/instances/annex/chat/" <> id, _flash} = assert_redirect(view, 5_000)
      assert Threads.get(id).project_id == yard.id
    end

    assert [_one] =
             Repo.all(from(s in Session, where: s.external_path == ^session.path))

    view = on_annex!(conn)

    view
    |> form("#import-cli-inspect-form", change(%{"source" => "no-such-id"}))
    |> render_submit()

    render_async(view, 5_000)
    assert has_element?(view, "#import-cli-error", "No CLI session matched that path or ID on")
  end

  test "a machine with both domains sends no session of a login without a mark", c do
    cli!(c, :unmarked, "attic", "Sort the attic")
    annex!([:work])
    assert {:ok, %{entries: []}} = LinkedCliSessions.ask_search("annex", :all)
  end

  test "on a machine for work alone a login without a mark is work", c do
    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work])
    {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})
    folder = Path.join([c.root, "code", "garden"])
    File.mkdir_p!(folder)
    {:ok, _} = Projects.update(:owner, garden, %{workdir: folder})

    unmarked = cli!(c, :unmarked, "attic", "Sort the attic")
    in_garden = cli!(c, :unmarked, "garden/shed", "Mend the shed")
    cli!(c, :personal, "roses", "Water the roses")

    annex!([:work])
    assert prompts(LinkedCliSessions.ask_search("annex", :all)) == ["Sort the attic"]
    assert {:ok, %{entries: [entry]}} = LinkedCliSessions.ask_find("annex", unmarked.id, "")
    assert {:error, _not_there} = LinkedCliSessions.ask_find("annex", in_garden.id, "")
    assert {:ok, _path} = attach(entry, "")
  end

  test "a link for one domain gets that domain's sessions alone", c do
    {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})
    folder = Path.join([c.root, "code", "garden"])
    File.mkdir_p!(folder)
    {:ok, _} = Projects.update(:owner, garden, %{workdir: folder})
    {:ok, yard} = Projects.create(:owner, %{name: "Yard", domain: :work})

    shown = cli!(c, :work, "harbour", "Paint the crane")
    mine = cli!(c, :personal, "roses", "Water the roses")
    unmarked = cli!(c, :unmarked, "attic", "Sort the attic")
    in_garden = cli!(c, :work, "garden/shed", "Mend the shed")
    taken = cli!(c, :work, "porch", "Sweep the porch")

    # Ontic knows this one from a thread of a personal project.
    {:ok, kept} =
      Ontic.ExternalSessions.Attach.attach(taken.path, project_id: garden.id, mode: :native)

    annex!([:work, :personal])
    assert length(prompts(LinkedCliSessions.ask_search("annex", :all))) == 5

    link!([:work])
    assert {:ok, found} = LinkedCliSessions.ask_search("annex", :all)
    assert prompts({:ok, found}) == ["Paint the crane"]
    assert found.projects |> Enum.map(& &1.name) |> Enum.member?("Yard")
    refute found.projects |> Enum.map(& &1.name) |> Enum.member?("Garden")
    assert {:ok, %{entries: []}} = LinkedCliSessions.ask_search("annex", :personal)

    none = LinkedCliSessions.ask_find("annex", "no-such-id", "")
    assert {:error, "No CLI session matched" <> _} = none

    for hidden <- [mine, unmarked, in_garden, taken],
        source <- [hidden.id, hidden.path],
        do: assert(LinkedCliSessions.ask_find("annex", source, "") == none)

    assert LinkedCliSessions.ask_find("annex", "/etc/hosts", "") == none
    assert {:ok, %{entries: [entry]}} = LinkedCliSessions.ask_find("annex", shown.path, "claude")

    # What the page here could never have been given does not open either.
    before = Repo.aggregate(Session, :count)
    for ref <- [mine.path, "", nil], do: assert({:error, _} = attach(%{ref: ref}, ""))
    ref = Phoenix.Token.encrypt(OnticWeb.Endpoint, "linked cli session", mine.path)
    assert attach(%{ref: ref}, "") == none
    assert {:error, "That project is not on" <> _} = attach(entry, garden.slug)
    assert Repo.aggregate(Session, :count) == before
    assert Threads.get(kept.id).project_id == garden.id

    assert {:ok, "/instances/annex/chat/" <> id} = attach(entry, yard.slug)
    assert Threads.get(id).project_id == yard.id
  end

  test "a handoff over a link for one domain does not start on a login of the other", c do
    session = cli!(c, :work, "harbour", "Paint the crane")
    annex!([:work])
    assert Threads.standalone_domain() == :personal
    assert {:ok, %{entries: [entry]}} = LinkedCliSessions.ask_find("annex", session.id, "")

    assert {:error, "Pick a project" <> _} =
             LinkedCliSessions.ask_attach("annex", entry, :handoff, "")

    assert {:ok, _path} = LinkedCliSessions.ask_attach("annex", entry, :native, "")
  end

  test "an older Ontic there says that it needs an update, and is not asked", %{conn: conn} = c do
    cli!(c, :work, "harbour", "Paint the crane")
    annex!([:work, :personal], %{})
    FleetStub.older!("annex")
    view = on_annex!(conn)
    assert has_element?(view, "#import-cli-note", "annex runs an older Ontic")
    assert has_element?(view, "#import-cli-search-there[disabled]")
    refute_received {:asked, "GET", @routes}

    # This machine's own sessions come back with it.
    pick(view, "")
    render_async(view, 5_000)
    refute has_element?(view, "#import-cli-note")
    assert has_element?(view, "#import-cli-row-0", "Paint the crane")
  end

  test "a machine that refuses the link has its sessions leave the sheet", %{conn: conn} = c do
    cli!(c, :work, "harbour", "Paint the crane")
    annex!([:work])
    view = on_annex!(conn)
    search(view)
    assert has_element?(view, "#import-cli-row-0", "Paint the crane")

    File.write!(Instances.peers_path(), "[]")
    html = search(view)
    assert has_element?(view, "#import-cli-error")
    refute html =~ "Paint the crane"
  end

  test "with no linked machine the sheet offers none", %{conn: conn} do
    refute conn |> sheet!() |> has_element?("#import-cli-machine")
  end

  defp attach(entry, project), do: LinkedCliSessions.ask_attach("annex", entry, :native, project)
end
