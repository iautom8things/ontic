defmodule Ontic.Repos.CatalogTest do
  # async: false -- drives global Ontic.Repos.Catalog singleton GenServer
  use Ontic.DataCase, async: false

  @moduletag :repos

  alias Ontic.{Bw, Paths, Repos, StuckRead}
  alias Ontic.Repos.Catalog

  setup do
    root = Path.join(File.cwd!(), ".catalog-test-#{System.unique_integer([:positive])}")
    File.mkdir!(root)

    on_exit(fn ->
      Catalog.reset!()
      File.rm_rf!(root)
    end)

    Catalog.reset!()
    Phoenix.PubSub.subscribe(Ontic.PubSub, "repos:catalog")

    %{root: root}
  end

  @tag spec: "ontic.platform.repo_catalog"
  test "boots idle and publishes one ETS snapshot with a single board query and no subprocesses",
       %{root: root} do
    checkout = repo(root, "cedar", "northwind/cedar")
    Ontic.ToolsHelpers.put_env(Repos, roots: [root])
    assert %{last_scan_at: nil, count: 0, refreshing?: false} = Catalog.status()

    caller = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:ontic, :repo, :query],
      fn _, _, metadata, _ ->
        send(caller, {:repo_query, metadata.source})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    catalog = Process.whereis(Catalog)
    :erlang.trace(catalog, true, [:ports, :set_on_spawn])

    try do
      :ok = Repos.ensure_fresh(30_000)
      assert_receive {:repos_catalog_updated, 1}, 5_000
      assert_receive {:repo_query, "bw_boards"}
      refute_received {:repo_query, _}
      refute_received {:trace, _, :open, _, _}
    after
      :erlang.trace(catalog, false, [:ports, :set_on_spawn])
    end

    :sys.suspend(catalog)

    try do
      assert %{path: ^checkout} = Repos.by_key("northwind/cedar")
      assert %{repo_key: "northwind/cedar"} = Repos.by_path(checkout)
      assert [%{repo_key: "northwind/cedar"}] = Repos.list(domain: :personal)
      assert [] = Catalog.list(domain: :work)
    after
      :sys.resume(catalog)
    end
  end

  @tag spec: "ontic.platform.repo_catalog"
  test "stops on the first stall and leaves blocked folders and their aliases unscanned", %{
    root: root
  } do
    healthy = Path.join(root, "healthy")
    stalled = Path.join(root, "stalled")
    docs = Path.expand(Path.join([Paths.home(), "Documents", "catalog-must-not-probe"]))
    blocked_alias = Path.join(root, "alias")

    repo(stalled, "a", "northwind/first")
    repo(stalled, "b", "northwind/unreached")
    repo(healthy, "a", "northwind/healthy")
    File.ln_s!(docs, blocked_alias)
    fifo = StuckRead.hold!(Path.join([stalled, "a", ".git"]))

    try do
      Ontic.ToolsHelpers.put_env(Repos, roots: [stalled, docs, blocked_alias, healthy])
      Catalog.refresh()
      assert_receive {:repos_catalog_updated, 1}, 5_000

      assert %{
               root_errors: %{
                 ^docs => :blocked,
                 ^stalled => {:stalled, 1_000},
                 ^blocked_alias => :enotdir
               }
             } =
               Catalog.status()

      assert [%{repo_key: "northwind/healthy"}] = Catalog.list()
    after
      StuckRead.release!(fifo)
    end
  end

  @tag spec: "ontic.domains.req.repo_domain"
  @tag spec: "ontic.platform.repo_catalog"
  test "dedup keeps the listed checkout primary and any domain conflict personal", %{root: root} do
    work_root = Path.join(root, "work")
    home_root = Path.join(root, "home")
    work = repo(work_root, "orchard-client", "northwind/orchard-client")
    personal = repo(home_root, "orchard-client", "northwind/orchard-client")

    Ontic.ToolsHelpers.put_env(Repos,
      roots: [work_root, home_root],
      domain_rules: [{work_root, :work}, {home_root, :personal}]
    )

    Ontic.ToolsHelpers.put_env(Bw, boards: [{work, :work}])

    Catalog.refresh()
    assert_receive {:repos_catalog_updated, 1}, 5_000

    assert [
             %{
               path: ^work,
               alternate_paths: [^personal],
               domain: :personal,
               domain_source: :domain_conflict,
               bw_listed?: true
             } = entry
           ] = Catalog.list()

    assert Catalog.by_path(personal) == entry
  end

  defp repo(root, name, remote) do
    path = Path.join(root, name)
    git = Path.join(path, ".git")
    File.mkdir_p!(git)

    File.write!(
      Path.join(git, "config"),
      "[remote \"origin\"]\n  url = git@github.com:#{remote}.git\n"
    )

    File.write!(Path.join(git, "HEAD"), "ref: refs/heads/main\n")
    path
  end
end
