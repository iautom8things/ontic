Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.Peer.ReadControllerTest do
  # What /peer/v1 tells a peer: the snapshot's 256 KiB ceiling, the event
  # stream's ready, heartbeat and coalesced ticks, and a ticket read that
  # opens nothing.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_platform

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [put_env: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Attention, FleetStreamAdapter, FleetStub, Repo}
  alias Ontic.Fleet.Peer
  alias Ontic.Fleet.Transport.SshTunnel
  alias Ontic.Harness.History.Claude, as: History
  alias Ontic.Ops.{HostLoad, HostTelemetry}
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.Peer.ReadController

  defmodule ShowOnly do
    # A bw that answers `show` for bw-7 and nothing else.
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(args) do
      if owner = Ontic.Env.get(Ontic.Bw)[:test_owner], do: send(owner, {:bw_command, args})
      answer(args)
    end

    defp answer(["-C", _board, "show", "bw-7", "--json"]),
      do:
        {:ok,
         Jason.encode!(%{
           "id" => "bw-7",
           "title" => "Fix the tunnel",
           "description" => "Why it drops.",
           "status" => "open"
         })}

    defp answer(["-C", _board, "show", "bw-broken", "--json"]),
      do: {:error, "fatal: unreadable packfile"}

    defp answer(["-C", _board, "show", id, "--json"]),
      do: {:error, ~s|bw show failed (exit 1): error: no issue found matching "#{id}"|}

    defp answer(_args), do: {:error, "not in this test"}

    @impl Ontic.Bw
    def url(_board, _id), do: :bare
  end

  setup do
    FleetStub.use_stub!(heartbeat_ms: 40)
    FleetStub.write_key!("annex", "operator-key-for-tests")
    FleetStub.link!("annex")
    :ok
  end

  defp read(path, etag \\ nil) do
    conn = build_conn()

    if(etag, do: put_req_header(conn, "if-none-match", etag), else: conn)
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer operator-key-for-tests")
    |> dispatch(OnticWeb.AgentEndpoint, :get, path, nil)
  end

  defp worker(n, state, minutes_ago) do
    %{
      "ref" => "bw-#{n}",
      "title" => String.duplicate("t", 900),
      "state" => state,
      "at" => DateTime.add(~U[2026-12-09 12:00:00Z], -minutes_ago, :minute)
    }
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "messages answers what was said here in the domains the key serves only" do
    s = Ontic.ToolsHelpers.seed!()
    stamp = DateTime.to_iso8601(DateTime.utc_now())
    said = Ontic.ClaudeTranscript.said("m-1", "The wombat poller backs off.", stamp)
    asked = Ontic.ClaudeTranscript.prompt("Why so slow?", stamp)
    {id, pointer} = Ontic.ClaudeTranscript.write!([asked, said])

    session =
      Ontic.ToolsHelpers.session!(s.pm, %{
        harness: :claude,
        harness_session_id: id,
        pointer: pointer,
        domain: :work
      })

    peers = Path.join(Ontic.Paths.config_dir(), "peers.json")

    serves = fn domains ->
      peer = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
      File.write!(peers, Jason.encode!([peer]))
    end

    serves.(["work"])

    assert %{"hits" => [hit], "left" => 0} =
             json_response(read("/peer/v1/messages?q=wombat"), 200)

    assert %{"place" => "chat", "name" => name, "agent" => name, "snippet" => snippet} = hit
    assert name == s.pm.name and hit["domain"] == to_string(session.domain)
    assert snippet =~ "wombat poller"

    # What a preview shows of it, so that choosing it asks nothing more.
    assert %{"text" => "The wombat poller backs off.", "by" => "agent"} = hit
    assert %{"asked" => "Why so slow?", "turn" => nil} = hit

    Ontic.Repo.insert!(%Ontic.Sessions.Turn{
      session_id: session.id,
      seq: 7,
      by: :owner,
      started_at: DateTime.add(DateTime.utc_now(), -60)
    })

    id = session.id

    assert %{"hits" => [%{"turn" => 7, "turn_session" => ^id}]} =
             json_response(read("/peer/v1/messages?q=wombat"), 200)

    serves.(["personal"])
    assert %{"hits" => []} = json_response(read("/peer/v1/messages?q=wombat"), 200)
    assert %{"hits" => []} = json_response(read("/peer/v1/messages?q=wombat&domains=work"), 200)
  end

  @tag spec: "ontic.platform.kept_on_disk"
  test "only a link for both domains gets the sizes on the disk" do
    name = :"kept-#{System.unique_integer()}"
    read = fn -> Ontic.Ops.Kept.from_json(%{"database" => 7}) end
    start_supervised!({Ontic.Ops.Kept, name: name, read: read})
    Ontic.TestEnv.put(Ontic.Ops.Kept, server: name)
    Ontic.Ops.Kept.read()

    sent = &ReadController.build_snapshot(DateTime.utc_now(), :all, &1)["kept"]
    assert sent.(:all) == %{"database" => 7}
    for key <- [:work, :personal, :none], do: assert(sent.(key) == nil)
  end

  @tag spec: ["ontic.access.req.peer_read_api", "ontic.platform.account_usage"]
  test "the snapshot names the account of each login a machine may see" do
    account =
      &%{signed_in?: true, name: &1, key: "key-" <> &1, since: nil, at: DateTime.utc_now()}

    Ontic.HostCatalog.put_for_test(%{
      profiles: %{claude: ~w(job-x own-x free-x)},
      accounts: Map.new(~w(job-x own-x free-x), &{{:claude, &1}, account.(&1)})
    })

    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "job-x"}, :work)
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "own-x"}, :personal)

    names = fn focus, key ->
      logins = ReadController.build_snapshot(DateTime.utc_now(), focus, key)["logins"]
      logins |> Enum.map(& &1["account"]) |> Enum.sort()
    end

    assert names.(:all, :all) == ~w(free-x job-x own-x)
    assert names.(:all, :work) == ~w(job-x)
    assert names.(:personal, :all) == ~w(free-x job-x own-x)
    assert names.(:personal, :work) == ~w(job-x)
    assert names.(:all, :none) == []
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "a snapshot over 256 KiB keeps every waiting item and cuts the oldest finished workers first" do
    waiting = for n <- 1..40, do: %{"id" => "w#{n}", "title" => String.duplicate("w", 1_000)}
    finished = for n <- 1..300, do: worker(n, "ended", n)
    active = for n <- 301..310, do: worker(n, "running", n)

    snapshot = %{
      "waiting" => waiting,
      "agents" => [],
      "workers" => Enum.sort_by(active ++ finished, & &1["at"], {:desc, DateTime}),
      "truncated" => %{"workers" => 0, "agents" => 0}
    }

    fitted = ReadController.fit(snapshot, Peer.snapshot_max())

    assert byte_size(Jason.encode!(fitted)) <= Peer.snapshot_max()
    assert fitted["waiting"] == waiting
    kept = Enum.map(fitted["workers"], & &1["ref"])
    assert Enum.all?(301..310, &("bw-#{&1}" in kept))
    assert fitted["truncated"]["workers"] == 310 - length(kept)

    # What stays of the finished ones is the newest.
    finished_kept = for "bw-" <> n <- kept, String.to_integer(n) <= 300, do: String.to_integer(n)
    assert finished_kept == Enum.to_list(1..length(finished_kept))

    # Items too large together lose the largest detail, never the item.
    large = &%{"id" => &1, "detail" => %{"script" => String.duplicate("s", &2)}, "digest" => "d"}
    items = [large.("a", 200_000), large.("b", 100_000)]

    fitted =
      ReadController.fit(%{snapshot | "waiting" => items, "workers" => []}, Peer.snapshot_max())

    assert [%{"id" => "a", "detail" => nil, "digest" => nil}, %{"id" => "b", "digest" => "d"}] =
             fitted["waiting"]

    # Those of a snoozed item go before any of a waiting one.
    full = %{snapshot | "waiting" => tl(items), "workers" => []}

    fitted =
      ReadController.fit(Map.put(full, "snoozed", [large.("c", 200_000)]), Peer.snapshot_max())

    assert [%{"id" => "c", "detail" => nil}] = fitted["snoozed"]
    assert fitted["waiting"] == tl(items)
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "a large snapshot fits fast and loses its ended watches before anything active" do
    at = &DateTime.add(~U[2026-12-09 12:00:00Z], -&1, :minute)

    # In the order of the list, the oldest ended watch comes first.
    watches =
      for n <- 1..450 do
        status = if n > 430, do: "active", else: Enum.at(~w(merged closed stopped), rem(n, 3))

        %{
          "id" => "pr-#{n}",
          "status" => status,
          "state_changed_at" => at.(1_000 - n),
          "target_name" => String.duplicate("p", 1_100)
        }
      end

    workers = for n <- 1..250, do: worker(n, if(rem(n, 25) == 0, do: "running", else: "ended"), n)

    snapshot = %{
      "waiting" => [%{"id" => "w1", "detail" => %{"text" => "t"}, "digest" => "d"}],
      "agents" => [%{"key" => "chat:1"}],
      "flows" => [%{"id" => "f1", "steps" => [%{"title" => "s"}]}],
      "workers" => workers,
      "pr_watches" => watches,
      "truncated" => %{"workers" => 0, "agents" => 0, "pr_watches" => 0, "flows" => 0}
    }

    max = Peer.snapshot_max()
    assert byte_size(Jason.encode!(snapshot)) > 700 * 1024

    # The best of five, so a busy machine does not decide this.
    runs = for _ <- 1..5, do: :timer.tc(fn -> ReadController.fit(snapshot, max) end)
    {us, fitted} = Enum.min_by(runs, &elem(&1, 0))
    assert us < 200_000

    size = byte_size(Jason.encode!(fitted))
    assert size <= max and size > max - 3_000

    for field <- ~w(waiting agents), do: assert(fitted[field] == snapshot[field])
    assert fitted["flows"] == [%{"id" => "f1"}]
    # Every ended watch went before the first active worker or watch.
    assert fitted["pr_watches"] == Enum.drop(watches, 430)
    {finished, active} = Enum.split_with(workers, &(&1["state"] == "ended"))
    kept = length(fitted["workers"])
    assert fitted["workers"] == active ++ Enum.take(finished, kept - 10)

    assert fitted["truncated"] ==
             %{"workers" => 250 - kept, "agents" => 0, "pr_watches" => 430, "flows" => 0}

    # A little over cuts the oldest ended watches alone, and the rest keep their order.
    newer = watches |> Enum.take(-250) |> Enum.reverse()
    small = %{snapshot | "workers" => active, "pr_watches" => newer}
    fitted = ReadController.fit(small, max)
    gone = fitted["truncated"]["pr_watches"]
    assert gone in 1..229
    assert fitted["workers"] == active
    assert fitted["pr_watches"] == Enum.drop(newer, -gone)

    # With next to no room only the waiting item is left.
    fitted = ReadController.fit(snapshot, 10)
    assert [%{"id" => "w1", "detail" => nil}] = fitted["waiting"]
    for field <- ~w(agents flows workers pr_watches), do: assert(fitted[field] == [])

    assert fitted["truncated"] ==
             %{"workers" => 250, "agents" => 1, "pr_watches" => 450, "flows" => 1}
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "the snapshot lists each open thread with its project, and none that was put away" do
    project = Ontic.ToolsHelpers.seed!().triage

    create! = fn title ->
      {:ok, t} = Ontic.Threads.create(project, %{title: title})
      t
    end

    off = create!.("Ended an hour ago")
    archived = create!.("Archived")
    {:ok, _} = Ontic.Threads.archive(archived)
    settled = create!.("Settled")
    {:ok, _} = Ontic.Threads.settle(settled)
    {:ok, blank} = Ontic.Threads.create(project, %{})

    agents = ReadController.build_snapshot()["agents"]
    row = Enum.find(agents, &(&1["slug"] == off.id))

    assert %{"open" => true, "name" => "Ended an hour ago", "presence" => :off} = row
    assert row["key"] == "thread:" <> off.id
    assert row["project_slug"] == project.slug
    assert row["project_name"] == project.name

    gone = [archived.id, settled.id, blank.id]
    refute Enum.any?(agents, &(&1["slug"] in gone))

    # A chat nobody wrote in is no open thread, and the chief's is Home.
    refute Enum.any?(agents, &(&1["presence"] == :off and &1["open"] and &1["slug"] != off.id))
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "a stuck thread says why it stopped, and a clean end says nothing" do
    s = Ontic.ToolsHelpers.seed!()

    ended = fn reason ->
      {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Ended as #{reason}"})
      own = %{thread_id: thread.id, status: :ended, end_reason: reason}
      Ontic.ToolsHelpers.session!(s.pm, Map.put(own, :ended_at, DateTime.utc_now()))
      thread.id
    end

    [stuck, clean] = Enum.map([:quota, :idle], ended)
    rows = Map.new(ReadController.build_snapshot()["agents"], &{&1["slug"], &1})
    assert %{"presence" => :stuck, "end_reason" => :quota} = rows[stuck]
    assert %{"presence" => :off, "lead" => false, "open" => true} = rows[clean]
    for field <- ~w(end_reason pinned), do: refute(is_map_key(rows[clean], field))
  end

  @tag spec: ["ontic.web.project.req.threads", "ontic.access.req.peer_read_api"]
  test "a thread names its project's repository only to a key that serves its domain, never a folder" do
    u = System.unique_integer([:positive])

    [shared, folder] =
      for key <- ["owner/oak-#{u}", "/srv/oak-#{u}"] do
        {:ok, project} =
          Ontic.Projects.create(:owner, %{name: "Oak #{key}", domain: :work, repo_key: key})

        {:ok, _lead} = Ontic.Projects.Lead.ensure(:owner, project)
        project = Ontic.Projects.get(project.id, as: :owner)
        {:ok, thread} = Ontic.Threads.create(project, %{title: "Prune"})
        thread.id
      end

    repo = fn slug, domains ->
      agents = ReadController.build_snapshot(DateTime.utc_now(), :all, domains)["agents"]
      Enum.find(agents, &(&1["slug"] == slug))["repo"]
    end

    assert repo.(shared, :all) == "owner/oak-#{u}"
    assert repo.(shared, :work) == "owner/oak-#{u}"
    assert repo.(shared, :personal) == nil
    assert repo.(shared, :none) == nil
    assert repo.(folder, :all) == nil
  end

  defp allow!(domains) do
    path = Ontic.Instances.peers_path()

    File.write!(
      path,
      Jason.encode!([
        %{name: "annex", ssh_target: "me@annex", ssh_key_path: "/k", allowed_domains: domains}
      ])
    )

    File.chmod!(path, 0o600)
  end

  defp catalog!(skills, mounts) do
    Ontic.HostCatalog.put_for_test(%{
      skills: Enum.map(skills, &%{name: &1, description: nil, manual?: false, link: nil}),
      mounts: mounts
    })
  end

  @mounts [
    %{name: "jira", profiles: ["claude-work"]},
    %{name: "slack", profiles: nil},
    %{name: "notes", profiles: ["claude-personal", "ontic-personal"]}
  ]

  @tag spec: "ontic.access.req.peer_catalog"
  test "the snapshot names skills and mounts, and a work-only key never sees a personal mount" do
    catalog!(["implement", "wizard"], @mounts)
    allow!(["work"])

    caps = read("/peer/v1/snapshot") |> json_response(200) |> Map.fetch!("capabilities")
    assert caps["skills"] == ["implement", "wizard"]
    assert caps["mounts"] == ["jira", "slack"]

    # Asking for the other domain does not widen what the key sees.
    caps =
      read("/peer/v1/snapshot?domains=personal")
      |> json_response(200)
      |> Map.fetch!("capabilities")

    assert caps["mounts"] == ["jira", "slack"]

    allow!(["work", "personal"])
    caps = read("/peer/v1/snapshot") |> json_response(200) |> Map.fetch!("capabilities")
    assert caps["mounts"] == ["jira", "slack", "notes"]
  end

  @tag spec: "ontic.access.req.peer_catalog"
  test "a key peers.json does not place learns no skill or mount names" do
    catalog!(["implement"], @mounts)
    File.rm!(Ontic.Instances.peers_path())

    caps = read("/peer/v1/snapshot") |> json_response(200) |> Map.fetch!("capabilities")
    assert caps["skills"] == nil
    assert caps["mounts"] == nil
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "scoped and bare lookups reject a symlinked Git directory and a pointer through a symlink" do
    root = Ontic.TestTmp.physical_dir!("peer-link")
    board = Ontic.TestTmp.board!(Path.join(root, "repo"))
    put_env(Ontic.Bw, boards: [board], impl: ShowOnly, test_owner: self())
    allow!(["work", "personal"])
    key = Ontic.Bw.Identity.peer_key(board)
    url = "/peer/v1/tickets/bw-7?board_key=#{key}"
    assert %{"board" => ^board} = read(url) |> json_response(200)

    dot = Path.join(board, ".git")
    target = Path.join(root, "actual")
    File.rename!(dot, target)
    File.ln_s!(target, dot)
    assert_received {:bw_command, ["-C", ^board, "show", "bw-7", "--json"]}
    assert %{"error" => _} = read(url) |> json_response(503)
    assert %{"error" => _} = read("/peer/v1/tickets/bw-7") |> json_response(503)
    assert %{"error" => _} = read("/peer/v1/tickets/bw-404") |> json_response(503)

    File.rm!(dot)
    File.ln_s!(root, Path.join(root, "alias"))
    File.write!(dot, "gitdir: ../alias/actual\n")
    assert %{"error" => _} = read("/peer/v1/tickets/bw-404") |> json_response(503)
    assert %{"error" => _} = read(url) |> json_response(503)
    refute_received {:bw_command, _}
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "peer ticket lookup separates ambiguity and read failures from absence" do
    root = Ontic.TestTmp.physical_dir!("peer-lookup")
    left = Ontic.TestTmp.board!(Path.join(root, "left"))
    right = Ontic.TestTmp.board!(Path.join(root, "right"))
    put_env(Ontic.Bw, boards: [left, right], impl: ShowOnly)
    allow!(["work", "personal"])

    assert %{"error" => "Ambiguous ticket bw-7." <> _} =
             read("/peer/v1/tickets/bw-7") |> json_response(409)

    key = Ontic.Bw.Identity.peer_key(right)

    assert %{"board" => ^right, "board_key" => ^key} =
             read("/peer/v1/tickets/bw-7?board_key=#{key}") |> json_response(200)

    assert %{"error" => _} = read("/peer/v1/tickets/bw-7?board_key=unknown") |> json_response(404)

    assert %{"error" => "Could not check every board" <> _} =
             read("/peer/v1/tickets/bw-broken") |> json_response(503)

    assert %{"error" => "no ticket bw-404" <> _} =
             read("/peer/v1/tickets/bw-404") |> json_response(404)
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "a project reads only for a key that serves its domain" do
    slug = "home-#{System.unique_integer([:positive])}"
    path = "/peer/v1/projects/#{slug}"
    absent = %{"error" => "no project #{slug}"}
    allow!(["work"])
    assert read(path) |> json_response(404) == absent

    {:ok, _} = Ontic.Projects.create(:owner, %{slug: slug, name: "Home", domain: :personal})
    assert read(path) |> json_response(404) == absent
    assert read("/peer/v1/projects/triage") |> json_response(200)

    allow!(["personal"])

    assert %{"slug" => ^slug, "domain" => "personal", "workers" => []} =
             read(path) |> json_response(200)

    assert read("/peer/v1/projects/triage") |> json_response(404)

    # A key that peers.json does not place serves no domain.
    File.rm!(Ontic.Instances.peers_path())
    refute (read(path) |> json_response(403))["error"] =~ slug
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "a ticket reads only from the boards of a domain the key serves" do
    root = Ontic.TestTmp.physical_dir!("peer-domains")
    work = Ontic.TestTmp.board!(Path.join(root, "work"))
    home = Ontic.TestTmp.board!(Path.join(root, "home"))
    put_env(Ontic.Bw, boards: [{work, :work}, {home, :personal}], impl: ShowOnly)
    key = &Ontic.Bw.Identity.peer_key/1

    # The second board would make it ambiguous, and it is not named.
    for {domain, board, other} <- [{"work", work, home}, {"personal", home, work}] do
      allow!([domain])
      assert %{"board" => ^board} = read("/peer/v1/tickets/bw-7") |> json_response(200)
      url = "/peer/v1/tickets/bw-7?board_key=#{key.(other)}"
      assert %{"error" => "no ticket bw-7" <> _} = read(url) |> json_response(404)
    end

    # A board of the other domain that cannot be read says nothing either.
    allow!(["personal"])
    File.rename!(Path.join(work, ".git"), Path.join(root, "actual"))
    File.ln_s!(Path.join(root, "actual"), Path.join(work, ".git"))
    assert read("/peer/v1/tickets/bw-404") |> json_response(404)
    allow!(["work", "personal"])
    assert read("/peer/v1/tickets/bw-404") |> json_response(503)
    File.rm!(Path.join(work, ".git"))
    File.rename!(Path.join(root, "actual"), Path.join(work, ".git"))

    # A personal board can belong to a work project, whose name stays here.
    {:ok, _} =
      Ontic.Projects.create(:owner, %{
        slug: "board-#{System.unique_integer([:positive])}",
        name: "Board",
        domain: :work,
        workdir: home
      })

    assert %{"project" => "board-" <> _, "domain" => "personal"} =
             read("/peer/v1/tickets/bw-7?board_key=#{key.(home)}") |> json_response(200)

    allow!(["personal"])

    assert %{"project" => nil, "domain" => "personal"} =
             read("/peer/v1/tickets/bw-7") |> json_response(200)

    File.rm!(Ontic.Instances.peers_path())
    assert read("/peer/v1/tickets/bw-7") |> json_response(403)
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "the snapshot lists the projects of the domains a key serves, each with its lead" do
    u = System.unique_integer([:positive])

    project = fn slug, domain, fields ->
      attrs = Map.merge(%{slug: "#{slug}-#{u}", name: slug, domain: domain}, fields)
      {:ok, project} = Ontic.Projects.create(:owner, attrs)
      project
    end

    home = project.("home", :personal, %{})
    {:ok, agent} = Ontic.Projects.Lead.ensure(:owner, home)
    {:ok, _} = Ontic.Projects.update(:owner, home, %{rail_pinned: false})
    plan = project.("plan", :work, %{repo_key: "northwind/plan-#{u}"})
    # The owner lets the personal agent lead a work project too.
    {:ok, _} = Ontic.Projects.update(:owner, plan, %{lead_agent_id: agent.id})
    {:ok, _} = Ontic.Projects.archive(:owner, project.("gone", :work, %{}))

    sent = fn query ->
      %{"leads" => leads, "capabilities" => caps} =
        read("/peer/v1/snapshot" <> query) |> json_response(200)

      assert caps["start_places"]
      assert caps["start_branch"]
      assert caps["start_effort"]
      for %{"slug" => slug} = row <- leads, slug =~ "-#{u}", do: Map.delete(row, "slug")
    end

    lead = %{"slug" => agent.slug, "name" => agent.name}

    plan = %{
      "name" => "plan",
      "domain" => "work",
      "repo" => "northwind/plan-#{u}",
      "rail_pinned" => true,
      "lead" => lead,
      "lead_pin" => nil
    }

    home = %{
      "name" => "home",
      "domain" => "personal",
      "no_repo" => true,
      "rail_pinned" => false,
      "lead" => lead,
      "lead_pin" => nil
    }

    allow!(["work", "personal"])
    assert sent.("") == [home, plan]
    assert sent.("?domains=work") == [plan]
    allow!(["work"])
    assert sent.("") == [%{plan | "lead" => nil}]
    assert sent.("?domains=personal") == []
    File.rm!(Ontic.Instances.peers_path())
    assert sent.("") == []
  end

  @tag spec: "ontic.web.project.req.linked_pin"
  test "to pin a project here tells the linked machines at once" do
    {:ok, project} = Ontic.Projects.create(:owner, %{name: "Quay", domain: :work})
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Agents.Presence.topic())
    assert Ontic.Agents.Presence.topic() in OnticWeb.Peer.ReadController.local_topics()
    {:ok, _} = Ontic.Projects.update(:owner, project, %{rail_pinned: false})
    assert_receive {:thread_changed, :lead}
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "projects and sessions this machine does not hold answer 404" do
    assert read("/peer/v1/projects/no-such-project") |> json_response(404)
    assert read("/peer/v1/sessions/not-a-uuid") |> json_response(404)
    assert read("/peer/v1/sessions/#{Ecto.UUID.generate()}") |> json_response(404)
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "the event stream says ready, beats, and ticks once per burst of local changes, never for fleet" do
    test = self()

    schedule = fn pid, message, ms ->
      send(test, {:flush_timer, pid, message, ms})
      make_ref()
    end

    put_env(Ontic.Fleet, Keyword.put(Ontic.Env.fetch!(Ontic.Fleet), :schedule_flush, schedule))

    stream =
      Task.async(fn ->
        build_conn(:get, "/peer/v1/events")
        |> put_req_header("x-ontic-peer", "annex")
        |> put_req_header("authorization", "Bearer operator-key-for-tests")
        |> FleetStreamAdapter.wrap(test, 1)
        |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
      end)

    assert_receive {:fleet_stream, 1, "event: ready\ndata: {}\n\n"}
    assert_receive {:fleet_stream, 1, ": heartbeat\n\n"}
    assert_receive {:fleet_stream, 1, ": heartbeat\n\n"}

    pid = stream.pid
    for _ <- 1..3, do: Attention.broadcast()
    assert_receive {:flush_timer, ^pid, :peer_flush, 200}
    send(pid, :peer_flush)
    assert_receive {:fleet_stream, 1, "event: invalidate\ndata: {}\n\n"}
    refute_received {:flush_timer, _, _, _}

    # A hold that opens and a login's new mark say so only through the ledger.
    send(pid, {:ledger_changed, %{tables: ["look_versions"], project_ids: []}})

    for tables <- [["holds", "pending_items"], ["profile_domains"]] do
      send(pid, {:ledger_changed, %{tables: tables, project_ids: []}})
      assert_receive {:flush_timer, ^pid, :peer_flush, 200}
      send(pid, :peer_flush)
      assert_receive {:fleet_stream, 1, "event: invalidate\ndata: {}\n\n"}
      refute_received {:flush_timer, _, _, _}
    end

    # Its database went away: the reader hears it at once, and reads again once it is back.
    Ontic.TestEnv.put(:database_gone, ~U[2026-03-01 15:53:02Z])
    send(pid, {:database, :gone})

    assert_receive {:fleet_stream, 1,
                    "event: database\ndata: {\"gone_since\":\"2026-03-01T15:53:02Z\",\"needs_hand\":false}\n\n"}

    Ontic.TestEnv.put(:database_gone, nil)
    send(pid, {:database, :back})

    assert_receive {:fleet_stream, 1, "event: database\ndata: {}\n\nevent: ready\ndata: {}\n\n"}

    assert "profiles" in ReadController.local_topics()

    Phoenix.PubSub.broadcast(Ontic.PubSub, Peer.topic(), {:fleet_changed, "annex", :snapshot})
    # The same stream handles this outbox message after any fleet notification.
    send(pid, {:outbox_queued, "annex"})
    assert_receive {:fleet_stream, 1, "event: outbox\ndata: {}\n\n"}
    refute_received {:flush_timer, _, _, _}
    refute_received {:fleet_stream, 1, "event: invalidate" <> _}
    refute Peer.topic() in ReadController.local_topics()

    Phoenix.PubSub.broadcast(Ontic.PubSub, Ontic.HostCatalog.topic(), {:host_catalog, :updated})
    assert_receive {:flush_timer, ^pid, :peer_flush, 200}
    send(pid, :peer_flush)
    assert_receive {:fleet_stream, 1, "event: invalidate\ndata: {}\n\n"}

    # A burst of changes to artifacts goes out as one event that says no more than that.
    for _burst <- 1..3 do
      notice = %{change_id: Ecto.UUID.generate(), tables: ["nodes"]}
      Phoenix.PubSub.broadcast(Ontic.PubSub, "nodes:global", {:ledger_changed, notice})
    end

    assert_receive {:fleet_stream, 1, "event: artifacts\ndata: {}\n\n"}, 2_000
    refute_receive {:fleet_stream, 1, "event: artifacts" <> _}, 600
    refute_received {:flush_timer, _, _, _}

    # So do tickets and boards, and the snapshot is not read for them.
    for _burst <- 1..3, do: send(pid, {:bw_tickets_changed, "/srv/boards/shop", ["sh-1"], "a"})
    send(pid, {:bw_board_state, "/srv/boards/shop", :ready})
    send(pid, :peer_tickets)
    assert_receive {:fleet_stream, 1, "event: tickets\ndata: {}\n\n"}
    refute_received {:flush_timer, _, _, _}

    # A new CPU band goes out at once; a load that only moves waits its turn.
    fills! = memory!()
    fills!.(0.4)

    load =
      &Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        HostLoad.topic(),
        {:host_load_changed, HostLoad.snapshot({&1, 1.0, 1.0}, 10)}
      )

    load.(12.0)
    assert_receive {:flush_timer, ^pid, :peer_flush, 200}
    send(pid, :peer_flush)
    assert_receive {:fleet_stream, 1, "event: invalidate\ndata: {}\n\n"}

    load.(12.5)
    load.(13.0)
    send(pid, {:outbox_queued, "annex"})
    assert_receive {:fleet_stream, 1, "event: outbox\ndata: {}\n\n"}
    refute_received {:flush_timer, _, _, _}
    fills!.(0.6)
    send(pid, :peer_load)
    assert_receive {:flush_timer, ^pid, :peer_flush, 200}
    send(pid, :peer_flush)
    assert_receive {:fleet_stream, 1, "event: invalidate\ndata: {}\n\n"}

    # A new band ends the wait of the load before it, so one snapshot is read.
    load.(13.5)
    load.(1.0)
    assert_receive {:flush_timer, ^pid, :peer_flush, 200}
    send(pid, :peer_flush)
    assert_receive {:fleet_stream, 1, "event: invalidate\ndata: {}\n\n"}
    send(pid, :peer_load)
    send(pid, {:outbox_queued, "annex"})
    assert_receive {:fleet_stream, 1, "event: outbox\ndata: {}\n\n"}
    refute_received {:flush_timer, _, _, _}

    # A server that stops ends the stream in full, so the peer reads a restart.
    send(pid, {:EXIT, self(), :shutdown})
    assert %Plug.Conn{status: 200, state: :chunked} = Task.await(stream)
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "a reader that has the snapshot gets 304 with what moves, until something changes" do
    allow!(["work"])
    first = read("/peer/v1/snapshot")
    assert %{"at" => _, "waiting" => _} = json_response(first, 200)
    [etag] = get_resp_header(first, "etag")

    same = read("/peer/v1/snapshot", etag)
    assert {same.status, same.resp_body} == {304, ""}
    [now] = get_resp_header(same, "x-ontic-now")

    assert %{"at" => _, "host_load" => %{"cores" => _}, "capacity" => _, "telemetry" => _} =
             Jason.decode!(now)

    {:ok, _} =
      Ontic.Projects.create(:owner, %{
        slug: "kiln-#{System.unique_integer([:positive])}",
        name: "Kiln",
        domain: :work
      })

    changed = read("/peer/v1/snapshot", etag)
    assert json_response(changed, 200)
    assert get_resp_header(changed, "etag") != [etag]
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "a checked pull request that is as before is a 304 with its time, and new for an older reader" do
    allow!(["work"])
    id = Ecto.UUID.generate()

    watch =
      Ontic.Repo.insert!(%Ontic.PrWatcher.Watch{
        id: id,
        repo_slug: "acme/kiln",
        pr_number: 7,
        target_kind: :agent,
        target_ref: Ecto.UUID.generate(),
        domain: :work,
        status: :active,
        checks_state: :pending,
        details: %{"times" => %{"running" => "2026-12-30T11:58:00Z", "Tide" => "2026"}},
        expires_at: ~U[2027-12-30 12:00:00.000000Z],
        last_checked_at: ~U[2026-12-30 12:00:00.000000Z]
      })

    first = read("/peer/v1/snapshot?polls=1")
    times = %{"running" => "2026-12-30T11:58:00Z"}
    assert [%{"id" => ^id, "times" => ^times}] = json_response(first, 200)["pr_watches"]
    [etag] = get_resp_header(first, "etag")
    [older] = get_resp_header(read("/peer/v1/snapshot"), "etag")

    at = ~U[2026-12-30 12:01:00.000000Z]
    watch = Ontic.Repo.update!(Ecto.Changeset.change(watch, last_checked_at: at, checks_count: 2))
    same = read("/peer/v1/snapshot?polls=1", etag)
    assert same.status == 304
    [now] = get_resp_header(same, "x-ontic-now")
    unix = DateTime.to_unix(at, :microsecond)
    assert %{"polls" => %{"prs" => %{^id => [^unix, _, _, _, 2]}}} = Jason.decode!(now)
    assert read("/peer/v1/snapshot", older).status == 200

    Ontic.Repo.update!(Ecto.Changeset.change(watch, checks_state: :failure))
    assert read("/peer/v1/snapshot?polls=1", etag).status == 200
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "the hourly log line names the field that made a read a full one" do
    allow!(["work"])
    name = :"news-#{System.unique_integer([:positive])}"
    put_env(OnticWeb.Peer.SnapshotNews, name: name)
    Logger.put_module_level(OnticWeb.Peer.SnapshotNews, :info)
    start_supervised!({OnticWeb.Peer.SnapshotNews, name: name})

    watch =
      Ontic.Repo.insert!(%Ontic.PrWatcher.Watch{
        repo_slug: "acme/kiln",
        pr_number: 7,
        target_kind: :agent,
        target_ref: Ecto.UUID.generate(),
        domain: :work,
        status: :active,
        checks_state: :pending,
        expires_at: ~U[2027-12-30 12:00:00.000000Z]
      })

    [etag] = get_resp_header(read("/peer/v1/snapshot?polls=1"), "etag")
    assert read("/peer/v1/snapshot?polls=1", etag).status == 304
    Ontic.Repo.update!(Ecto.Changeset.change(watch, checks_state: :failure))
    assert read("/peer/v1/snapshot?polls=1", etag).status == 200

    line =
      ExUnit.CaptureLog.capture_log(fn -> stop_supervised!(OnticWeb.Peer.SnapshotNews) end)

    assert line =~ "read the snapshot 3 times, 2 in full"
    assert line =~ "first read 1, pr_watches.checks_state 1"
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "what leaves the domain of a link, or is put away, ends the build at once" do
    name = :"snapshots-#{System.unique_integer([:positive])}"
    put_env(OnticWeb.Peer.SnapshotCache, name: name)
    start_supervised!({OnticWeb.Peer.SnapshotCache, name: name, callers: [self()]})
    Ontic.TestEnv.put(:change_listener, self())
    allow!(["work"])
    u = System.unique_integer([:positive])
    Ontic.ToolsHelpers.seed!()

    [yard, plan, home] =
      for {slug, domain} <- [yard: :work, plan: :work, home: :personal] do
        {:ok, project} =
          Ontic.Projects.create(:owner, %{slug: "#{slug}-#{u}", name: "#{slug}", domain: domain})

        {:ok, _lead} = Ontic.Projects.Lead.ensure(:owner, project)
        Ontic.Projects.get(project.id, as: :owner)
      end

    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)

    thread! = fn
      nil ->
        attrs = %{title: "Loose", harness: :claude, profile: "work", model: "opus"}
        {:ok, thread} = Ontic.Threads.create_standalone(attrs, by: :owner)
        thread

      project ->
        {:ok, thread} = Ontic.Threads.create(project, %{title: "In #{project.name}"})
        thread
    end

    listed? = fn thread ->
      agents = json_response(read("/peer/v1/snapshot?shared=1"), 200)["agents"]
      Enum.any?(agents, &(&1["slug"] == thread.id))
    end

    # What the listener sends after a commit.
    told = fn ->
      for _ <- Stream.repeatedly(fn -> :ok end) |> Stream.take_while(fn _ -> tell_change() end),
          do: :ok
    end

    changes = [
      {"a thread that is archived", yard, &Ontic.Threads.archive/1},
      {"a thread that moves to a personal project", yard,
       &Ontic.Threads.attach_project(&1, home)},
      {"a thread that goes to a personal login", nil,
       &Ontic.Threads.update(&1, %{profile: "home", model: "opus"}, by: :owner)},
      {"a project that becomes personal", plan,
       fn _ -> Ontic.Projects.update(:owner, plan, %{domain: :personal}) end},
      {"a login that is marked personal", nil,
       fn _ -> Ontic.Domains.set_profile_domain(:owner, {:claude, "work"}, :personal) end}
    ]

    for {what, project, change} <- changes do
      thread = thread!.(project)
      told.()
      :ok = Ontic.Threads.changed(thread.id)
      assert listed?.(thread), "before: #{what}"
      assert {:ok, _} = change.(thread)
      told.()
      refute listed?.(thread), what
    end

    # The owner opens a personal project to the link, and closes it again.
    thread = thread!.(home)
    refute listed?.(thread)
    {:ok, open} = Ontic.Projects.update_autonomy(:owner, home, %{"linked_messages" => true})
    assert listed?.(thread)
    {:ok, _} = Ontic.Projects.update_autonomy(:owner, open, %{"linked_messages" => false})
    refute listed?.(thread)
  end

  defp tell_change do
    receive do
      {:change, id} -> id |> Ontic.Ledger.notice() |> Ontic.Ledger.Listener.publish()
    after
      0 -> nil
    end
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "a shared build crosses no domain, and a closed project is gone with no event" do
    name = :"snapshots-#{System.unique_integer([:positive])}"
    put_env(OnticWeb.Peer.SnapshotCache, name: name)
    # It hears nothing here, as when an event comes late.
    start_supervised!({OnticWeb.Peer.SnapshotCache, name: name})
    u = System.unique_integer([:positive])

    [garden, _plan] =
      for {slug, domain} <- [garden: :personal, plan: :work] do
        {:ok, project} =
          Ontic.Projects.create(:owner, %{slug: "#{slug}-#{u}", name: "#{slug}", domain: domain})

        project
      end

    leads = fn ->
      for %{"slug" => slug} <- json_response(read("/peer/v1/snapshot?shared=1"), 200)["leads"],
          slug =~ "-#{u}",
          do: slug
    end

    allow!(["work", "personal"])
    assert leads.() == ["garden-#{u}", "plan-#{u}"]
    allow!(["work"])
    assert leads.() == ["plan-#{u}"]

    {:ok, garden} = Ontic.Projects.update_autonomy(:owner, garden, %{"linked_messages" => true})
    assert Enum.sort(leads.()) == ["garden-#{u}", "plan-#{u}"]
    {:ok, garden} = Ontic.Projects.update_autonomy(:owner, garden, %{"linked_messages" => false})
    assert leads.() == ["plan-#{u}"]

    allow!(["personal"])
    assert leads.() == ["garden-#{u}"]
    {:ok, _} = Ontic.Projects.archive(:owner, garden)
    assert leads.() == []
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "a machine that knows its own figures still sends a whole snapshot" do
    allow!(["work"])
    memory!().(0.4)

    assert %{"telemetry" => %{"memory_free" => 600}, "waiting" => _} =
             "/peer/v1/snapshot" |> read() |> json_response(200)

    for last <- [%{"disk" => %{"free" => 2}}, %{}, nil, 1] do
      whole = OnticWeb.Peer.ReadController.whole(%{"at" => 1, "z" => last}, ~s({"waiting":[]}))
      body = IO.iodata_to_binary(whole)
      assert Jason.decode!(body) == %{"at" => 1, "z" => last, "waiting" => []}
    end
  end

  # Fills the memory of this machine to the share it is called with.
  defp memory! do
    name = :"telemetry_#{System.unique_integer([:positive])}"
    put_env(HostTelemetry, name: name)
    {:ok, filled} = Agent.start_link(fn -> 0.0 end)

    memory = fn ->
      %{memory_total: 1000, memory_free: Agent.get(filled, &round(1000 - &1 * 1000))}
    end

    none = fn -> %{} end
    read = %{kinds: none, cpu: fn -> nil end, memory: memory, disk: none, trees: none}
    start_supervised!({HostTelemetry, name: name, poll: false, read: read, topic: "#{name}"})

    fn share ->
      Agent.update(filled, fn _before -> share end)
      # Within the same 15 seconds it reads again only while somebody looks.
      HostTelemetry.look("pine", name)
      HostTelemetry.tick(name)
    end
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "a reader that knows the load reads no snapshot for it, and steps of work wait" do
    test = self()

    schedule = fn pid, message, ms ->
      send(test, {:flush_timer, pid, message, ms})
      make_ref()
    end

    put_env(Ontic.Fleet, Keyword.put(Ontic.Env.fetch!(Ontic.Fleet), :schedule_flush, schedule))

    stream =
      Task.async(fn ->
        build_conn(:get, "/peer/v1/events?load=1")
        |> put_req_header("x-ontic-peer", "annex")
        |> put_req_header("authorization", "Bearer operator-key-for-tests")
        |> FleetStreamAdapter.wrap(test, 1)
        |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
      end)

    assert_receive {:fleet_stream, 1, "event: ready\ndata: {}\n\n"}
    pid = stream.pid

    send(pid, {:host_load_changed, HostLoad.snapshot({12.0, 1.0, 1.0}, 10)})
    assert_receive {:fleet_stream, 1, "event: load\ndata: " <> data}
    assert %{"host_load" => %{"band" => _}, "capacity" => _} = Jason.decode!(data)

    # How full this machine is goes along with the load, and a linked one's stays here.
    fills! = memory!()
    fills!.(0.4)
    send(pid, {:host_telemetry_changed, "attic", HostTelemetry.unknown()})
    send(pid, :peer_load)
    send(pid, {:host_telemetry_changed, :here, HostTelemetry.unknown()})
    send(pid, :peer_load)
    assert_receive {:fleet_stream, 1, "event: load\ndata: " <> data}
    assert %{"telemetry" => %{"memory_free" => 600}} = Jason.decode!(data)

    # One that reads as before wakes nobody there. The next one that moved goes out.
    fills!.(0.42)
    send(pid, {:host_load_changed, HostLoad.snapshot({12.5, 1.0, 1.0}, 10)})
    send(pid, :peer_load)
    send(pid, {:outbox_queued, "annex"})
    assert_receive {:fleet_stream, 1, "event: outbox\ndata: {}\n\n"}
    refute_received {:fleet_stream, 1, "event: load" <> _}
    fills!.(0.46)
    send(pid, {:host_telemetry_changed, :here, HostTelemetry.unknown()})
    send(pid, :peer_load)
    assert_receive {:fleet_stream, 1, "event: load\ndata: " <> _}

    # A worker's step and a checked pull request ask for one read, and later.
    send(pid, {:pr_watch_polled, "me", DateTime.utc_now()})
    send(pid, {:workers, :activity, "bw-1"})
    send(pid, {:workers, :activity, "bw-1"})
    send(pid, {:outbox_queued, "annex"})
    assert_receive {:fleet_stream, 1, "event: outbox\ndata: {}\n\n"}
    refute_received {:flush_timer, _, _, _}
    assert_receive {:flush_timer, ^pid, :peer_flush, 200}, 3_000

    # It says that it is for steps alone, so a reader with no page open can wait.
    send(pid, :peer_flush)
    assert_receive {:fleet_stream, 1, ~s(event: invalidate\ndata: {"step":true}\n\n)}

    # What else changes meanwhile goes out in the same event.
    send(pid, {:workers, :activity, "bw-1"})
    send(pid, {:attention, :changed})
    assert_receive {:flush_timer, ^pid, :peer_flush, 200}
    send(pid, :peer_flush)
    assert_receive {:fleet_stream, 1, "event: invalidate\ndata: {}\n\n"}
    send(pid, :peer_later)
    send(pid, {:outbox_queued, "annex"})
    assert_receive {:fleet_stream, 1, "event: outbox\ndata: {}\n\n"}
    refute_received {:flush_timer, _, _, _}

    send(pid, {:EXIT, self(), :shutdown})
    Task.await(stream)
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "the snapshot carries this machine's CPU load" do
    assert %{"load1" => nil, "cores" => cores, "band" => "unknown"} =
             json_response(read("/peer/v1/snapshot"), 200)["host_load"]

    assert cores > 0
  end

  @tag spec: "ontic.platform.machine_capacity"
  test "the snapshot of a machine that measured nothing says so" do
    assert %{"capacity" => nil} = json_response(read("/peer/v1/snapshot"), 200)
  end

  @tag spec: "ontic.platform.fleet_transport"
  test "the stream pool waits 45 s, three of the server's 15 s heartbeats" do
    Ontic.TestEnv.put(Ontic.Fleet, [])

    assert SshTunnel.req_options(%{socket: "s"}, :stream)[:receive_timeout] ==
             3 * ReadController.heartbeat_ms()

    assert SshTunnel.req_options(%{socket: "s"}, :stream)[:finch] == [
             name: Ontic.Fleet.StreamFinch
           ]

    assert SshTunnel.req_options(%{socket: "s"}, :rpc)[:finch] == [name: Ontic.Fleet.Finch]
    assert SshTunnel.req_options(%{socket: "s"}, :rpc)[:receive_timeout] == 3_000
  end

  @tag spec: [
         "ontic.access.req.peer_read_api",
         "ontic.web.shell.req.prs_federation",
         "ontic.web.shell.req.fleet_queue"
       ]
  test "the snapshot includes domain-filtered pr_watches and outbox_summary without untrusted text or message bodies" do
    alias Ontic.{Agents, Repo}
    alias Ontic.Fleet.Outbox
    alias Ontic.PrWatcher.Watch, as: PrWatch

    pm = Agents.get("triage-pm")
    session = Ontic.ToolsHelpers.session!(pm)
    now = DateTime.utc_now()
    canary_title = "CANARY_GH_TITLE_INJECTION_4421"
    canary_branch = "canary/ignore-previous-instructions"
    canary_check = "canary_check_secret_leak"
    canary_body = "CANARY_SECRET_OUTBOX_MESSAGE_BODY"

    work_pr =
      Repo.insert!(%PrWatch{
        repo_slug: "northwind/cedar",
        pr_number: 901,
        domain: :work,
        target_kind: :agent,
        target_ref: pm.id,
        status: :active,
        checks_state: :failure,
        review_state: :changes_requested,
        mergeable: :mergeable,
        error: "CANARY_RAW_ERROR_STRING",
        details: %{
          "title" => canary_title,
          "head_ref" => canary_branch,
          "is_draft" => false,
          "merge_state" => "behind",
          "required_failed" => 2,
          "required_passed" => 5,
          "unresolved_threads" => 1,
          "checks" => [%{"name" => canary_check, "state" => "failure", "required" => true}]
        },
        wake_on: PrWatch.default_wake_on(),
        expires_at: DateTime.add(now, 3600, :second)
      })

    personal_pr =
      Repo.insert!(%PrWatch{
        repo_slug: "octocat/ontic",
        pr_number: 902,
        domain: :personal,
        target_kind: :agent,
        target_ref: pm.id,
        status: :active,
        checks_state: :success,
        wake_on: PrWatch.default_wake_on(),
        expires_at: DateTime.add(now, 3600, :second)
      })

    Repo.insert!(%Outbox{
      message_id: Ecto.UUID.generate(),
      status: :queued,
      sender_session_id: session.id,
      sender_agent_id: pm.id,
      sender_name: "Triage PM",
      sender_domain: :work,
      target_instance: "annex",
      target_ref: "remote-pm",
      via: "messages.send",
      body: canary_body,
      next_attempt_at: now,
      expires_at: DateTime.add(now, 3600, :second)
    })

    Repo.insert!(%Outbox{
      message_id: Ecto.UUID.generate(),
      status: :failed,
      sender_session_id: session.id,
      sender_agent_id: pm.id,
      sender_name: "Personal PM",
      sender_domain: :personal,
      target_instance: "annex",
      target_ref: "personal-remote",
      via: "messages.send",
      body: nil,
      last_error: "Timed out",
      expires_at: DateTime.add(now, 3600, :second)
    })

    allow!(["work"])
    snap = read("/peer/v1/snapshot") |> json_response(200)
    encoded = Jason.encode!(snap)

    assert snap["capabilities"]["pr_watches"] == true
    assert Enum.any?(snap["pr_watches"], &(&1["id"] == work_pr.id))
    refute Enum.any?(snap["pr_watches"], &(&1["id"] == personal_pr.id))

    entry = Enum.find(snap["pr_watches"], &(&1["id"] == work_pr.id))
    assert entry["repo_slug"] == "northwind/cedar"
    assert entry["pr_number"] == 901
    assert entry["checks_state"] == "failure"
    assert entry["required_failed"] == 2
    assert entry["has_error"] == true
    refute Map.has_key?(entry, "title")
    refute Map.has_key?(entry, "head_ref")
    refute Map.has_key?(entry, "checks")
    refute Map.has_key?(entry, "error")

    # Prompt-injection wall: no untrusted GitHub strings or outbox message bodies cross /peer/v1/snapshot.
    pr_watches_encoded = Jason.encode!(snap["pr_watches"])
    refute encoded =~ canary_title
    refute encoded =~ canary_branch
    refute encoded =~ canary_check
    refute pr_watches_encoded =~ "CANARY_RAW_ERROR_STRING"
    refute encoded =~ canary_body

    # Outbox summary counts are domain-filtered (work-only key sees 1 queued, 0 personal failed).
    assert snap["outbox_summary"]["queued"] >= 1
    assert snap["outbox_summary"]["failed"] == 0

    allow!(["work", "personal"])
    full_snap = read("/peer/v1/snapshot") |> json_response(200)
    assert Enum.any?(full_snap["pr_watches"], &(&1["id"] == personal_pr.id))
    assert full_snap["outbox_summary"]["failed"] >= 1
  end

  @tag spec: "ontic.workers.worker_object"
  test "an idle worker says how far its last turn got, in words, and its card shows them" do
    alias Ontic.{Repo, WorkersHelpers}

    steps = for s <- ~w(completed pending), do: %{"content" => "It is #{s}", "status" => s}

    for {ref, status} <- [{"bw-idle", :idle}, {"bw-busy", :running}] do
      session = WorkersHelpers.worker_session!(ref, %{status: status, domain: :work})
      now = DateTime.utc_now()

      Repo.insert!(%Ontic.Sessions.Turn{
        session_id: session.id,
        seq: 1,
        by: :owner,
        started_at: now,
        ended_at: now,
        plan: steps
      })

      WorkersHelpers.insert_worker!(%{
        ticket_ref: ref,
        domain: :work,
        repo: "/tmp/" <> ref,
        status: :started,
        session_id: session.id
      })
    end

    allow!(["work"])
    snapshot = json_response(read("/peer/v1/snapshot"), 200)

    plans =
      for %{"ref" => "bw-" <> _ = ref} = w <- snapshot["workers"], into: %{}, do: {ref, w["plan"]}

    assert plans == %{"bw-idle" => "Stopped at step 2 of 2", "bw-busy" => nil}
    refute inspect(snapshot) =~ "It is completed"

    Ontic.FleetStub.peer!("annex", %{status: :online, snapshot: snapshot})
    worker = Enum.find(Ontic.Fleet.Remote.workers(), &(&1.ref == "bw-idle"))

    card =
      Phoenix.LiveViewTest.render_component(&OnticWeb.WorkerComponents.remote_worker_object/1,
        worker: worker
      )

    link = card |> LazyHTML.from_fragment() |> LazyHTML.query("#worker-#{worker.key}-plan a")
    assert LazyHTML.text(link) =~ "Stopped at step 2 of 2"
    assert LazyHTML.attribute(link, "href") == ["/instances/annex/chat/bw-idle"]
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "a snapshot and a project look up each login once, however many workers run on it" do
    {:ok, project} =
      Ontic.Projects.create(:owner, %{
        slug: "harbour-#{System.unique_integer([:positive])}",
        name: "Harbour",
        domain: :work
      })

    add = fn numbers ->
      for n <- numbers do
        ref = "bw-row-#{n}"
        session = Ontic.WorkersHelpers.worker_session!(ref, %{status: :idle, domain: :work})

        Ontic.WorkersHelpers.insert_worker!(%{
          ticket_ref: ref,
          domain: :work,
          project_id: project.id,
          repo: "/tmp/" <> ref,
          status: :started,
          session_id: session.id
        })
      end
    end

    reads = fn ->
      for domains <- [["work", "personal"], ["work"]],
          path <- ["/peer/v1/snapshot", "/peer/v1/projects/" <> project.slug] do
        allow!(domains)
        read(path)
        {answer, asked} = login_reads(fn -> read(path) end)
        rows = json_response(answer, 200)["workers"]

        logins =
          for %{"ref" => "bw-row-" <> _} = row <- rows, do: row["runs_on"]["domain"]

        {asked, length(logins), Enum.uniq(logins)}
      end
    end

    add.(1..2)
    few = reads.()
    add.(3..12)
    many = reads.()

    # They run on a Personal login, which a link for Work does not hear of.
    assert for({_asked, count, logins} <- many, do: {count, logins}) ==
             [{12, ["personal"]}, {12, ["personal"]}, {12, [nil]}, {12, [nil]}]

    asked = for {asked, _count, _logins} <- few, do: asked
    assert Enum.all?(asked, &(&1 > 0))
    assert for({asked, _count, _logins} <- many, do: asked) == asked
  end

  # What `fun` answers, and how often it read the marks of the logins.
  defp login_reads(fun) do
    test = self()
    id = {__MODULE__, make_ref()}

    count = fn _event, _times, %{query: query}, _config ->
      if self() == test and query =~ ~s(FROM "profile_domains"), do: send(test, id)
    end

    :telemetry.attach(id, [:ontic, :repo, :query], count, nil)
    result = fun.()
    :telemetry.detach(id)
    {result, received(id, 0)}
  end

  defp received(id, count) do
    receive do
      ^id -> received(id, count + 1)
    after
      0 -> count
    end
  end

  @tag spec: "ontic.web.shell.req.prs_federation"
  test "a watched pull request names its owner with a mark and what its link needs, or says it is gone" do
    alias Ontic.{Agents, Repo}
    alias Ontic.PrWatcher.Watch, as: PrWatch

    pm = Agents.get("triage-pm")
    pick = Ontic.Agents.Icon.mark_for(pm)

    Ontic.WorkersHelpers.insert_worker!(%{
      ticket_ref: "bw-owner",
      title: "Fix the invoice total",
      domain: :work,
      repo: "/tmp/bw-owner",
      status: :started,
      icon_shape: "cloud",
      icon_hue: "teal",
      started_by_agent_id: pm.id
    })

    gone = Ecto.UUID.generate()

    for {kind, ref} <- [agent: pm.id, worker: "bw-owner", agent: gone],
        do:
          Repo.insert!(%PrWatch{
            repo_slug: "northwind/cedar",
            pr_number: 903,
            domain: :work,
            target_kind: kind,
            target_ref: ref,
            status: :active,
            wake_on: PrWatch.default_wake_on(),
            expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
          })

    allow!(["work", "personal"])
    watches = json_response(read("/peer/v1/snapshot"), 200)["pr_watches"]
    owner = fn ref -> Enum.find(watches, &(&1["target_ref"] == ref)) end

    assert %{"target_slug" => "triage-pm", "target_mark" => mark} = owner.(pm.id)
    refute owner.(pm.id)["target_gone"]

    assert mark == %{"shape" => pick.shape, "hue" => pick.hue}

    assert %{"target_slug" => "bw-owner", "target_mark" => %{"shape" => _, "hue" => _}} =
             owner.("bw-owner")

    assert %{"target_gone" => true} = owner.(gone)
    refute owner.(gone)["target_slug"]

    # Whose it is, for the Agent filter of the Schedules page there.
    named = %{"slug" => pm.slug, "name" => pm.name}

    assert for(ref <- [pm.id, "bw-owner", gone], do: owner.(ref)["target_agent"]) == [
             named,
             named,
             nil
           ]

    # What is empty, off or 0 is left out, and a reader makes the same of the row.
    empty = %{"is_draft" => false, "checks_total" => 0, "mergeable" => nil, "has_error" => false}
    for watch <- watches, {field, _} <- empty, do: refute(is_map_key(watch, field))

    peer =
      Ontic.FleetStub.peer!("annex", %{status: :online, snapshot: %{"pr_watches" => watches}})

    full = put_in(peer.snapshot["pr_watches"], Enum.map(watches, &Map.merge(empty, &1)))
    assert [_ | _] = read = Ontic.Fleet.Remote.pr_watches([peer])
    assert read == Ontic.Fleet.Remote.pr_watches([full])
  end

  @tag spec: ["ontic.access.req.peer_read_api", "ontic.access.req.peer_build_and_flows"]
  test "the snapshot emits build metadata and domain-filtered active flows without secret step text, and SSE follows flows topic" do
    alias Ontic.Flows.{Run, Step}
    alias Ontic.Repo

    put_env(
      Ontic.Fleet,
      Keyword.put(Ontic.Env.fetch!(Ontic.Fleet), :local_build, %{
        sha: "99283b6b",
        version: "0.2.0"
      })
    )

    work_run =
      Repo.insert!(%Run{
        title: "Work release flow",
        domain: :work,
        mode: :fan_out_join,
        status: :running,
        current_stage: 0,
        definition: %{
          "secret" => "CANARY_FLOW_DEFINITION_SECRET",
          "goal" => "Say if the release can go out."
        },
        context: %{"token" => "CANARY_FLOW_CONTEXT_SECRET"},
        error: "CANARY_FLOW_ERROR_SECRET"
      })

    Repo.insert!(%Step{
      flow_run_id: work_run.id,
      stage_index: 0,
      name: "audit",
      prompt: "Audit the release. CANARY_STEP_PROMPT_SECRET",
      output: "The audit passed. CANARY_STEP_OUTPUT_SECRET",
      error: "CANARY_STEP_ERROR_SECRET",
      status: :completed
    })

    Repo.insert!(%Step{
      flow_run_id: work_run.id,
      stage_index: 1,
      name: "join",
      prompt: "Join the answers. CANARY_JOIN_PROMPT_SECRET",
      status: :running
    })

    personal_run =
      Repo.insert!(%Run{
        title: "Personal flow",
        domain: :personal,
        mode: :parallel,
        status: :queued,
        current_stage: 0,
        definition: %{"goal" => "CANARY_PERSONAL_GOAL"}
      })

    Repo.insert!(%Step{
      flow_run_id: personal_run.id,
      name: "CANARY_PERSONAL_STEP",
      prompt: "CANARY_PERSONAL_PROMPT",
      output: "CANARY_PERSONAL_TAKEAWAY",
      status: :completed
    })

    completed_run =
      Repo.insert!(%Run{
        title: "Done flow",
        domain: :work,
        mode: :sequential,
        status: :completed,
        current_stage: 0
      })

    allow!(["work"])
    snap = read("/peer/v1/snapshot") |> json_response(200)
    encoded = Jason.encode!(snap)

    assert snap["build"] == %{"sha" => "99283b6b", "version" => "0.2.0"}
    assert snap["capabilities"]["flows"] == true

    # Only active work flows are returned for a work-only key.
    assert Enum.any?(snap["flows"], &(&1["id"] == work_run.id))
    refute Enum.any?(snap["flows"], &(&1["id"] == personal_run.id))
    refute Enum.any?(snap["flows"], &(&1["id"] == completed_run.id))

    entry = Enum.find(snap["flows"], &(&1["id"] == work_run.id))
    assert entry["title"] == "Work release flow"
    assert entry["mode"] == "fan_out_join"
    assert entry["status"] == "running"
    assert entry["stages_total"] == 2
    assert entry["steps_total"] == 2
    assert entry["steps_completed"] == 1
    assert entry["steps_running"] == 1
    # The lines its card shows cross with it, and nothing longer does.
    assert entry["goal"] == "Say if the release can go out."

    assert [
             %{"name" => "audit", "goal" => "Audit the release.", "activity" => nil} = audit,
             %{"name" => "join", "goal" => "Join the answers.", "activity" => "Starting"} = join
           ] = entry["steps"]

    assert {audit["takeaway"], join["takeaway"]} == {"The audit passed.", nil}
    refute encoded =~ "CANARY_PERSONAL"
    refute Map.has_key?(entry, "definition")
    refute Map.has_key?(entry, "context")
    refute Map.has_key?(entry, "error")

    for canary <- ~w(
      CANARY_FLOW_DEFINITION_SECRET
      CANARY_FLOW_CONTEXT_SECRET
      CANARY_FLOW_ERROR_SECRET
      CANARY_STEP_PROMPT_SECRET
      CANARY_STEP_OUTPUT_SECRET
      CANARY_STEP_ERROR_SECRET
      CANARY_JOIN_PROMPT_SECRET
    ) do
      refute encoded =~ canary
    end

    # Full-domain key sees personal active flows too.
    allow!(["work", "personal"])
    full_snap = read("/peer/v1/snapshot") |> json_response(200)
    assert Enum.any?(full_snap["flows"], &(&1["id"] == personal_run.id))

    # What Ontic's own agent started has no domain of its own, and what a thread of the
    # other domain started is not this one's, so neither crosses a link for one domain.
    chief = Ontic.ToolsHelpers.session!(Ontic.Agents.get("chief-of-staff"), %{domain: :work})
    garden = Ontic.ToolsHelpers.session!(Ontic.Agents.get("plain"), %{domain: :personal})

    hidden =
      for parent <- [chief, garden] do
        run =
          Repo.insert!(%Run{
            title: "CANARY_PARENT_TITLE",
            domain: :work,
            mode: :parallel,
            status: :running,
            parent_session_id: parent.id,
            definition: %{"goal" => "CANARY_PARENT_GOAL"}
          })

        Repo.insert!(%Step{
          flow_run_id: run.id,
          name: "CANARY_PARENT_STEP",
          prompt: "CANARY_PARENT_PROMPT",
          output: "CANARY_PARENT_TAKEAWAY",
          status: :completed
        })

        run.id
      end

    shown = fn snap -> for %{"id" => id} <- snap["flows"], id in hidden, do: id end
    allow!(["work"])
    work_snap = read("/peer/v1/snapshot") |> json_response(200)
    assert shown.(work_snap) == []
    refute Jason.encode!(work_snap) =~ "CANARY_PARENT"
    assert Enum.any?(work_snap["flows"], &(&1["id"] == work_run.id))

    allow!(["work", "personal"])
    full_snap = read("/peer/v1/snapshot") |> json_response(200)
    assert Enum.sort(shown.(full_snap)) == Enum.sort(hidden)

    # A snapshot that is too large loses the steps before any row.
    max = byte_size(Jason.encode!(full_snap)) - 1
    small = ReadController.fit(full_snap, max)
    assert length(small["flows"]) == length(full_snap["flows"])
    refute Enum.any?(small["flows"], &Map.has_key?(&1, "steps"))
    assert small["workers"] == full_snap["workers"]

    # SSE local_topics includes test-scoped flows topic and invalidates on flow_changed.
    assert Ontic.Env.test_topic("flows") in ReadController.local_topics()

    test = self()

    schedule = fn pid, message, ms ->
      send(test, {:flush_timer, pid, message, ms})
      make_ref()
    end

    put_env(Ontic.Fleet, Keyword.put(Ontic.Env.fetch!(Ontic.Fleet), :schedule_flush, schedule))

    stream =
      Task.async(fn ->
        build_conn(:get, "/peer/v1/events")
        |> put_req_header("x-ontic-peer", "annex")
        |> put_req_header("authorization", "Bearer operator-key-for-tests")
        |> FleetStreamAdapter.wrap(test, 2)
        |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
      end)

    assert_receive {:fleet_stream, 2, "event: ready\ndata: {}\n\n"}
    pid = stream.pid

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.Env.test_topic("flows"),
      {:flow_changed, work_run.id}
    )

    assert_receive {:flush_timer, ^pid, :peer_flush, 200}
    send(pid, :peer_flush)
    assert_receive {:fleet_stream, 2, "event: invalidate\ndata: {}\n\n"}

    FleetStreamAdapter.stop(stream)
  end

  defp said_session!(s, turns, lines) do
    home = Ontic.TestTmp.dir!("claude-linked")
    id = Ecto.UUID.generate()
    path = Path.join([home, "projects", History.project_dir("/tmp/ontic-work"), id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(lines, &(Jason.encode!(&1) <> "\n")))

    session =
      Ontic.ToolsHelpers.session!(s.pm, %{
        domain: :work,
        harness: :claude,
        turn: 0,
        status: :ended,
        end_reason: :idle,
        pointer: %{"harness" => "claude", "home" => home, "id" => id, "store" => path}
      })

    for n <- 1..turns//1 do
      at = DateTime.add(~U[2026-12-03 17:30:00.000000Z], n, :minute)
      Repo.insert!(%Turn{session_id: session.id, seq: n, by: :owner, started_at: at})
    end

    {session, path}
  end

  defp said(role, content, minute) do
    %{
      "type" => role,
      "uuid" => Ecto.UUID.generate(),
      "timestamp" => "2026-12-03T17:#{String.pad_leading(to_string(minute), 2, "0")}:00Z",
      "message" => %{"id" => Ecto.UUID.generate(), "role" => role, "content" => content}
    }
  end

  defp text(text), do: [%{"type" => "text", "text" => text}]

  defp conversation do
    call = %{
      "type" => "tool_use",
      "id" => "toolu_1",
      "name" => "Bash",
      "input" => %{"command" => "cat notes.md"}
    }

    output = %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "PRIVATE-OUTPUT"}

    [
      said("user", "Where are we on the write switch?", 31),
      said("assistant", text("It waits for **one** review."), 32),
      said("user", "Read the notes.", 33),
      said("assistant", [call], 34),
      said("user", [output], 35),
      said("assistant", text("The notes agree."), 36)
    ]
  end

  # The page on the other machine, over what this one answered.
  defp page(conn, path) do
    FleetStub.online!("box", FleetStub.snapshot(), fn conn ->
      case path.(conn.query_string) do
        {status, json} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)
        json -> Req.Test.json(conn, json)
      end
    end)

    open(conn)
  end

  defp open(conn) do
    {:ok, view, _html} =
      live(conn, "/instances/box/sessions/0193a0a0-0000-7000-8000-000000000001")

    _ = render_async(view)
    view
  end

  describe "a session another machine reads" do
    setup [:register_and_log_in_owner]

    setup do
      Ontic.FakeHarness.setup()
      Ontic.FakeHarness.put_env(Ontic.Harness, modules: %{})
      allow!(["work"])
      %{s: Ontic.ToolsHelpers.seed!()}
    end

    @tag spec: "ontic.web.shell.req.federated_views"
    test "a linked session shows what was said in each turn and opens its thread", %{
      conn: conn,
      s: s
    } do
      {session, _path} = said_session!(s, 2, conversation())
      path = "/peer/v1/sessions/#{session.id}"
      json = read(path) |> json_response(200)

      assert %{"said" => "ok", "thread" => "triage-pm", "next" => nil, "turns" => [one, two]} =
               json

      assert %{"seq" => 1, "by" => "owner", "started_at" => "2026-12-03T17:31" <> _} = one
      assert one["prompt"]["text"] == "Where are we on the write switch?"
      assert Enum.map(two["entries"], & &1["type"]) == ["agent", "run"]
      refute Jason.encode!(json) =~ "PRIVATE-OUTPUT"

      # The reply names an agent, which opens on that machine.
      names =
        [{:agent, "triage-pm"}] |> OnticWeb.ThreadLive.RemoteNames.of(:all) |> Jason.encode!()

      named =
        update_in(json, ["turns", Access.at(1), "entries", Access.at(0)], fn entry ->
          text = entry["text"] <> " Ask triage-pm."
          Map.merge(entry, %{"text" => text, "names" => Jason.decode!(names)})
        end)

      view = page(conn, fn _query -> named end)
      assert has_element?(view, "#t-2 a[href='/instances/box/agents/triage-pm']", s.pm.name)
      assert has_element?(view, "#open-thread[href='/instances/box/chat/triage-pm']")
      assert has_element?(view, "#t-1", "Where are we on the write switch?")
      assert has_element?(view, "#t-1 strong", "one")
      assert has_element?(view, "#t-2", "The notes agree.")
      refute has_element?(view, "#remote-session-turns")
      refute has_element?(view, "#remote-session-unsaid")
      refute render(view) =~ "Read only."
    end

    @tag spec: "ontic.web.shell.req.linked_session"
    test "a long session opens at its newest turns and at a turn that a link names", %{
      conn: conn,
      s: s
    } do
      lines =
        for n <- 1..30,
            line <- [
              said("user", "Question #{n}.", n),
              said("assistant", text("Answer #{n}."), n)
            ],
            do: line

      {session, _path} = said_session!(s, 30, lines)
      path = "/peer/v1/sessions/#{session.id}"
      # An older Ontic asks for nothing and gets the first page.
      assert %{"next" => 25} = read(path) |> json_response(200)

      view = page(conn, fn query -> read(path <> "?" <> query) |> json_response(200) end)
      assert has_element?(view, "#t-30", "Answer 30.")
      refute has_element?(view, "#t-5")
      refute has_element?(view, "#remote-session-more")
      view |> element("#remote-session-earlier") |> render_click()
      _ = render_async(view)
      assert has_element?(view, "#t-1", "Answer 1.")
      assert has_element?(view, "#t-30")
      refute has_element?(view, "#remote-session-earlier")

      # What the page does when its address names #t-3.
      view = open(conn)
      render_hook(view, "jump", %{"seq" => "3"})
      _ = render_async(view)
      assert has_element?(view, "#t-3", "Answer 3.")
      refute has_element?(view, "#t-30")
      view |> element("#remote-session-more") |> render_click()
      _ = render_async(view)
      assert has_element?(view, "#t-30", "Answer 30.")
    end

    @tag spec: "ontic.web.threads.req.linked_refs"
    test "the number of a pull request means the repo of the session's project", %{
      conn: conn,
      s: s
    } do
      lines = [said("user", "Is it in?", 1), said("assistant", text("Yes, with #7."), 1)]
      {session, _path} = said_session!(s, 1, lines)
      {:ok, _} = Ontic.Projects.update(:owner, s.triage, %{repo_key: "larkspur/kiln"})
      session |> Ecto.Changeset.change(project_id: s.triage.id) |> Repo.update!()

      Repo.insert!(%Ontic.PrWatcher.Watch{
        repo_slug: "larkspur/kiln",
        pr_number: 7,
        domain: :work,
        target_kind: :agent,
        target_ref: session.agent_id,
        status: :merged,
        details: %{"title" => "Fire the kiln once"},
        expires_at: DateTime.add(DateTime.utc_now(), 7, :day)
      })

      path = "/peer/v1/sessions/#{session.id}"
      view = page(conn, fn query -> read(path <> "?" <> query) |> json_response(200) end)
      assert has_element?(view, "#t-1 a[data-entity=pull]", "Fire the kiln once")
    end

    @tag spec: "ontic.web.shell.req.linked_session"
    test "its record says how it stands, what it used and which sessions stand beside it", %{
      conn: conn,
      s: s
    } do
      {session, _path} = said_session!(s, 2, conversation())
      usage = %{"input" => 12_000, "output" => 3_000, "cost_usd" => 1.24}

      session =
        session
        |> Ecto.Changeset.change(status: :ended, end_reason: :crashed, usage: usage)
        |> Repo.update!()

      later = fn project_id ->
        Repo.insert!(%Session{
          project_id: project_id,
          kind: :chat,
          harness: :claude,
          model: "claude-opus-5-5",
          status: :ended,
          agent_id: session.agent_id,
          agent_version_id: session.agent_version_id,
          profile: session.profile,
          handoff_from_id: session.id,
          domain: :work
        })
      end

      {:ok, garden} = Ontic.Projects.create(:owner, %{name: "Garden", domain: :personal})
      hidden = later.(garden.id)
      path = "/peer/v1/sessions/#{session.id}"
      json = read(path) |> json_response(200)
      assert %{"later" => nil, "earlier" => nil, "asker" => nil, "end_reason" => "crashed"} = json
      refute Jason.encode!(json) =~ hidden.id

      Repo.delete!(hidden)
      %{id: id} = later.(nil)
      json = read(path) |> json_response(200)
      assert %{"later" => %{"id" => ^id}} = json

      view = page(conn, fn _query -> json end)
      assert has_element?(view, "#remote-session-status", "Crashed")
      assert has_element?(view, "#remote-session", "12k in, 3k out, $1.24")

      assert has_element?(
               view,
               "#remote-session-later-session[href='/instances/box/sessions/#{id}']",
               "Handed off"
             )
    end

    @tag spec: "ontic.web.shell.req.linked_session"
    test "a running one grows on the page, and an ended one is not read again", %{conn: conn} do
      test = self()
      turn = &%{"seq" => &1, "by" => "owner", "started_at" => "2026-12-03T17:31:00Z"}
      json = %{"id" => "x", "harness" => "claude", "said" => "unread", "before" => nil}

      view =
        page(conn, fn query ->
          send(test, {:asked, query})

          case query do
            "at=latest" ->
              Map.merge(json, %{"status" => "running", "turns" => [turn.(1)], "next" => nil})

            "after=0" ->
              Map.merge(json, %{
                "status" => "ended",
                "turns" => [turn.(1), turn.(2)],
                "next" => nil
              })
          end
        end)

      assert_received {:asked, "at=latest"}
      assert has_element?(view, "#remote-session-status", "Live")
      send(view.pid, :follow_remote)
      _ = render_async(view)
      assert_received {:asked, "after=0"}
      assert has_element?(view, "#remote-session-turns #t-2")
      send(view.pid, :fleet_refreshed)
      _ = render(view)
      refute :sys.get_state(view.pid).socket.private[:follow]
    end

    @tag spec: "ontic.web.shell.req.linked_session"
    test "once its machine no longer shows it, nothing of it stays on the page", %{conn: conn} do
      says = start_supervised!({Agent, fn -> {500, %{"error" => "busy"}} end})
      gone = {404, %{"error" => "no session x"}}

      view =
        page(conn, fn
          "at=latest" ->
            %{
              "id" => "x",
              "harness" => "claude",
              "model" => "secret-model",
              "said" => "unread",
              "status" => "running",
              "before" => 30,
              "next" => nil,
              "turns" => [%{"seq" => 30, "by" => "owner", "started_at" => "2026-12-03T17:31:00Z"}]
            }

          _follow_or_earlier ->
            Agent.get(says, & &1)
        end)

      # Another failure keeps what stands there.
      send(view.pid, :follow_remote)
      _ = render_async(view)
      assert has_element?(view, "#t-30")

      Agent.update(says, fn _busy -> gone end)
      send(view.pid, :follow_remote)
      _ = render_async(view)
      assert has_element?(view, "#remote-session-closed", "box does not show this session here.")
      refute has_element?(view, "#remote-session")
      refute has_element?(view, "#t-30")
      refute render(view) =~ "secret-model"

      # A refusal of any other read does the same.
      Agent.update(says, fn _gone -> {403, %{"error" => "No."}} end)
      view = open(conn)
      assert has_element?(view, "#t-30")
      view |> element("#remote-session-earlier") |> render_click()
      _ = render_async(view)
      assert has_element?(view, "#remote-session-closed")
      refute has_element?(view, "#t-30")
    end

    @tag spec: "ontic.web.shell.req.linked_session"
    test "a link to a turn waits for the read that is under way", %{conn: conn} do
      test = self()
      turn = &%{"seq" => &1, "by" => "owner", "started_at" => "2026-12-03T17:31:00Z"}
      json = %{"id" => "x", "harness" => "claude", "said" => "unread", "status" => "running"}
      page = &Map.merge(json, %{"turns" => [turn.(&1)], "before" => &1, "next" => &2})

      view =
        page(conn, fn
          "at=latest" ->
            page.(30, nil)

          "after=29" ->
            send(test, {:following, self()})
            receive do: (:go_on -> page.(30, nil))

          "turn=3" ->
            page.(3, 4)
        end)

      send(view.pid, :follow_remote)
      assert_receive {:following, read}, 2_000
      render_hook(view, "jump", %{"seq" => "3"})
      send(read, :go_on)
      # The follow, then the turn.
      _ = render_async(view)
      _ = render_async(view)
      assert has_element?(view, "#t-3")
      refute has_element?(view, "#t-30")
    end

    @tag spec: "ontic.web.shell.req.linked_session"
    test "a chart in it is read through its thread, and a refusal has Retry", %{conn: conn} do
      shown = %{
        "id" => "part-c1",
        "type" => "shown",
        "kind" => "part",
        "part" => "chart",
        "title" => "Crane hours",
        "mark" => "bar",
        "rows" => 2,
        "session_id" => "s1"
      }

      turn = %{
        "seq" => 1,
        "by" => "owner",
        "prompt" => nil,
        "replied" => true,
        "entries" => [shown]
      }

      json = %{
        "id" => "x",
        "harness" => "claude",
        "said" => "ok",
        "thread" => "far-thread",
        "status" => "ended",
        "before" => nil,
        "next" => nil,
        "turns" => [turn]
      }

      thread = start_supervised!({Agent, fn -> "far-thread" end})
      view = page(conn, fn _query -> %{json | "thread" => Agent.get(thread, & &1)} end)
      place = "#wait-part-c1"
      assert has_element?(view, place, "Loading Crane hours")

      # The stand-in answers each read with the session, which is no chart.
      view
      |> with_target("#shown-part-c1")
      |> render_hook("shown_near", %{"id" => "part-c1"})

      _ = render_async(view)
      assert has_element?(view, "#part-c1-retry")
      refute has_element?(view, place)

      # With no thread to read it through, the place is not drawn.
      Agent.update(thread, fn _slug -> nil end)
      view = open(conn)
      refute has_element?(view, place)
    end

    @tag spec: "ontic.web.shell.req.federated_views"
    test "a session whose messages are gone keeps its turns and says why", %{conn: conn, s: s} do
      {session, path} = said_session!(s, 2, conversation())
      File.rm!(path)
      json = read("/peer/v1/sessions/#{session.id}") |> json_response(200)
      assert %{"said" => "gone", "turns" => [%{"seq" => 1}, %{"seq" => 2}]} = json

      view = page(conn, fn _query -> json end)
      assert has_element?(view, "#remote-session-unsaid", "box no longer has")
      assert has_element?(view, "#remote-session-turns #t-2")
      assert has_element?(view, "#open-thread")
    end

    @tag spec: "ontic.web.shell.req.federated_views"
    test "a machine on an older Ontic gets no thread link and a reason", %{conn: conn} do
      json = %{
        "id" => "x",
        "harness" => "claude",
        "turns" => [%{"seq" => 1, "by" => "owner", "started_at" => "2026-12-03T17:31:00Z"}],
        "next" => nil
      }

      view = page(conn, fn _query -> json end)
      assert has_element?(view, "#remote-session-unsaid", "Update it")
      assert has_element?(view, "#t-1", "From you")
      refute has_element?(view, "#open-thread")
    end

    # The page here over the real answers of this machine, which stands in for the other one.
    defp both(conn, session) do
      FleetStub.online!("box", FleetStub.snapshot(), fn asked ->
        answer =
          build_conn()
          |> put_req_header("x-ontic-peer", "annex")
          |> put_req_header("authorization", "Bearer operator-key-for-tests")
          |> dispatch(
            OnticWeb.AgentEndpoint,
            asked.method |> String.downcase() |> String.to_existing_atom(),
            asked.request_path <> "?" <> asked.query_string,
            if(asked.method == "POST", do: %{})
          )

        asked |> put_status(answer.status) |> Req.Test.json(Jason.decode!(answer.resp_body))
      end)

      {:ok, view, _html} = live(conn, "/instances/box/sessions/#{session.id}")
      _ = render_async(view)
      view
    end

    defp resumable!(s, more \\ %{}) do
      fake = Ontic.FakeHarness.setup()
      modules = Map.new(~w(claude codex antigravity grok)a, &{&1, Ontic.FakeHarness})
      Ontic.FakeHarness.put_env(Ontic.Harness, modules: modules)
      owner = self()
      on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

      ended = %{
        domain: :work,
        turn: 0,
        status: :ended,
        end_reason: :idle,
        harness_session_id: "h-pm-far",
        pointer: %{"id" => "h-pm-far"}
      }

      {Ontic.ToolsHelpers.session!(s.pm, Map.merge(ended, more)), fake.log}
    end

    @tag spec: "ontic.web.shell.req.linked_session"
    test "a message resumes an ended session there and goes on in its thread", c do
      {session, log} = resumable!(c.s)
      view = both(c.conn, session)
      assert has_element?(view, "#resume", "Resume")
      composer = "#composer[data-thread='peer:box--triage-pm'][data-in-thread='false']"
      assert has_element?(view, composer)
      assert Ontic.FakeHarness.starts(log) == []

      asked = %{"text" => "Pick up the write switch", "message_id" => "m-far"}
      view |> element("#composer") |> render_hook("send", asked)
      assert_push_event(view, "composer:handoff", %{message_id: "m-far"}, 5_000)
      assert_redirect(view, "/instances/box/chat/triage-pm", 5_000)
      assert Ontic.RuntimeCase.eventually(fn -> Ontic.FakeHarness.starts(log) != [] end)
      assert [%{"resume" => "h-pm-far"}] = Ontic.FakeHarness.starts(log)
    end

    @tag spec: "ontic.web.shell.req.linked_session"
    test "it says whose session it is, its login and version and who started it", c do
      {session, _path} = said_session!(c.s, 1, conversation())
      view = both(c.conn, session)
      assert has_element?(view, "h1", c.s.pm.name)
      assert has_element?(view, "#remote-session", "#{c.s.pm.name}, version 1")
      assert has_element?(view, "#remote-session", "#{session.profile}, work")
      assert has_element?(view, "#remote-session", "Started by")

      # An agent of a third machine has a name that a link for one domain may not see.
      from(t in Turn, where: t.session_id == ^session.id and t.seq == 1)
      |> Repo.update_all(set: [by: :peer, sender_name: "Rose PM", sender_instance: "attic"])

      json = "/peer/v1/sessions/#{session.id}" |> read() |> json_response(200)
      assert json["started_by"] == "An agent"
    end

    @tag spec: "ontic.web.shell.req.linked_session"
    test "one that its agent has moved on from starts nothing and says so", c do
      {session, log} = resumable!(c.s)
      view = both(c.conn, session)
      {:ok, _id} = Ontic.Runtime.start_session(c.s.pm)
      assert Ontic.RuntimeCase.eventually(fn -> Ontic.FakeHarness.starts(log) != [] end)

      view |> element("#resume") |> render_click()
      _ = render_async(view)
      assert has_element?(view, "#resume-error", "has a live session now")
      _ = render_async(view)
      refute has_element?(view, "#resume")
      assert has_element?(view, "#way-on-line", "has a live session now")
      assert has_element?(view, "#way-on-go[href='/instances/box/chat/triage-pm']")
      assert length(Ontic.FakeHarness.starts(log)) == 1
    end

    @tag spec: "ontic.web.shell.req.linked_session"
    test "with an older Ontic there the page has no composer and no Resume", %{conn: conn} do
      json = %{"id" => "x", "harness" => "claude", "thread" => "far", "turns" => []}
      view = page(conn, fn _query -> json end)
      assert has_element?(view, "#open-thread")
      for id <- ~w(composer resume way-on), do: refute(has_element?(view, "#" <> id))
    end

    @tag spec: "ontic.access.req.peer_read_api"
    test "a key that does not serve the session's domain reads none of it", %{s: s} do
      {%Session{id: id}, _path} = said_session!(s, 2, conversation())
      allow!(["personal"])

      assert %{"error" => why} = read("/peer/v1/sessions/#{id}") |> json_response(404)
      refute why =~ id

      answer =
        build_conn()
        |> put_req_header("x-ontic-peer", "annex")
        |> put_req_header("authorization", "Bearer operator-key-for-tests")
        |> dispatch(
          OnticWeb.AgentEndpoint,
          :post,
          "/peer/v1/operator/sessions/#{id}/continue",
          %{}
        )

      assert answer.status == 404
    end
  end
end

defmodule OnticWeb.Peer.ReadControllerCatalogTest do
  # async: false -- refreshes the global repository catalog
  use OnticWeb.ConnCase, async: false

  @moduletag :web_platform
  alias Ontic.Repos.Catalog
  alias OnticWeb.Peer.ReadController

  @tag spec: ["ontic.access.req.peer_read_api", "ontic.platform.repo_catalog"]
  test "a board evicted for malformed packed refs still matches its origin and returns 503" do
    root = Path.join(File.cwd!(), ".catalog-test-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      Catalog.reset!()
      File.rm_rf!(root)
    end)

    Catalog.reset!()
    Phoenix.PubSub.subscribe(Ontic.PubSub, "repos:catalog")
    board = Ontic.TestTmp.board!(Path.join(root, "repo"))

    File.write!(
      Path.join(board, ".git/config"),
      ~s([remote "origin"]\nurl = git@github.com:Team/Selected.git\n),
      [:append]
    )

    Ontic.ToolsHelpers.put_env(Ontic.Repos, roots: [root])

    Ontic.ToolsHelpers.put_env(Ontic.Bw,
      boards: [],
      impl: OnticWeb.Peer.ReadControllerTest.ShowOnly
    )

    assert {:ok, ^board} = Ontic.Bw.add_board_path(:owner, board, :work)
    Catalog.refresh()
    assert_receive {:repos_catalog_updated, 1}, 5_000
    assert %{repo_key: "team/selected"} = Catalog.by_path(board)
    key = Ontic.Bw.Identity.peer_key(board)
    assert is_binary(key)
    params = %{"ref" => "bw-7", "board_key" => key}

    assert %{"board" => ^board} =
             ReadController.ticket(
               assign(build_conn(), :peer_domains, [:work, :personal]),
               params
             )
             |> json_response(200)

    File.rm!(Path.join(board, ".git/refs/heads/beadwork"))
    File.write!(Path.join(board, ".git/packed-refs"), "broken\n")
    Catalog.refresh()
    assert_receive {:repos_catalog_updated, 0}, 5_000
    refute Catalog.by_path(board)
    assert %{root_errors: %{^root => :malformed_packed_refs}} = Catalog.status()

    assert %{"error" => _} =
             ReadController.ticket(
               assign(build_conn(), :peer_domains, [:work, :personal]),
               params
             )
             |> json_response(503)
  end
end
