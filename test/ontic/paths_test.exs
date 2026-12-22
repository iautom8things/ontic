defmodule Ontic.PathsTest do
  use ExUnit.Case, async: true

  @moduletag :ops

  alias Ontic.Paths

  @cfg [
    lib: "/tmp/ontic-cfg-1/lib",
    state: "/tmp/ontic-cfg-1/state",
    config: "/tmp/ontic-cfg-1/config",
    logs: "/tmp/ontic-cfg-1/logs"
  ]

  describe "single source" do
    @tag spec: "ontic.platform.paths_single_source"
    @tag spec: "ontic.workers.devbox_target"
    test "accessors, roots, tilde expansion and path segment guards share one source" do
      roots = Paths.roots(Application.fetch_env!(:ontic, Paths))

      assert Paths.roots() == roots
      assert Paths.releases_dir() == roots.releases
      assert Paths.current_link() == roots.current
      assert Paths.state_dir() == roots.state
      assert Paths.backups_dir() == roots.backups
      assert Paths.config_dir() == roots.config
      assert Paths.logs_dir() == roots.logs
      assert Paths.archive_dir("triage") == Path.join(roots.archive, "triage")
      assert Paths.uploads_dir("triage") == Path.join(roots.uploads, "triage")
      assert Paths.workdir("triage") == Path.join(roots.projects, "triage")
      assert Paths.worker_scratch("bw-9k1") == Path.join([Paths.state_dir(), "workers", "bw-9k1"])

      for ref <- ["briefs", "../x", "a/b", "", nil] do
        assert_raise ArgumentError, ~r/not a worker ref/, fn -> Paths.worker_scratch(ref) end
      end

      assert_raise ArgumentError, ~r/needs :logs/, fn ->
        Paths.roots(Keyword.delete(@cfg, :logs))
      end

      for slug <- ["", "../triage", "a/b", "Triage", nil] do
        assert_raise ArgumentError, ~r/not a project slug/, fn ->
          Paths.project_dir(Paths.roots(@cfg), :uploads, slug)
        end
      end

      expanded =
        Paths.roots([lib: "~", state: "~/state/../kept", config: "~/", logs: "~/logs/"],
          home: "/Users/example"
        )

      assert expanded.releases == "/Users/example/releases"
      assert expanded.state == "/Users/example/kept"
    end

    @tag spec: "ontic.platform.paths_single_source"
    test "no code under lib outside Ontic.Paths names the home directory" do
      matches =
        Ancora.SourceScan.scan(
          dirs_or_globs: ["lib"],
          tokens: ["System.user_home", "System.user_home!", ~r{~/}, ~r{/Users/}],
          allowlist: ["lib/ontic/paths.ex"]
        )

      assert matches == []
    end
  end

  describe "condense/2" do
    @describetag spec: "ontic.web.threads.req.thread_place"

    test "reads any home as ~ and condenses long paths and UUIDs" do
      for {path, short} <- [
            {"/Users/example/dev/foo", "~/dev/foo"},
            {"/home/other/dev/foo", "~/dev/foo"},
            {"/Users/example", "~"},
            {"/srv/example/app", "/srv/example/app"},
            {"/Users/example/dev/home/ontic/.claude/worktrees/my-branch",
             "~/…/worktrees/my-branch"},
            {"/home/other/.local/state/ontic/threads/chief--01a2f3a4-1b2c-7d3e-8f90-a1b2c3d49c21",
             "~/…/threads/chief--01a2…9c21"}
          ] do
        assert Paths.condense(path, "/Users/example") == short
      end

      assert Paths.condense(nil) == nil
    end
  end

  describe "production layout" do
    @tag spec: "ontic.platform.paths_prod_layout"
    test "config/prod.exs puts every root under the home it runs as" do
      prod = "config/config.exs" |> Config.Reader.read!(env: :prod) |> get_in([:ontic, Paths])
      roots = Paths.roots(prod, home: "/Users/example")

      assert roots.releases == "/Users/example/.local/lib/ontic/releases"
      assert roots.current == "/Users/example/.local/lib/ontic/current"
      assert roots.backups == "/Users/example/.local/state/ontic/backups"
      assert roots.config == "/Users/example/.config/ontic"
      assert roots.logs == "/Users/example/Library/Logs/ontic"

      assert Paths.project_dir(roots, :projects, "triage") ==
               "/Users/example/.local/state/ontic/projects/triage"

      assert Paths.project_dir(roots, :projects, "cedar") ==
               "/Users/example/.local/state/ontic/projects/cedar"

      triage =
        for kind <- [:archive, :uploads, :projects], do: Paths.project_dir(roots, kind, "triage")

      cedar =
        for kind <- [:archive, :uploads, :projects], do: Paths.project_dir(roots, kind, "cedar")

      assert Enum.all?(triage, &("triage" in Path.split(&1)))
      assert Enum.all?(triage, &String.starts_with?(&1, "/Users/example/.local/state/ontic/"))
      assert MapSet.disjoint?(MapSet.new(triage), MapSet.new(cedar))
    end
  end

  describe "test roots" do
    @tag spec: "ontic.platform.test_roots_in_tmp"
    test "every root sits in one tmp dir named with this run's OS pid" do
      run_root = Path.join(System.tmp_dir!(), "test-ontic-#{System.pid()}")
      real_home = Ontic.TestTripwire.real_home()

      for {name, root} <- Paths.roots() do
        assert String.starts_with?(root, run_root <> "/"),
               "#{name} root #{root} is outside #{run_root}"

        refute String.starts_with?(root, real_home <> "/"),
               "#{name} root #{root} is under the real home"
      end
    end
  end
end
