defmodule Ontic.Concurrency.ArchiveTest do
  use ExUnit.Case, async: true

  alias Ecto.Adapters.SQL.Sandbox
  alias Ontic.{Archive, Paths, Projects, Repo}

  @moduletag :concurrency
  @behaviour Ontic.Archive.Freeze

  @impl Ontic.Archive.Freeze
  def freeze(path) do
    send(Ontic.Env.fetch!(__MODULE__), {:placed, path})

    receive do
      :abort -> {:error, :abort}
    after
      10_000 -> {:error, :timeout}
    end
  end

  @impl Ontic.Archive.Freeze
  def thaw(_path), do: :ok

  @tag spec: "ontic.repo_backfill.orphan_sweep"
  test "a sweep waits for placement and rollback" do
    Ontic.TestEnv.mark_async()
    root = Ontic.TestTmp.dir!("archive-sweep")
    Ontic.TestEnv.put(Paths, Keyword.put(Ontic.Env.get(Paths), :state, root))
    Ontic.TestEnv.put(__MODULE__, self())
    src = Path.join(root, "live.jsonl")
    File.write!(src, "{}\n")

    writer =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo)
        project = Projects.get_by_slug("triage", as: :owner)
        Archive.import(project, [src], freeze: __MODULE__)
      end)

    assert_receive {:placed, path}

    sweep =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo)
        Archive.sweep_orphans(slug: "triage")
      end)

    assert Ontic.RuntimeCase.eventually(fn ->
             {:current_stacktrace, stack} = Process.info(sweep.pid, :current_stacktrace)
             Enum.any?(stack, &match?({:global, _, _, _}, &1))
           end)

    assert File.regular?(path)
    send(writer.pid, :abort)
    assert {:error, {:freeze_failed, "live.jsonl", :abort}} = Task.await(writer)
    assert [] = Task.await(sweep)
    refute File.exists?(path)
  end
end
