Code.require_file("fixtures.exs", __DIR__)

defmodule Ontic.Worktrees.TrashTest do
  # Real git and real folders: what goes here is gone, so nothing stands in for git's answer.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :ops
  @moduletag spec: "ontic.worktrees.trash"

  import ExUnit.CaptureLog
  import Ontic.WorktreeFixtures, only: [fake_wt!: 1, git_calls: 1]

  alias Ontic.Jobs.WorktreeSweep
  alias Ontic.PrWatcher.Watch
  alias Ontic.{Repo, Worktrees}
  alias Ontic.Worktrees.Trash

  setup do
    Ontic.TestEnv.put(Worktrees.Status, impl: Worktrees.Status)
    room(0.0)
    root = Ontic.TestTmp.physical_dir!("trash")
    origin = Path.join(root, "origin")
    File.mkdir_p!(origin)
    git!(origin, ~w(init -q -b main))
    File.write!(Path.join(origin, ".gitignore"), "_build/\nnode_modules\n")
    git!(origin, ~w(add .))
    commit!(origin, "init")
    git!(root, ~w(clone -q origin app))
    %{repo: Path.join(root, "app")}
  end

  # The part of the disk that must be free.
  defp room(free, whole \\ true), do: Ontic.TestEnv.put(Trash, least_free: free, whole: whole)

  # A disk of which `free` says how many percent are free. It must be 20.
  defp disk(free) do
    df = fn _folders, _timeout -> "/dev/data 104857600 0 #{free.() * 1_048_576} 1% /data\n" end
    Ontic.TestEnv.put(Trash, least_free: 0.2, whole: true, df: df)
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp commit!(dir, message) do
    author = ~w(-c user.name=Ontic -c user.email=test@ontic.invalid)
    git!(dir, author ++ ["commit", "-q", "--allow-empty", "-m", message])
  end

  # A worktree as `wt rm` leaves it: moved to the trash, without its branch, with a build.
  defp put_away!(repo, name, hours, change \\ fn _path -> :ok end) do
    home = Path.join(Path.dirname(repo), "app-" <> name)
    git!(repo, ["worktree", "add", "-q", "-b", name, home])
    change.(home)
    git!(home, ~w(checkout -q --detach))
    File.mkdir_p!(Path.join(home, "_build/test"))
    File.write!(Path.join(home, "_build/test/app.beam"), String.duplicate("x", 300_000))
    File.write!(Path.join([repo, ".git/worktrees", "app-" <> name, "wt-path"]), home)

    second = DateTime.utc_now() |> DateTime.add(-hours, :hour) |> DateTime.to_unix()
    trash = Path.join(Path.dirname(repo), ".wt-trash")
    File.mkdir_p!(trash)
    path = Path.join(trash, "app-#{name}.#{second}")
    git!(repo, ["worktree", "move", home, path])
    path
  end

  defp built?(path), do: File.exists?(Path.join(path, "_build/test/app.beam"))

  test "after 12 hours only what is nowhere else stays", %{repo: repo} do
    gone = put_away!(repo, "gone", 13)
    young = put_away!(repo, "young", 11)

    # A squashed pull request: its commit is on no branch of origin.
    squashed = put_away!(repo, "squashed", 13, &commit!(&1, "squashed"))
    watch!(git!(squashed, ~w(rev-parse HEAD)), :merged)

    unpushed = put_away!(repo, "unpushed", 13, &commit!(&1, "mine"))
    closed = put_away!(repo, "closed", 13, &commit!(&1, "closed"))
    watch!(git!(closed, ~w(rev-parse HEAD)), :closed)

    changed =
      put_away!(repo, "changed", 13, &File.write!(Path.join(&1, ".gitignore"), "_build/\n"))

    untracked = put_away!(repo, "untracked", 13, &File.write!(Path.join(&1, "notes.txt"), "mine"))
    locked = put_away!(repo, "locked", 13)
    git!(repo, ["worktree", "lock", locked])
    used = put_away!(repo, "used", 13)
    works_in!(Path.join(used, "_build"))

    assert :ok = Trash.empty([repo])
    refute File.exists?(gone)
    refute File.exists?(squashed)

    for path <- [young, unpushed, closed, changed, untracked, locked, used],
        do: assert(built?(path), path)

    # Git has forgotten it, and its branch is still there.
    refute git!(repo, ~w(worktree list)) =~ "app-gone"
    assert Worktrees.branch_exists?(repo, "gone")

    # A full disk changes nothing for these.
    room(1.1)
    assert :ok = Trash.empty([repo])
    refute File.exists?(young)

    for path <- [unpushed, closed, changed, untracked, locked, used],
        do: assert(built?(path), path)
  end

  test "on a short disk the builds go first, then the oldest worktrees, until it has room", %{
    repo: repo
  } do
    # What git ignores in any other folder stays with the worktree.
    [older, newer] =
      for {name, hours} <- [{"older", 5}, {"newer", 2}] do
        put_away!(repo, name, hours, fn path ->
          File.mkdir_p!(Path.join(path, "lib/node_modules"))
          File.write!(Path.join(path, "lib/node_modules/x.bin"), String.duplicate("x", 200_000))
        end)
      end

    # One build is enough.
    disk(fn -> if built?(older), do: 19, else: 20 end)
    assert :ok = Trash.empty([repo])
    refute built?(older)
    assert built?(newer)

    disk(fn -> if built?(newer), do: 19, else: 20 end)
    assert :ok = Trash.empty([repo])
    assert File.dir?(older) and File.dir?(newer)
    refute built?(newer)

    disk(fn -> if File.dir?(older), do: 19, else: 20 end)
    assert :ok = Trash.empty([repo])
    refute File.exists?(older)
    assert File.dir?(newer)

    room(1.1)
    assert :ok = Trash.empty([repo])
    refute File.exists?(newer)
  end

  test "where whole folders stay, as on macOS, only builds go and only for room", %{repo: repo} do
    old = put_away!(repo, "old", 100)
    room(0.0, false)
    assert :ok = Trash.empty([repo])
    assert built?(old)

    room(1.1, false)
    assert :ok = Trash.empty([repo])
    assert File.exists?(Path.join(old, ".gitignore"))
    refute built?(old)
  end

  test "a folder that a start is bringing back stays", %{repo: repo} do
    path = put_away!(repo, "back", 13)
    home = Path.join(Path.dirname(repo), "app-back")

    job =
      Worktrees.locked(home, fn ->
        job = Task.async(fn -> Trash.empty([repo]) end)
        refute Task.yield(job, 300)
        git!(repo, ["worktree", "move", path, home])
        job
      end)

    assert :ok = Task.await(job, 10_000)
    assert built?(home)
  end

  test "the job empties the trash of the listed repos, and runs nothing without wt", %{repo: repo} do
    home = Path.join(Path.dirname(repo), "app-1798653422")
    git!(repo, ["worktree", "add", "-q", "-b", "work", home])
    path = put_away!(repo, "gone", 13)

    :ok =
      Ontic.Repos.Catalog.put_for_test(%{
        repo_key: "me/app",
        display_name: "app",
        domain: :personal,
        path: repo
      })

    Ontic.TestEnv.put(Worktrees, env: [{"PATH", "/usr/bin:/bin"}])
    assert :ok = perform_job(WorktreeSweep, %{only: "trash"})
    assert File.dir?(path)

    fake_wt!(%{})
    room(1.1)
    send(self(), {:repos_catalog_updated, 1})
    assert :ok = perform_job(WorktreeSweep, %{only: "trash"})
    refute File.exists?(path)
    assert File.dir?(home)
  end

  test "the job empties the trash of a project's repo that the list misses, and each repo once",
       %{repo: repo} do
    listed = put_away!(repo, "listed", 13)

    # The scan of the list goes through no symlink, so it holds nothing under this one.
    root = Path.dirname(repo)
    File.mkdir_p!(Path.join(root, "disk"))
    File.ln_s!(Path.join(root, "disk"), Path.join(root, "link"))
    git!(root, ~w(clone -q origin disk/other))
    missed = put_away!(Path.join(root, "disk/other"), "missed", 13)

    :ok =
      Ontic.Repos.Catalog.put_for_test(%{
        repo_key: "me/app",
        display_name: "app",
        domain: :personal,
        path: repo
      })

    File.ln_s!(repo, Path.join(root, "app-link"))

    for {slug, folder} <- [{"other", "link/other"}, {"same", "app-link"}, {"plain", "disk"}] do
      attrs = %{name: slug, slug: slug, domain: :personal, workdir: Path.join(root, folder)}
      {:ok, _project} = Ontic.Projects.create(:owner, attrs)
    end

    log = fake_wt!(%{"drop-databases" => "echo '[]'"})
    send(self(), {:repos_catalog_updated, 1})
    assert :ok = perform_job(WorktreeSweep, %{only: "trash"})
    refute File.exists?(listed)
    refute File.exists?(missed)
    assert git_calls(log) == ["drop-databases --json", "drop-databases --json"]
  end

  test "one line in the log names what went and what the disk has free before and after", %{
    repo: repo
  } do
    Logger.put_module_level(Trash, :info)
    on_exit(fn -> Logger.delete_module_level(Trash) end)
    old = put_away!(repo, "old", 13)
    young = put_away!(repo, "young", 2)
    disk(fn -> if File.dir?(old), do: 27, else: 30 end)

    assert capture_log(fn -> assert :ok = Trash.empty([repo]) end) =~
             "emptied the worktree trash, 27.0 GB free on /data before, 30.0 GB after, " <>
               "1 over 12 hours old: #{Path.basename(old)} (over 12 hours old)\n"

    disk(fn -> if built?(young), do: 19, else: 20 end)

    assert capture_log(fn -> assert :ok = Trash.empty([repo]) end) =~
             "1 only the builds: #{Path.basename(young)} (only the builds)"

    # Nothing goes, so there is no line.
    refute capture_log(fn -> assert :ok = Trash.empty([repo]) end) =~ "emptied"
  end

  test "after whole worktrees went, wt drops their test databases, once in each repo", %{
    repo: repo
  } do
    put_away!(repo, "one", 13)
    put_away!(repo, "two", 14)
    answer = ~s([{"name":"app_test_wt1","dropped":true},{"name":"app_test_wt2","dropped":false}])
    log = fake_wt!(%{"drop-databases" => "[ \"$PWD\" = #{repo} ] && echo '#{answer}'"})

    assert capture_log(fn -> assert :ok = Trash.empty([repo]) end) =~ "could not drop 1 test"
    assert git_calls(log) == ["drop-databases --json"]

    # Nothing went, so there is nothing to drop.
    kept = put_away!(repo, "kept", 1)
    assert :ok = Trash.empty([repo])
    assert File.dir?(kept)

    # Where whole folders stay, as on macOS, no database goes either.
    room(1.1, false)
    assert :ok = Trash.empty([repo])
    assert git_calls(log) == ["drop-databases --json"]
  end

  test "a wt without the command does no harm, and one that fails is a line in the log", %{
    repo: repo
  } do
    path = put_away!(repo, "old-wt", 13)
    fake_wt!(%{"drop-databases" => "echo 'wt: usage:' >&2; echo '  wt new BRANCH' >&2; exit 1"})
    refute capture_log(fn -> assert :ok = Trash.empty([repo]) end) =~ "drop-databases"
    refute File.exists?(path)

    path = put_away!(repo, "no-postgres", 13)
    fake_wt!(%{"drop-databases" => "echo 'wt: could not read the databases' >&2; exit 1"})

    assert capture_log(fn -> assert :ok = Trash.empty([repo]) end) =~
             "could not read the databases"

    refute File.exists?(path)
  end

  defp watch!(commit, status) do
    Repo.insert!(%Watch{
      repo_slug: "me/app",
      pr_number: System.unique_integer([:positive]),
      domain: :personal,
      target_kind: :thread,
      target_ref: Ecto.UUID.generate(),
      status: status,
      head_sha: commit,
      expires_at: DateTime.utc_now()
    })
  end

  # A program that works in the folder until the test ends.
  defp works_in!(dir) do
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [:binary, cd: dir, args: ["-c", "echo on; cat"]])

    assert_receive {^port, {:data, "on\n"}}, 5_000
    on_exit(fn -> if Port.info(port), do: Port.close(port) end)
  end
end
