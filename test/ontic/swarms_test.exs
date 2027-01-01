Code.require_file("workers/helpers.exs", __DIR__)

defmodule Ontic.SwarmsTest do
  use Ontic.DataCase, async: true

  @moduletag :workers

  import Ontic.ToolsHelpers, only: [put_env: 2]
  import Ontic.WorkersHelpers, only: [insert_worker!: 1]

  alias Ontic.{Repo, Swarms}
  alias Ontic.Swarms.{Member, Mention, Post, Swarm}

  defp swarm(attrs \\ %{}),
    do: Repo.insert!(struct(%Swarm{goal: "Ship the importer", domain: :work}, attrs))

  defp member(swarm, handle, type \\ :worker, target \\ nil, role \\ :author) do
    Repo.insert!(%Member{
      swarm_id: swarm.id,
      handle: handle,
      role: role,
      target_type: type,
      target_id: target || "ref-" <> Ecto.UUID.generate()
    })
  end

  defp post(swarm, n, attrs) do
    Repo.insert!(struct(%Post{swarm_id: swarm.id, n: n, by: :member, text: "Post #{n}"}, attrs))
  end

  # The last word of a worktree's folder says what becomes of its read.
  defmodule BrokenDiff do
    @behaviour Ontic.Worktrees.Diff

    @impl true
    def list(root, scope, base, limit) do
      case Path.basename(root) do
        "crash" -> raise "no such ref"
        "killed" -> Process.exit(self(), :kill)
        "slow" -> receive(do: (:never -> :ok))
        "refused" -> {:error, "Git could not read this worktree."}
        _good -> Ontic.Worktrees.Diff.Stub.list(root, scope, base, limit)
      end
    end

    @impl true
    defdelegate patch(root, listing, entry), to: Ontic.Worktrees.Diff.Stub
  end

  describe "records" do
    @tag spec: "ontic.swarms.records"
    test "a handle and a worker stand once in a swarm" do
      swarm = swarm()
      api = member(swarm, "api")

      assert_raise Ecto.ConstraintError, fn -> member(swarm, "api") end
      assert_raise Ecto.ConstraintError, fn -> member(swarm, "ui", :worker, api.target_id) end
      assert member(swarm(), "api", :worker, api.target_id)
    end

    @tag spec: "ontic.swarms.records"
    test "deleting a swarm deletes what belongs to it" do
      swarm = swarm()
      api = member(swarm, "api")
      post = post(swarm, 1, member_id: api.id)
      Repo.insert!(%Mention{post_id: post.id, member_id: api.id, depth: 1})

      Repo.delete!(swarm)

      refute Repo.get(Member, api.id)
      refute Repo.get(Post, post.id)
      refute Repo.get_by(Mention, member_id: api.id)
    end
  end

  describe "delete" do
    @tag spec: "ontic.swarms.delete"
    test "the owner deletes a board that is over, and nobody else does" do
      swarm = swarm(%{status: :stopped})
      api = member(swarm, "api")
      post(swarm, 1, member_id: api.id)
      :ok = Swarms.subscribe(swarm.id)
      id = swarm.id

      coordinator = %{Ontic.Workers.owner() | actor: {:agent, Ecto.UUID.generate()}}
      assert {:error, "Only the owner" <> _} = Swarms.delete(coordinator, id)
      assert Swarms.get(id)

      assert :ok = Swarms.delete(Ontic.Workers.owner(), id)
      assert_receive {:swarm_changed, ^id}
      refute Swarms.get(id)
      assert Swarms.posts(id) == []
      # A look that was due, and a second tap, find nothing.
      assert Ontic.Swarms.Wakes.look(id) == :quiet
      assert {:error, _none} = Swarms.delete(Ontic.Workers.owner(), id)
    end

    @tag spec: "ontic.swarms.delete"
    test "a board that runs, or that another machine has, stays" do
      running = swarm()
      there = swarm(%{status: :finished, home: "cedar"})

      assert {:error, "This swarm still runs" <> _} =
               Swarms.delete(Ontic.Workers.owner(), running.id)

      assert {:error, "The board of this swarm is on cedar" <> _} =
               Swarms.delete(Ontic.Workers.owner(), there.id)

      assert Swarms.get(running.id) && Swarms.get(there.id)
    end
  end

  describe "reads" do
    @tag spec: "ontic.swarms.reads"
    test "handles name workers by ref, the newest one, never the coordinator" do
      ref = "ref-" <> Ecto.UUID.generate()
      lead = "ref-" <> Ecto.UUID.generate()
      first = swarm(status: :finished)
      member(first, "old", :worker, ref)
      second = swarm()
      member(second, "coordinator", :worker, lead, :coordinator)
      member(second, "api", :worker, ref)

      assert Swarms.handles([ref, lead, "none"]) == %{ref => "api"}
      assert Swarms.handles([]) == %{}
    end

    @tag spec: "ontic.swarms.reads"
    test "a coordinator's running swarm comes before a newer one that ended" do
      thread = Ecto.UUID.generate()
      running = swarm()
      member(running, "coordinator", :thread, thread, :coordinator)
      ended = swarm(status: :finished)
      member(ended, "coordinator", :thread, thread, :coordinator)

      assert Swarms.of_coordinator({:thread, thread}).id == running.id
      assert Swarms.of_coordinator({:agent, thread}) == nil

      running |> Ecto.Changeset.change(status: :stopped) |> Repo.update!()
      assert Swarms.of_coordinator({:thread, thread}).id == ended.id
    end

    @tag spec: "ontic.swarms.reads"
    test "changes name each author's branch and files, and leave out who changed nothing" do
      swarm = swarm()
      [api, idle, review] = for _ <- 1..3, do: "ref-" <> Ecto.UUID.generate()
      member(swarm, "api", :worker, api)
      member(swarm, "idle", :worker, idle)
      member(swarm, "review", :worker, review, :reviewer)

      for ref <- [api, idle, review] do
        insert_worker!(%{
          ticket_ref: ref,
          status: :started,
          repo: "/repo",
          worktree: "/wt/" <> ref
        })
      end

      put_env(Ontic.Worktrees.Diff,
        impl: Ontic.Worktrees.Diff.Stub,
        answers: %{
          ("/wt/" <> api) => %{branch: [%{path: "lib/a.ex"}]},
          ("/wt/" <> review) => %{branch: [%{path: "lib/b.ex"}]}
        }
      )

      assert [%{handle: "api", branch: ^api, files: [%{path: "lib/a.ex", status: _}]}] =
               Swarms.changes(swarm.id)
    end

    @tag spec: "ontic.swarms.reads"
    @tag :capture_log
    test "a member whose changes cannot be read says so, and the others and the caller stay" do
      swarm = swarm()
      home = Ontic.TestTmp.dir!("broken-diff")

      for name <- ~w(api crash killed refused) do
        root = Path.join(home, name)
        File.mkdir_p!(root)
        insert_worker!(%{ticket_ref: root, status: :started, repo: "/repo", worktree: root})
        member(swarm, name, :worker, root)
      end

      # Its worktree was put away, so nothing broke.
      insert_worker!(%{
        ticket_ref: "gone",
        status: :started,
        repo: "/repo",
        worktree: home <> "/x/refused"
      })

      member(swarm, "gone", :worker, "gone")

      put_env(Ontic.Worktrees.Diff,
        impl: BrokenDiff,
        answers: %{Path.join(home, "api") => %{branch: [%{path: "lib/a.ex"}]}}
      )

      # A linked task would end this process too.
      found = Map.new(Swarms.changes(swarm.id), &{&1.handle, &1})
      assert found |> Map.keys() |> Enum.sort() == ~w(api crash killed refused)
      assert %{files: [%{path: "lib/a.ex"}]} = found["api"]
      assert %{failed: :crash, error: error} = found["crash"]
      assert error =~ "no such ref"
      assert %{failed: :crash} = found["killed"]
      assert %{failed: "Git could not read this worktree."} = found["refused"]
    end

    @tag spec: "ontic.swarms.reads"
    test "a member whose changes take too long says so" do
      swarm = swarm()
      root = Path.join(Ontic.TestTmp.dir!("slow-diff"), "slow")
      File.mkdir_p!(root)
      insert_worker!(%{ticket_ref: root, status: :started, repo: "/repo", worktree: root})
      member(swarm, "slow", :worker, root)
      put_env(Ontic.Worktrees.Diff, impl: BrokenDiff)
      put_env(Swarms, read_ms: 50)

      assert [%{handle: "slow", failed: :slow}] = Swarms.changes(swarm.id)
    end

    @tag spec: "ontic.swarms.reads"
    test "posts come oldest first, in pages, with whom they named" do
      swarm = swarm()
      lead = member(swarm, "coordinator", :thread, Ecto.UUID.generate(), :coordinator)
      api = member(swarm, "api")

      named = post(swarm, 1, member_id: lead.id)
      Repo.insert!(%Mention{post_id: named.id, member_id: api.id, depth: 1})
      unnamed = post(swarm, 2, member_id: api.id)
      Repo.insert!(%Mention{post_id: unnamed.id, member_id: lead.id, depth: 2, named: false})
      post(swarm, 3, by: :owner)

      assert [
               %{n: 1, from: "coordinator", to: ["api"], text: "Post 1"},
               %{n: 2, from: "api", to: []},
               %{n: 3, from: :owner, to: []}
             ] = Swarms.posts(swarm.id)

      assert [%{n: 2}] = Swarms.posts(swarm.id, before: 3, limit: 1)
      assert [%{n: 2}, %{n: 3}] = Swarms.posts(swarm.id, after: 1)
      assert [%{handle: "coordinator", ref: nil}, %{handle: "api"}] = Swarms.members(swarm.id)
    end
  end
end
