defmodule Ontic.Repos.CatalogHostTest do
  # The catalog against what the real git writes: a fresh repo's config, a
  # linked worktree's .git file, a loose and a packed beadwork branch, an
  # opt-out set with git config, and the remotes local, credentialed and
  # Heroku checkouts carry. git runs with HOME in tmp and no system config.
  #
  # async: false -- scans through the global Ontic.Repos.Catalog GenServer, whose task reads bw_boards
  use Ontic.DataCase, async: false

  @moduletag :host

  alias Ontic.{Paths, Repos}
  alias Ontic.Repos.{Catalog, GitMeta}

  setup do
    # Catalog refuses roots under the system tmp folders, so the scanned
    # root sits in the checkout and goes when the test ends.
    root = Path.join(File.cwd!(), ".catalog-host-test-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    home = Ontic.TestTmp.dir!("catalog-host-home")

    on_exit(fn ->
      Catalog.reset!()
      File.rm_rf!(root)
    end)

    Catalog.reset!()
    Phoenix.PubSub.subscribe(Ontic.PubSub, "repos:catalog")
    %{root: root, home: home}
  end

  @tag spec: "ontic.platform.repo_catalog"
  test "reads identity, beadwork and opt-out from real git layouts", %{root: root, home: home} do
    hosted = repo!(home, root, "cedar", "git@github.com:Acme/Cedar.git")
    git!(home, hosted, ["branch", "beadwork"])
    assert File.regular?(Path.join(hosted, ".git/refs/heads/beadwork"))

    packed = repo!(home, root, "packed", "https://github.com/Acme/Packed.git")
    git!(home, packed, ["branch", "beadwork"])
    git!(home, packed, ["pack-refs", "--all"])
    refute File.exists?(Path.join(packed, ".git/refs/heads/beadwork"))
    assert File.read!(Path.join(packed, ".git/packed-refs")) =~ "refs/heads/beadwork"

    local = repo!(home, root, "local", "file://" <> Path.join(home, "upstream.git"))

    creds =
      repo!(home, root, "creds", "https://someone:synthetic-pass@github.com/Acme/Creds.git")

    heroku = repo!(home, root, "heroku", "https://git.heroku.com/example-hc-test.git")

    ignored = repo!(home, root, "ignored", "git@github.com:Acme/Ignored.git")
    git!(home, ignored, ["config", "ontic.ignore", "true"])

    linked = Path.join(root, "cedar-linked")
    git!(home, hosted, ["worktree", "add", "--quiet", "-b", "linked", linked])
    assert File.regular?(Path.join(linked, ".git"))

    assert {:ok, %{repo_key: "acme/cedar", remote_owner: "acme", has_bw_board?: true}} =
             GitMeta.read(hosted)

    assert {:ok, %{repo_key: "acme/packed", has_bw_board?: true}} = GitMeta.read(packed)
    assert {:ok, %{repo_key: "local:" <> local_key, remote_owner: nil}} = GitMeta.read(local)
    assert String.ends_with?(local_key, ":" <> Path.relative_to(local, Paths.home()))
    assert {:ok, %{repo_key: "acme/creds"} = meta} = GitMeta.read(creds)
    refute inspect(meta) =~ "synthetic-pass"

    assert {:ok, %{repo_key: "git.heroku.com/example-hc-test", remote_owner: nil}} =
             GitMeta.read(heroku)

    assert :ignored = GitMeta.read(ignored)
    assert {:ok, %{repo_key: "acme/cedar", has_bw_board?: true}} = GitMeta.read(linked)

    Ontic.TestEnv.put(Repos, roots: [root])
    :ok = Repos.ensure_fresh(0)
    assert_receive {:repos_catalog_updated, 5}, 5_000

    assert %{path: ^hosted, has_bw_board?: true, alternate_paths: []} = Repos.by_key("acme/cedar")
    assert %{path: ^packed, has_bw_board?: true} = Repos.by_key("acme/packed")
    assert %{path: ^local} = Repos.by_path(local)
    assert %{path: ^heroku} = Repos.by_key("git.heroku.com/example-hc-test")
    assert %{path: ^creds} = Repos.by_key("acme/creds")
    assert Repos.by_path(ignored) == nil
    assert Repos.by_path(linked) == nil
    refute inspect(Repos.list()) =~ "synthetic-pass"
  end

  defp repo!(home, root, name, url) do
    path = Path.join(root, name)
    File.mkdir!(path)
    git!(home, path, ["init", "--quiet", "--initial-branch=main"])
    git!(home, path, ["commit", "--quiet", "--allow-empty", "--message", "init"])
    git!(home, path, ["remote", "add", "origin", url])
    path
  end

  defp git!(home, dir, args) do
    env = [
      {"HOME", home},
      {"XDG_CONFIG_HOME", Path.join(home, ".config")},
      {"GIT_CONFIG_NOSYSTEM", "1"},
      {"GIT_AUTHOR_NAME", "Ontic test"},
      {"GIT_AUTHOR_EMAIL", "test@ontic.invalid"},
      {"GIT_COMMITTER_NAME", "Ontic test"},
      {"GIT_COMMITTER_EMAIL", "test@ontic.invalid"},
      {"GIT_DIR", nil},
      {"GIT_WORK_TREE", nil},
      {"GIT_INDEX_FILE", nil}
    ]

    assert {_output, 0} = System.cmd("git", ["-C", dir | args], env: env, stderr_to_stdout: true)
  end
end
