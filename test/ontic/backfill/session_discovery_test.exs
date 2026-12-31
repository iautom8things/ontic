Code.require_file("harness_sessions_helper.exs", __DIR__)

defmodule Ontic.Backfill.SessionDiscoveryTest do
  # Finding a repo's Claude sessions on this host: the cwd decides, never a
  # folder name; symlinks, subagents and Ontic's own sessions stay out; and
  # the domain comes from explicit profile rows and the catalog entry.
  use Ontic.DataCase, async: true, group: :logins

  @moduletag :backfill

  import Ontic.HarnessSessionsHelper

  alias Ontic.{Domains, ToolsHelpers}
  alias Ontic.Backfill.SessionDiscovery
  alias Ontic.Harness.History.Claude
  alias Ontic.Repos.Catalog

  setup do
    u = System.unique_integer([:positive])
    root = Ontic.TestTmp.dir!("discovery")
    paths = Ontic.Env.fetch!(Ontic.Paths)
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(paths, :state, Path.join(root, "state")))
    Ontic.TestEnv.put(SessionDiscovery, catalog_wait_ms: 0)

    names = %{work: "wk-#{u}", personal: "pe-#{u}", unmapped: "un-#{u}"}
    homes = Map.new(names, fn {kind, _name} -> {kind, Path.join(root, "home-#{kind}")} end)
    registry = Path.join(root, "registry")
    File.mkdir_p!(Path.join(registry, "claude-profiles"))

    File.write!(
      Path.join([registry, "claude-profiles", "config.json"]),
      Jason.encode!(%{
        "profiles" =>
          Map.new(names, fn {kind, name} -> {name, %{"config_dir" => homes[kind]}} end)
      })
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: registry)
    Ontic.TestEnv.put(Ontic.Harness.Antigravity, home: Path.join(root, "gemini"))
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, names.work}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, names.personal}, :personal)

    repo = Path.join(root, "harbor")
    File.mkdir_p!(repo)
    :ok = Catalog.put_for_test(entry("acme/harbor", repo, :work))

    %{root: root, repo: repo, names: names, homes: homes, key: "acme/harbor", registry: registry}
  end

  defp entry(key, path, domain) do
    %{
      repo_key: key,
      remote_owner: "acme",
      basename: Path.basename(path),
      display_name: Path.basename(path),
      path: path,
      alternate_paths: [],
      domain: domain,
      domain_source: :domain_rule,
      bw_listed?: false,
      last_activity_at: DateTime.utc_now()
    }
  end

  # A Claude session file under `home`, filed under `dir_for` (a cwd whose
  # Claude dir name holds it) and starting in `cwd`.
  defp session!(home, cwd, opts \\ []) do
    id = Keyword.get(opts, :id, Ecto.UUID.generate())
    dir = Path.join([home, "projects", Claude.project_dir(Keyword.get(opts, :dir_for, cwd))])
    File.mkdir_p!(dir)
    at = Keyword.get(opts, :at, ~U[2026-12-01 09:00:00Z])

    lines =
      [
        %{"type" => "summary", "summary" => "warm-up"},
        %{
          "type" => "user",
          "cwd" => cwd,
          "sessionId" => id,
          "timestamp" => DateTime.to_iso8601(at)
        },
        %{
          "type" => "assistant",
          "cwd" => cwd,
          "timestamp" => at |> DateTime.add(600) |> DateTime.to_iso8601()
        }
      ]

    path = Path.join(dir, id <> ".jsonl")
    File.write!(path, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
    File.touch!(path, Keyword.get(opts, :mtime, DateTime.to_unix(DateTime.add(at, 900))))
    id
  end

  defp discover(ctx, opts \\ []) do
    params = %{repo_key: ctx.key, workdir: nil, domain: Keyword.get(opts, :domain, :work)}

    {:ok, result} =
      SessionDiscovery.discover(params, Keyword.merge([now: ~U[2026-12-10 12:00:00Z]], opts))

    result
  end

  defp ids(result), do: result.sessions |> Enum.map(& &1.session_id) |> Enum.sort()

  @tag spec: "ontic.repo_backfill.discovery_by_cwd"
  test "a folder name only nominates: harbor never takes harbor_client or another repo's cwd",
       ctx do
    ours = session!(ctx.homes.work, ctx.repo)
    inside = session!(ctx.homes.work, Path.join(ctx.repo, "lib"), dir_for: ctx.repo)

    # harbor_client's Claude dir name starts with harbor's, and a session
    # filed under harbor's dir that ran in another repo.
    client = Path.join(ctx.root, "harbor_client")
    File.mkdir_p!(client)
    _theirs = session!(ctx.homes.work, client)
    moved = session!(ctx.homes.work, client, dir_for: ctx.repo)

    # Ontic's own state never counts, even under the repo's dir name.
    _state = session!(ctx.homes.work, Path.join(ctx.root, "state/worktrees/x"), dir_for: ctx.repo)

    result = discover(ctx)
    assert result.status == :ok
    assert ids(result) == Enum.sort([ours, inside])
    assert Enum.all?(result.sessions, &(&1.worktree in ["harbor", "lib"]))
    refute Enum.any?(result.sessions, &Map.has_key?(&1, :text))

    params = %{repo_key: ctx.key, domain: :work}

    assert {:ok, %{path: path, size: size}} =
             SessionDiscovery.locate(params, %{profile: ctx.names.work, session_id: ours})

    assert File.stat!(path).size == size

    assert {:error, :not_found} =
             SessionDiscovery.locate(params, %{profile: ctx.names.work, session_id: moved})

    assert {:error, :not_found} =
             SessionDiscovery.locate(params, %{
               profile: ctx.names.work,
               session_id: "../../etc/passwd"
             })
  end

  @tag spec: "ontic.repo_backfill.discovery_safety"
  test "symlinks, subagent files and Ontic's own sessions stay out, and missing repos report status",
       ctx do
    ours = session!(ctx.homes.work, ctx.repo)
    dir = Path.join([ctx.homes.work, "projects", Claude.project_dir(ctx.repo)])

    # A symlinked file and a symlinked folder that look like the repo's.
    elsewhere = Ontic.TestTmp.dir!("elsewhere")
    real = session!(elsewhere, ctx.repo)
    real_file = Path.join([elsewhere, "projects", Claude.project_dir(ctx.repo), real <> ".jsonl"])
    File.ln_s!(real_file, Path.join(dir, Ecto.UUID.generate() <> ".jsonl"))

    File.ln_s!(
      Path.join([elsewhere, "projects", Claude.project_dir(ctx.repo)]),
      Path.join([ctx.homes.work, "projects", Claude.project_dir(ctx.repo) <> "-linked"])
    )

    # A subagent's own file beside the session.
    File.mkdir_p!(Path.join([dir, ours, "subagents"]))

    File.cp!(
      Path.join(dir, ours <> ".jsonl"),
      Path.join([dir, ours, "subagents", "agent-a1.jsonl"])
    )

    # A session Ontic ran itself.
    seeded = ToolsHelpers.seed!()
    mine = session!(ctx.homes.work, ctx.repo)
    ToolsHelpers.session!(seeded.pm, %{harness_session_id: mine})

    result = discover(ctx)
    assert ids(result) == [ours]
    assert result.skipped_ontic_sessions == 1
    assert %{status: :repo_not_on_host, sessions: []} = discover(%{ctx | key: "acme/elsewhere"})
    assert %{status: :no_remote_key} = discover(%{ctx | key: nil})
  end

  @tag spec: "ontic.repo_backfill.discovery_domains"
  test "only mapped profiles are read: a work repo lists personal sessions unchecked, a personal project never reads work",
       ctx do
    work = session!(ctx.homes.work, ctx.repo)
    personal = session!(ctx.homes.personal, ctx.repo)
    _unmapped = session!(ctx.homes.unmapped, ctx.repo)

    result = discover(ctx)
    assert ids(result) == Enum.sort([work, personal])
    by_id = Map.new(result.sessions, &{&1.session_id, &1})
    assert %{profile_domain: :work, checked?: true} = by_id[work]
    assert %{profile_domain: :personal, checked?: false} = by_id[personal]

    # A personal project never takes a work repo's sessions.
    assert %{status: :domain_mismatch, sessions: []} = discover(ctx, domain: :personal)

    # A personal repo scans the personal profile alone.
    personal_repo = Path.join(ctx.root, "diary")
    File.mkdir_p!(personal_repo)
    :ok = Catalog.put_for_test(entry("me/diary", personal_repo, :personal))
    mine = session!(ctx.homes.personal, personal_repo)
    _work_side = session!(ctx.homes.work, personal_repo)

    assert ids(discover(%{ctx | key: "me/diary"}, domain: :personal)) == [mine]
  end

  @tag spec: "ontic.repo_backfill.discovery_defaults"
  test "live, over-cap and old sessions show with reasons and are not pre-selected", ctx do
    now = ~U[2026-12-10 12:00:00Z]
    settled = session!(ctx.homes.work, ctx.repo, at: ~U[2026-12-01 09:00:00Z])
    live = session!(ctx.homes.work, ctx.repo, at: now, mtime: DateTime.to_unix(now) - 60)
    old = session!(ctx.homes.work, ctx.repo, at: ~U[2026-06-01 09:00:00Z])
    big = session!(ctx.homes.work, ctx.repo, at: ~U[2026-12-02 09:00:00Z])

    # A sparse file over 512 MiB: its head still holds the cwd.
    path = Path.join([ctx.homes.work, "projects", Claude.project_dir(ctx.repo), big <> ".jsonl"])
    {:ok, io} = :file.open(path, [:read, :write, :raw, :binary])
    {:ok, _} = :file.position(io, SessionDiscovery.size_cap() + 1)
    :ok = :file.write(io, "\n")
    :ok = :file.close(io)
    File.touch!(path, DateTime.to_unix(~U[2026-12-02 10:00:00Z]))

    by_id = Map.new(discover(ctx, now: now).sessions, &{&1.session_id, &1})
    assert %{checked?: true, live?: false, over_cap?: false, recent?: true} = by_id[settled]
    assert %{checked?: false, live?: true} = by_id[live]
    assert %{checked?: false, recent?: false} = by_id[old]
    assert %{checked?: false, over_cap?: true} = by_id[big]
  end

  ## Codex, Antigravity and Grok (BF3)

  defp by_harness(result, harness),
    do: result.sessions |> Enum.filter(&(&1.harness == harness)) |> Enum.map(& &1.session_id)

  @tag spec: "ontic.repo_backfill.harness_discovery"
  test "Codex threads come from its read-only index: subagents, other repos and paths that leave the home stay out",
       ctx do
    home = profile!(ctx.registry, :codex, "cx-work", Path.join(ctx.root, "codex"), :work)
    {ours, ours_path} = codex_rollout!(home, ctx.repo)
    {sub, sub_path} = codex_rollout!(home, ctx.repo, source: %{"subagent" => %{"thread" => "x"}})
    client = Path.join(ctx.root, "harbor_client")
    :ok = Catalog.put_for_test(entry("acme/harbor_client", client, :work))
    {theirs, theirs_path} = codex_rollout!(home, client)

    # A row whose rollout lies outside the home, and one behind a symlink.
    outside = Ontic.TestTmp.dir!("codex-outside")
    {far, far_path} = codex_rollout!(outside, ctx.repo)
    {linked, linked_real} = codex_rollout!(outside, ctx.repo, dir: "sessions/2026/12/02")
    File.mkdir_p!(Path.join(home, "sessions/2026/12/02"))
    linked_path = Path.join([home, "sessions/2026/12/02", Path.basename(linked_real)])
    File.ln_s!(linked_real, linked_path)

    db =
      codex_index!(home, [
        %{id: ours, cwd: ctx.repo, rollout_path: ours_path},
        %{
          id: sub,
          cwd: ctx.repo,
          rollout_path: sub_path,
          source: ~s({"subagent":{"thread":"x"}})
        },
        %{id: theirs, cwd: client, rollout_path: theirs_path},
        %{id: far, cwd: ctx.repo, rollout_path: far_path},
        %{id: linked, cwd: ctx.repo, rollout_path: linked_path},
        %{id: "../etc", cwd: ctx.repo, rollout_path: ours_path}
      ])

    before = File.stat!(db)
    result = discover(ctx)

    assert by_harness(result, :codex) == [ours]

    assert [%{profile: "cx-work", worktree: "harbor", checked?: true}] =
             Enum.filter(result.sessions, &(&1.harness == :codex))

    # The index is read, never written: no -wal or -shm appears.
    assert File.stat!(db).mtime == before.mtime
    refute File.exists?(db <> "-wal")
    refute File.exists?(db <> "-shm")

    params = %{repo_key: ctx.key, domain: :work}

    assert {:ok, %{path: ^ours_path}} =
             SessionDiscovery.locate(params, %{
               harness: :codex,
               profile: "cx-work",
               session_id: ours
             })

    for id <- [sub, theirs, far, linked] do
      assert {:error, :not_found} =
               SessionDiscovery.locate(params, %{
                 harness: :codex,
                 profile: "cx-work",
                 session_id: id
               })
    end
  end

  @tag spec: "ontic.repo_backfill.harness_discovery"
  test "Antigravity conversations match by workspace folder: another domain refuses the whole conversation and another repo marks it multi-repo",
       ctx do
    home = Path.join(ctx.root, "gemini")
    {:ok, _} = Domains.set_profile_domain(:owner, {:antigravity, "default"}, :work)
    sibling = Path.join(ctx.root, "hermes")
    :ok = Catalog.put_for_test(entry("acme/hermes", sibling, :work))
    diary = Path.join(ctx.root, "diary")
    :ok = Catalog.put_for_test(entry("me/diary", diary, :personal))
    file = &("file://" <> URI.encode(&1))

    [ours, multi, crossed, child, linked, bad] = for _ <- 1..6, do: Ecto.UUID.generate()

    agy!(home, [
      %{id: ours, uris: [file.(Path.join(ctx.repo, "lib"))]},
      %{id: multi, uris: [file.(ctx.repo), file.(sibling)]},
      %{id: crossed, uris: [file.(ctx.repo), file.(diary)]},
      %{id: child, uris: [file.(ctx.repo)], parent: ours},
      %{id: linked, uris: [file.(ctx.repo)], transcript: false},
      %{id: bad, uris: [file.(ctx.repo), "https://example.com/repo"]}
    ])

    # A transcript behind a symlinked folder never counts.
    real = agy_transcript!(Ontic.TestTmp.dir!("agy-elsewhere"), linked, agy_turn())

    File.ln_s!(
      real |> Path.dirname() |> Path.dirname(),
      Path.join([home, "antigravity-cli", "brain", linked, ".system_generated"])
      |> tap(&File.mkdir_p!(Path.dirname(&1)))
    )

    result = discover(ctx)
    assert Enum.sort(by_harness(result, :antigravity)) == Enum.sort([ours, multi])
    by_id = Map.new(result.sessions, &{&1.session_id, &1})
    assert %{multi_repo?: false, checked?: true, worktree: "lib"} = by_id[ours]
    assert %{multi_repo?: true, checked?: false} = by_id[multi]
    assert by_id[ours].first_at == ~U[2026-12-02 09:00:00Z]

    # An index that cannot be read says so instead of listing nothing.
    File.write!(Path.join([home, "antigravity-cli", "conversation_summaries.db"]), "not sqlite")
    assert %{notes: ["Antigravity index unreadable"]} = discover(ctx)
  end
end
