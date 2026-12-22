defmodule Ontic.Host.StarterBoardTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :host

  alias Ontic.{Bw, Context, Ontology, Repos, Workers}
  alias Ontic.Bw.{Links, Provision}
  alias Ontic.Repos.Starter

  setup do
    # The real worker launches Git outside the fixture command helper.
    overrides = for {"GIT_" <> _ = key, _} <- System.get_env(), key != "GIT_PAGER", do: key

    assert overrides == [],
           "Run the host board tests without Git overrides: #{inspect(overrides)}"

    root = Ontic.TestTmp.physical_dir!("starter-board")
    repo = Path.join(root, "demo")
    git(root, ~w(init -q -b main demo))
    identity(repo)
    File.write!(Path.join(repo, "README.md"), "We use PostgreSQL for events.\n")
    git(repo, ~w(add README.md))
    git(repo, ~w(commit -qm first))
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, root))
    put_env(Bw, impl: Bw.CLI, boards: [])
    put_env(Bw.CLI, env: [{"HOME", root}, {"XDG_DATA_HOME", root}])
    put_env(Ontic.Worktrees, impl: Ontic.Worktrees)
    %{root: root, repo: repo, id: Ecto.UUID.generate()}
  end

  defp identity(dir) do
    git(dir, ~w(config user.name Test))
    git(dir, ~w(config user.email test@example.test))
  end

  defp git(dir, args) do
    env = for {"GIT_" <> _ = key, _} <- System.get_env(), do: {key, nil}
    assert {output, 0} = System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
    String.trim(output)
  end

  @tag spec: "ontic.worktrees.board_identity"
  test "a detached checkout shares its board and divergence leaves both tips intact", %{
    root: root,
    repo: repo,
    id: id
  } do
    assert {:ok, ^repo} = Provision.ensure(repo, "demo", id)
    detached = Path.join(root, "detached")
    git(repo, ["worktree", "add", "--detach", detached])
    assert {:ok, ^detached} = Provision.ensure(detached, "demo", id)
    assert Bw.Identity.ensure!(repo) == Bw.Identity.ensure!(detached)
    fork = Path.join(root, "fork")
    git(root, ["clone", repo, fork])
    identity(fork)
    assert {:ok, ^fork} = Provision.ensure(fork, "demo", Ecto.UUID.generate())

    for dir <- [repo, fork] do
      assert {:ok, _} = Bw.CLI.run(["-C", dir, "create", Path.basename(dir)], provision: true)
    end

    tips = Enum.map([repo, fork], &git(&1, ~w(rev-parse beadwork)))
    assert {:error, :tracking_failed} = Provision.ensure(fork, "demo", Ecto.UUID.generate())
    assert tips == Enum.map([repo, fork], &git(&1, ~w(rev-parse beadwork)))
  end

  @tag spec: "ontic.workers.req.local_board"
  test "repointing a tracked origin cannot attach an unrelated board", %{
    repo: repo,
    root: root,
    id: id
  } do
    assert {:ok, ^repo} = Provision.ensure(repo, "demo", id)
    git(root, ~w(clone -q demo fork))
    fork = Path.join(root, "fork")
    identity(fork)
    project = Ecto.UUID.generate()
    assert {:ok, ^fork} = Provision.ensure(fork, "demo", project)
    tip = git(fork, ~w(rev-parse beadwork))

    git(root, ~w(init -q -b main other))
    other = Path.join(root, "other")
    identity(other)
    assert {:ok, ^other} = Provision.ensure(other, "other", Ecto.UUID.generate())
    git(fork, ["remote", "set-url", "origin", other])
    assert git(fork, ["rev-parse", "--abbrev-ref", "beadwork@{upstream}"]) == "origin/beadwork"
    assert {:error, :tracking_failed} = Provision.ensure(fork, "demo", project)
    assert git(fork, ~w(rev-parse beadwork)) == tip
  end

  @tag spec: "ontic.workers.req.local_board"
  test "fetching a board ignores configured destinations in local branches", %{
    repo: repo,
    root: root,
    id: id
  } do
    assert {:ok, ^repo} = Provision.ensure(repo, "demo", id)
    git(root, ~w(clone -q demo fork))
    fork = Path.join(root, "fork")
    identity(fork)
    git(fork, ~w(branch keep main))
    keep = git(fork, ~w(rev-parse keep))
    git(fork, ~w(config --add remote.origin.fetch +refs/heads/beadwork:refs/heads/keep))
    before = git(fork, ~w(config --get-all remote.origin.fetch))

    assert {:ok, ^fork} = Provision.ensure(fork, "demo", Ecto.UUID.generate())
    assert git(fork, ~w(rev-parse keep)) == keep
    assert git(fork, ~w(rev-parse beadwork)) == git(repo, ~w(rev-parse beadwork))

    assert git(fork, ~w(config --get-all remote.origin.fetch)) == before
  end

  @tag spec: "ontic.workers.req.local_board"
  test "an untracked board can be ahead without publishing its ticket", %{
    root: root,
    repo: repo,
    id: id
  } do
    assert {:ok, ^repo} = Provision.ensure(repo, "demo", id)
    git(root, ~w(clone -q --bare demo upstream))
    git(repo, ~w(remote add origin ../upstream))
    upstream = Path.join(root, "upstream")
    before = git(upstream, ~w(rev-parse beadwork))
    assert {:ok, _} = Bw.CLI.run(["-C", repo, "create", "Local ticket"], provision: true)
    tip = git(repo, ~w(rev-parse beadwork))
    assert git(repo, ~w(rev-parse beadwork^)) == before
    assert {:ok, ^repo} = Provision.ensure(repo, "demo", id)
    assert git(repo, ["rev-parse", "--abbrev-ref", "beadwork@{upstream}"]) == "origin/beadwork"
    assert git(repo, ~w(rev-parse beadwork)) == tip
    assert git(upstream, ~w(rev-parse beadwork)) == before
  end

  @tag spec: "ontic.workers.req.local_board"
  test "unrelated board histories never acquire tracking", %{root: root, repo: repo, id: id} do
    assert {:ok, ^repo} = Provision.ensure(repo, "demo", id)
    tip = git(repo, ~w(rev-parse beadwork))
    git(root, ~w(init -q -b main other))
    other = Path.join(root, "other")
    identity(other)
    assert {:ok, ^other} = Provision.ensure(other, "other", Ecto.UUID.generate())
    git(repo, ~w(remote add origin ../other))
    assert {:error, :tracking_failed} = Provision.ensure(repo, "demo", id)
    assert git(repo, ~w(rev-parse beadwork)) == tip
    assert git(repo, ["for-each-ref", "--format=%(upstream)", "refs/heads/beadwork"]) == ""
  end

  @tag spec: "ontic.workers.req.local_board"
  test "setup and sync both choose backup before origin when both have boards", %{
    root: root,
    repo: repo,
    id: id
  } do
    assert {:ok, ^repo} = Provision.ensure(repo, "demo", id)
    origin_tip = git(repo, ~w(rev-parse beadwork))
    git(root, ~w(clone -q demo checkout))
    git(root, ~w(clone -q --single-branch demo backup))
    backup = Path.join(root, "backup")
    checkout = Path.join(root, "checkout")
    identity(checkout)
    identity(backup)
    git(backup, ~w(remote remove origin))
    git(backup, ~w(branch a/beadwork main))
    git(checkout, ["remote", "add", "backup", backup])
    project = Ecto.UUID.generate()

    assert {:error, :tracking_failed} = Provision.ensure(checkout, "demo", project)
    assert git(checkout, ~w(branch --list beadwork)) == ""
    assert git(backup, ~w(branch --list beadwork)) == ""

    assert {:ok, _} = Bw.CLI.run(["-C", backup, "init", "--prefix", "other"], provision: true)
    backup_tip = git(backup, ~w(rev-parse beadwork))
    refute backup_tip == origin_tip

    assert {:ok, ^checkout} = Provision.ensure(checkout, "demo", project)
    assert git(checkout, ~w(rev-parse beadwork)) == backup_tip

    assert git(checkout, ["rev-parse", "--abbrev-ref", "beadwork@{upstream}"]) ==
             "backup/beadwork"

    assert {:ok, _} = Bw.CLI.run(["-C", checkout, "create", "First ticket"], provision: true)
    ticket_tip = git(checkout, ~w(rev-parse beadwork))
    refute ticket_tip == backup_tip
    assert {:ok, _} = Bw.CLI.run(["-C", checkout, "sync"], provision: true)
    assert git(backup, ~w(rev-parse beadwork)) == ticket_tip
    assert git(repo, ~w(rev-parse beadwork)) == origin_tip

    git(checkout, ~w(branch --set-upstream-to=origin/beadwork beadwork))
    assert {:error, :tracking_failed} = Provision.ensure(checkout, "demo", project)
    assert git(checkout, ~w(rev-parse beadwork)) == ticket_tip
  end

  @tag spec: "ontic.workers.req.local_board"
  test "a retry restores tracking without moving a board one ticket behind", %{
    root: root,
    repo: repo,
    id: id
  } do
    assert {:ok, ^repo} = Provision.ensure(repo, "demo", id)
    git(root, ~w(clone -q demo fork))
    fork = Path.join(root, "fork")
    identity(fork)
    lock = Path.join(fork, ".git/config.lock")
    File.write!(lock, "")
    project = Ecto.UUID.generate()
    assert {:error, :tracking_failed} = Provision.ensure(fork, "demo", project)
    tip = git(fork, ~w(rev-parse beadwork))
    assert {:ok, _} = Bw.CLI.run(["-C", repo, "create", "New ticket"], provision: true)
    assert git(repo, ~w(rev-parse beadwork^)) == tip
    assert {:error, :tracking_failed} = Provision.ensure(fork, "demo", project)
    File.rm!(lock)
    assert {:ok, ^fork} = Provision.ensure(fork, "demo", project)
    assert git(fork, ~w(rev-parse beadwork)) == tip
    assert git(fork, ["rev-parse", "--abbrev-ref", "beadwork@{upstream}"]) == "origin/beadwork"
    assert git(fork, ~w(rev-parse origin/beadwork)) == git(repo, ~w(rev-parse beadwork))
    assert git(fork, ~w(branch --show-current)) == "main"
  end

  @tag spec: "ontic.workers.req.local_board"
  test "rejects flag prefixes and a symlink in place of a companion", %{
    repo: repo,
    id: id,
    root: root
  } do
    assert {:error, :invalid_repo} = Provision.ensure(repo, "-bad", id)
    dir = Links.companion(id)
    File.mkdir_p!(Path.dirname(dir))
    File.ln_s!(root, dir)
    assert {:error, :companion_failed} = Provision.ensure(repo, "demo", id)
    refute File.exists?(Path.join(root, ".git"))
  end

  @tag spec: "ontic.workers.req.local_board"
  test "a local non-board ref is never replaced", %{repo: repo, id: id} do
    git(repo, ~w(branch beadwork))
    git(repo, ~w(remote add origin ../missing))
    assert {:error, :invalid_board} = Provision.ensure(repo, "demo", id)
    refute File.exists?(Links.companion(id))
    assert git(repo, ~w(rev-parse beadwork)) == git(repo, ~w(rev-parse HEAD))
  end

  @tag spec: "ontic.workers.req.local_board"
  test "a single-branch clone discovers and tracks the remote board without widening other fetches",
       %{
         root: root,
         repo: repo,
         id: id
       } do
    assert {:ok, ^repo} = Provision.ensure(repo, "demo", id)
    git(root, ~w(clone -q --single-branch demo narrow))
    clone = Path.join(root, "narrow")
    identity(clone)
    git(clone, ~w(remote add backup ../missing))
    git(clone, ~w(update-ref refs/remotes/backup/beadwork HEAD))
    before = git(clone, ~w(config --get-all remote.origin.fetch))
    assert git(clone, ~w(branch -r --list origin/beadwork)) == ""

    assert {:ok, ^clone} = Provision.ensure(clone, "other", Ecto.UUID.generate())
    assert git(clone, ~w(rev-parse beadwork)) == git(repo, ~w(rev-parse beadwork))
    assert git(clone, ["rev-parse", "--abbrev-ref", "beadwork@{upstream}"]) == "origin/beadwork"

    assert git(clone, ~w(config --get-all remote.origin.fetch)) ==
             before <> "\nrefs/heads/beadwork:refs/remotes/origin/beadwork"

    assert git(clone, ~w(branch --show-current)) == "main"
  end

  @tag spec: "ontic.workers.req.local_board"
  test "a read-only checkout gets a private companion", %{repo: repo, id: id} do
    dir = Path.join(repo, ".git")
    File.chmod!(dir, 0o555)

    try do
      assert {:ok, board} = Provision.ensure(repo, "demo", id)
      assert board == Links.companion(id)
      assert Bitwise.band(File.stat!(board).mode, 0o777) == 0o700
      assert git(repo, ~w(branch --list beadwork)) == ""
    after
      File.chmod!(dir, 0o755)
    end
  end

  @tag spec: "ontic.workers.req.local_board"
  @tag spec: "ontic.web.project.req.add_local_board"
  @tag spec: "ontic.ontology.req.starter_confirmation"
  @tag spec: "ontic.web.threads.req.starter_recall"
  test "an offline board launches from the source and a fresh brief cites the edited decision", %{
    repo: repo,
    seeded: seeded
  } do
    git(repo, ~w(remote add origin ../missing))
    commit = git(repo, ~w(rev-parse HEAD))
    File.write!(Path.join(repo, "README.md"), "We use SQLite.")

    entry = %{
      path: repo,
      repo_key: "test/demo",
      basename: "demo",
      display_name: "Demo",
      domain: :personal,
      domain_source: :domain_rule,
      remote_owner: nil,
      alternate_paths: [],
      bw_listed?: false,
      has_bw_board?: false,
      last_activity_at: DateTime.utc_now()
    }

    :ok = Repos.Catalog.put_for_test(entry)
    assert {:ok, project, [item]} = Starter.add(entry)
    assert item.text == "We use PostgreSQL for events."

    assert %{review: :confirmed} =
             Ontic.Repo.get_by!(Ontology.Fact,
               subject_id: project.repo_node_id,
               predicate: "belongs_to",
               object_node_id: project.node_id
             )

    assert Ontology.standing?(project.repo_node_id, "belongs_to", project.node_id)
    assert {:ok, fact} = Starter.keep(project, item, "Store events in PostgreSQL.")
    assert fact.review == :confirmed
    board = Links.companion(project.id)

    assert {:ok, %{"id" => ref}} =
             Bw.create(:owner, board, %{title: "Check events"}, links: false)

    assert {:ok, _} = Bw.close(:owner, board, ref, links: false)
    assert {:ok, _} = Bw.reopen(:owner, board, ref, links: false)
    assert {:ok, %{session_id: session}} = Workers.start(Workers.owner(project), ref)
    cwd = Ontic.Repo.get!(Ontic.Sessions.Session, session).cwd
    assert cwd == repo <> "-" <> ref
    common = ~w(rev-parse --path-format=absolute --git-common-dir)
    assert git(cwd, common) == git(repo, common)
    assert git(cwd, ~w(branch --show-current)) == ref

    put_env(Bw, impl: Bw.CLI, boards: [{repo, :personal}])
    assert Enum.any?(Bw.Boards.entries(), &(&1.path == repo))

    assert {brief, nil} =
             Context.build(seeded.pm, project, DateTime.utc_now(),
               domain: :personal,
               previous: nil,
               tools: []
             )

    refute brief =~ "Beadwork board: #{repo} "
    assert brief =~ "Beadwork board: #{board} "
    assert %{repo: ^repo} = Workers.Tickets.locate(board <> "/")
    assert brief =~ "Store events in PostgreSQL. [[#{fact.ref}]]"
    assert brief =~ "README.md:1 @ #{commit}"
    refute brief =~ "SQLite"

    assert {:ok, %{sources: [%{source: source, excerpt: excerpt}]}} =
             Ontology.explain(fact.ref, as: :owner)

    assert source.locator["commit"] == commit
    assert excerpt == item.text
  end
end
