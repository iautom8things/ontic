defmodule Ontic.Concurrency.ArchiveTest do
  use ExUnit.Case, async: true

  alias Ecto.Adapters.SQL.Sandbox
  alias Ontic.{Archive, Paths, Projects, Repo}

  @moduletag :concurrency
  @behaviour Ontic.Archive.Freeze

  @impl Ontic.Archive.Freeze
  def freeze(path) do
    send(Ontic.Env.fetch!(__MODULE__), {:placed, path, backend()})

    receive do
      :abort -> {:error, :abort}
    after
      10_000 -> {:error, :timeout}
    end
  end

  @impl Ontic.Archive.Freeze
  def thaw(_path), do: :ok

  defp backend, do: Repo.query!("SELECT pg_backend_pid()").rows |> hd() |> hd()

  @tag spec: "ontic.repo_backfill.orphan_sweep"
  test "a sweep on another database connection waits for placement and rollback" do
    Ontic.TestEnv.mark_async()
    root = Ontic.TestTmp.dir!("archive-sweep")
    Ontic.TestEnv.put(Paths, Keyword.put(Ontic.Env.get(Paths), :state, root))
    Ontic.TestEnv.put(__MODULE__, self())
    src = Path.join(root, "live.jsonl")
    File.write!(src, "{}\n")
    owner = self()

    writer =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo)
        project = Projects.get_by_slug("triage", as: :owner)
        Archive.import(project, [src], freeze: __MODULE__)
      end)

    assert_receive {:placed, path, importer}

    sweep =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo)
        send(owner, {:sweeping, backend()})
        Archive.sweep_orphans(slug: "triage")
      end)

    assert_receive {:sweeping, sweeper}
    assert sweeper != importer
    :ok = Sandbox.checkout(Repo)

    assert Ontic.RuntimeCase.eventually(fn ->
             Repo.query!("SELECT $1::int = ANY(pg_blocking_pids($2::int))", [importer, sweeper]).rows ==
               [[true]]
           end)

    assert File.regular?(path)
    send(writer.pid, :abort)
    assert {:error, {:freeze_failed, "live.jsonl", :abort}} = Task.await(writer)
    assert [] = Task.await(sweep)
    refute File.exists?(path)
  end
end
