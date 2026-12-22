Code.require_file("backfill_helper.exs", __DIR__)
Code.require_file("harness_sessions_helper.exs", __DIR__)

defmodule Ontic.Backfill.TailTest do
  # A grown session imports only its new whole lines, as a part named
  # after its offset, once the bytes before it match what the archive
  # holds, here and from a peer of either age.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :backfill

  import Ontic.BackfillHelper
  import Ontic.HarnessSessionsHelper, only: [grok!: 3, grok_turn: 1]
  import Ontic.ToolsHelpers, only: [clean_secrets: 1]

  alias Ontic.{Archive, Domains, FleetStub, Instances, Projects}
  alias Ontic.Backfill.{Reader, SessionDiscovery, Tail}
  alias Ontic.Fleet.SessionPull
  alias Ontic.Harness.History.Claude
  alias Ontic.Jobs.Backfill.ImportSessions
  alias Ontic.Repos.Catalog

  setup :clean_secrets

  setup do
    %{triage: project} = fresh_project!()
    %{project: project}
  end

  defp lines(records), do: Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n"))

  defp sha(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  # A repo on this Mac with one settled Claude session of three records.
  defp local_world!(project) do
    u = System.unique_integer([:positive])
    root = Ontic.TestTmp.dir!("tail-local")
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
        domain: :work,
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
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, profile}, :work)

    id = Ecto.UUID.generate()
    dir = Path.join([home, "projects", Claude.project_dir(repo)])
    File.mkdir_p!(dir)
    path = Path.join(dir, id <> ".jsonl")
    write_settled!(path, lines(for n <- 1..3, do: turn(n, repo)))

    %{
      project: project,
      path: path,
      repo: repo,
      params: %{repo_key: key, workdir: nil, domain: :work},
      session: %{host: Instances.name(), harness: :claude, profile: profile, session_id: id}
    }
  end

  defp turn(n, repo),
    do:
      record(n, "turn #{n} about the poller",
        at: DateTime.add(~U[2026-11-05 09:00:00Z], n * 60),
        extra: %{"cwd" => repo}
      )

  defp write_settled!(path, bytes) do
    File.write!(path, bytes)
    File.touch!(path, System.os_time(:second) - 3_600)
  end

  defp args(project, s) do
    %{
      "project_id" => project.id,
      "sessions" => [
        %{
          "host" => s.host,
          "harness" => Atom.to_string(s.harness),
          "profile" => s.profile,
          "session_id" => s.session_id
        }
      ]
    }
  end

  defp scan_state!(world) do
    {:ok, scan} = SessionDiscovery.discover(world.params)
    [session] = SessionDiscovery.import_state(world.project, scan.sessions)
    session
  end

  @tag spec: "ontic.repo_backfill.grown_tail"
  @tag spec: "ontic.repo_backfill.discovery_defaults"
  test "a grown session on this Mac imports only its new lines, and a changed one is refused",
       %{project: project} do
    world = local_world!(project)
    project = world.project
    assert :ok = perform_job(ImportSessions, args(project, world.session))
    base = File.stat!(world.path).size

    # Two more turns: the scan shows it grew, unpicked, and what is held.
    write_settled!(world.path, File.read!(world.path) <> lines([turn(4, world.repo)]))
    grown = File.read!(world.path) <> lines([turn(5, world.repo)])
    write_settled!(world.path, grown)

    assert %{import_state: {:grew, grew}, imported_bytes: ^base, checked?: false} =
             scan_state!(world)

    assert grew == byte_size(grown) - base

    assert :ok = perform_job(ImportSessions, args(project, world.session))
    %{files: [first, tail]} = archive = Archive.for_project(project)
    assert Archive.parse_session_span(first.name) |> elem(4) == 0

    assert tail.name =~
             "__claude__#{world.session.profile}__#{world.session.session_id}__from#{base}.jsonl"

    assert tail.size == byte_size(grown) - base
    assert tail.sha256 == sha(binary_part(grown, base, byte_size(grown) - base))
    assert %{import_state: :imported, imported_bytes: full} = scan_state!(world)
    assert full == byte_size(grown)

    # Both parts read as one session's five records, none lost or twice.
    {:ok, records} = Reader.records(archive)
    assert length(records) == 5
    assert {:ok, [_, _]} = Reader.file_records(tail)

    # Run again with nothing new, it is already imported.
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Backfill.topic(project))
    assert :ok = perform_job(ImportSessions, args(project, world.session))

    assert_receive {:backfill_tab,
                    {:import, _, %{done: true, skipped: [%{why: "Already imported."}]}}}

    # Earlier bytes that changed refuse the new part.
    changed =
      String.replace(grown, "turn 1 about", "turn 1 abou!") <> lines([turn(6, world.repo)])

    write_settled!(world.path, changed)
    assert :ok = perform_job(ImportSessions, args(project, world.session))
    assert_receive {:backfill_tab, {:import, _, %{done: true, failed: [%{why: why}]}}}
    assert why == Tail.message(:changed)
    assert %{files: [_, _]} = Archive.for_project(project)
  end

  @tag spec: "ontic.repo_backfill.grown_tail"
  test "a part starts on a line boundary, and a Grok part only after a finished turn" do
    root = Ontic.TestTmp.dir!("tail-cut")

    # An old import that stopped mid-line is read again from that line.
    half = Path.join(root, "half.jsonl")
    File.write!(half, ~s({"n":1}\n{"n":2}\n{"n":3,"ha))

    assert {:ok, %{offset: 16, prefix_sha256: prefix}} =
             Tail.prefix([%{offset: 0, size: File.stat!(half).size, path: half}], :claude)

    assert prefix == sha(~s({"n":1}\n{"n":2}\n))

    source = Path.join(root, "source.jsonl")
    File.write!(source, ~s({"n":1}\n{"n":2}\n{"n":3,"half":true}\n{"n":4}\n{"n":5))
    dest = Path.join(root, "staged.jsonl")
    assert {:ok, %{size: size, sha256: staged}} = Tail.stage(source, 16, prefix, dest)
    assert File.read!(dest) == ~s({"n":3,"half":true}\n{"n":4}\n)
    assert size == byte_size(File.read!(dest))
    assert staged == sha(File.read!(dest))

    # Nothing whole past the offset, or a prefix that differs, stages nothing.
    assert {:error, :nothing_new} = Tail.stage(half, 16, prefix, Path.join(root, "none.jsonl"))
    assert {:error, :changed} = Tail.stage(source, 16, sha("other"), Path.join(root, "x.jsonl"))
    refute File.exists?(Path.join(root, "x.jsonl"))

    # Grok: the archived part must end on turn_completed.
    id = Ecto.UUID.generate()
    {_id, done} = grok!(Path.join(root, "grok-done"), "/repo", id: id)
    assert {:ok, %{offset: _}} = Tail.prefix([part(done)], :grok)

    mid = Path.join(root, "mid.jsonl")
    File.write!(mid, Enum.map_join(Enum.drop(grok_turn(id), -1), "", &(&1 <> "\n")))
    assert {:error, :mid_turn} = Tail.prefix([part(mid)], :grok)
    assert Tail.message(:mid_turn) =~ "Wait for this Grok turn to finish"

    # A real session ends with a session_end hook after turn_completed,
    # which the guard reads past. A cut after the resumed prompt is mid-turn.
    lines = "../../fixtures/grok/session_updates.jsonl" |> Path.expand(__DIR__) |> File.read!()
    lines = String.split(lines, "\n", trim: true)
    hooked = Path.join(root, "hooked.jsonl")
    File.write!(hooked, Enum.map_join(lines, "", &(&1 <> "\n")))
    assert List.last(lines) =~ ~s("session_end")
    assert {:ok, %{offset: _}} = Tail.prefix([part(hooked)], :grok)

    resumed = Path.join(root, "resumed.jsonl")
    File.write!(resumed, Enum.map_join(Enum.take(lines, 30), "", &(&1 <> "\n")))
    assert {:error, :mid_turn} = Tail.prefix([part(resumed)], :grok)
  end

  defp part(path), do: %{offset: 0, size: File.stat!(path).size, path: path}

  @tag spec: "ontic.repo_backfill.tail_peer"
  test "a peer with backfill_tail sends the new part alone, and an older one is cut here",
       %{project: project} do
    {:ok, project} = Projects.update(:owner, project, %{repo_key: "acme/tail-#{project.slug}"})
    FleetStub.use_stub!()
    test = self()
    whole = ~s({"n":1}\n{"n":2}\n{"n":3}\n)
    prefix = sha(~s({"n":1}\n))

    serve = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = Jason.decode!(body)
      send(test, {:fetch, params})

      {status, bytes} =
        cond do
          params["prefix_sha256"] == "stale" -> {409, ~s({"error":"x","reason":"changed"})}
          params["offset"] == 8 -> {200, binary_part(whole, 8, byte_size(whole) - 8)}
          true -> {200, whole}
        end

      conn
      |> Plug.Conn.put_resp_header("x-ontic-sha256", sha(bytes))
      |> Plug.Conn.send_resp(status, bytes)
    end

    old = put_in(FleetStub.snapshot(), ["capabilities", "backfill_sessions"], true)
    new = put_in(old, ["capabilities", "backfill_tail"], true)
    FleetStub.online!("new-peer", new, serve)
    FleetStub.online!("old-peer", old, serve)
    dir = Ontic.TestTmp.dir!("tail-pull")
    s = fn host -> %{host: host, harness: :claude, profile: "work", session_id: "s1"} end

    assert {:ok, %{size: 16}} =
             SessionPull.fetch(project, s.("new-peer"), Path.join(dir, "new.jsonl"),
               offset: 8,
               prefix_sha256: prefix
             )

    assert_received {:fetch, %{"offset" => 8, "prefix_sha256" => ^prefix}}
    assert File.read!(Path.join(dir, "new.jsonl")) == ~s({"n":2}\n{"n":3}\n)

    # The older peer is asked exactly as before, and the part is cut here.
    assert {:ok, %{size: 16}} =
             SessionPull.fetch(project, s.("old-peer"), Path.join(dir, "old.jsonl"),
               offset: 8,
               prefix_sha256: prefix
             )

    assert_received {:fetch, body}
    assert Map.keys(body) |> Enum.sort() == ~w(domain profile repo_key session_id)
    assert File.read!(Path.join(dir, "old.jsonl")) == ~s({"n":2}\n{"n":3}\n)
    assert File.ls!(dir) |> Enum.sort() == ["new.jsonl", "old.jsonl"]

    assert {:error, :changed} =
             SessionPull.fetch(project, s.("old-peer"), Path.join(dir, "bad.jsonl"),
               offset: 8,
               prefix_sha256: sha("other")
             )

    assert {:error, :changed} =
             SessionPull.fetch(project, s.("new-peer"), Path.join(dir, "stale.jsonl"),
               offset: 8,
               prefix_sha256: "stale"
             )

    assert File.ls!(dir) |> Enum.sort() == ["new.jsonl", "old.jsonl"]
  end
end
