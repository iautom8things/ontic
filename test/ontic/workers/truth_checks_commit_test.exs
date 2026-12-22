defmodule Ontic.Workers.TruthChecksCommitTest do
  # async: false -- scratch migrations compile the same modules as other migration tests.
  use ExUnit.Case, async: false
  @moduletag :workers
  @moduletag :tmp_dir
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [put_env: 2]
  alias Ontic.{Holds, Ontology, Repo}
  alias Ontic.Ontology.{TruthImport, TruthSnapshot}
  alias Ontic.Workers.{Apply, Preflight}

  @patch """
  diff --git a/frozen b/frozen
  --- a/frozen
  +++ b/frozen
  @@ -1 +1 @@
  -before
  +after
  """

  @tag spec: "ontic.workers.req.truth_checks"
  @tag spec: "ontic.ontology.req.project_decision_writes"
  @tag spec: "ontic.domains.req.project_node_domains"
  @tag timeout: 120_000
  test "a committed spend blocks held profile approval and cross-project domain sync through checkout",
       %{tmp_dir: dir} do
    file = Path.join(dir, "frozen")
    File.write!(file, "before\n")
    {_, 0} = System.cmd("git", ~w(init -q), cd: dir)
    {_, 0} = System.cmd("git", ~w(add frozen), cd: dir)
    repo = committed_repo!()
    s = Ontic.ToolsHelpers.seed!()

    session =
      Ontic.ToolsHelpers.session!(s.worker, %{
        kind: :worker,
        project_id: s.triage.id,
        mode: :ask,
        worktree: dir,
        ticket_ref: "test",
        profile: Ecto.UUID.generate()
      })

    profile = {session.harness, session.profile}
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :personal)

    {:ok, owner} =
      Ontic.Projects.create(:owner, %{name: Ecto.UUID.generate(), domain: :personal})

    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: "decision",
        name: Ecto.UUID.generate(),
        project_id: owner.id,
        domain: :personal
      })

    {:ok, %{fact: %{ref: ref}}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        project_id: s.triage.id,
        predicate: "note",
        value: "Protect frozen",
        qualifiers: %{"applies_to" => "protect:frozen"}
      })

    put_env(Preflight, mode: :enforce, certify: fn _ -> :read_only end)
    {:held, check, hold} = Apply.submit(session.id, @patch)
    {:ok, _} = Holds.approve(:owner, hold)

    put_env(Preflight,
      mode: :enforce,
      certify: fn _ ->
        if Holds.get(hold).used_at do
          refute Repo.in_transaction?()
          assert File.read!(file) == "before\n"

          writers =
            for write <- [
                  fn -> Ontic.Domains.set_profile_domain(:owner, profile, :work) end,
                  fn -> Ontic.Projects.update(:owner, owner, %{domain: :work}) end
                ] do
              blocked_writer(repo, hold, file, write)
            end

          send(self(), {:writers, writers})
        end

        :read_only
      end
    )

    assert {:ok, [^ref]} = Apply.submit(session.id, @patch, check)
    assert_received {:writers, writers}
    for writer <- writers, do: assert(Task.await(writer) == "after\n")
    assert Ontic.Domains.domain_of(profile) == :work
    assert Repo.get!(Ontic.Ontology.Node, node.id).domain == :work
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  @tag spec: "ontic.ontology.req.project_decision_writes"
  @tag timeout: 120_000
  test "signed import waits before taking project foreign keys and rejects a changed destination" do
    repo = committed_repo!()
    Ontic.ToolsHelpers.seed!()
    {:ok, target} = Ontic.Projects.create(:owner, %{name: Ecto.UUID.generate(), domain: :work})
    {:ok, sender} = Ontic.Projects.create(:owner, %{name: Ecto.UUID.generate(), domain: :work})

    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: "decision",
        project_id: sender.id,
        name: Ecto.UUID.generate()
      })

    {public, seed} = :crypto.generate_key(:eddsa, :ed25519)

    snapshot = fn value ->
      {:ok, %{fact: fact}} =
        Ontology.assert(:owner, %{
          subject_id: node.id,
          project_id: sender.id,
          predicate: "note",
          value: value
        })

      {:ok, _} = Ontology.confirm(:owner, fact.id)
      {:ok, bytes} = TruthSnapshot.export(%{sender | slug: target.slug}, [fact.ref], seed)
      {fact.ref, bytes}
    end

    # The second claim resolves an existing decision, so its creation
    # cannot incidentally acquire the owner lock before the source insert.
    {first, initial} = snapshot.("First note")
    assert {:ok, %{^first => _}} = TruthImport.receive_snapshot(target, initial, public)
    {second, bytes} = snapshot.("Second note")

    assert {:ok, importer} =
             Repo.transaction(fn ->
               Ontology.lock_decision_domains!(target.id)

               importer =
                 blocked_task(repo, fn -> TruthImport.receive_snapshot(target, bytes, public) end)

               Repo.query!("SELECT id FROM projects WHERE id = $1 FOR UPDATE NOWAIT", [
                 Ecto.UUID.dump!(target.id)
               ])

               assert {:ok, _} =
                        Ontic.Projects.update(:owner, target, %{
                          slug: "after-import",
                          domain: :personal
                        })

               importer
             end)

    assert {:error, :invalid_snapshot} = Task.await(importer)
    refute Repo.get_by(TruthImport, project_id: target.id, ref: second)
  end

  @tag spec: "ontic.ontology.req.nodes_unique_by_normalized_name"
  @tag spec: "ontic.ontology.req.project_decision_writes"
  @tag timeout: 120_000
  test "after waiting for the owner, creation resolves a unique alias in the committed domain" do
    repo = committed_repo!()
    Ontic.ToolsHelpers.seed!()

    {:ok, owner} =
      Ontic.Projects.create(:owner, %{name: Ecto.UUID.generate(), domain: :personal})

    nickname = Ecto.UUID.generate()

    {:ok, existing} =
      Ontology.create_node(:owner, %{
        kind: "decision",
        name: Ecto.UUID.generate(),
        domain: :work,
        aliases: [nickname]
      })

    refute Ontology.node_named("decision", nickname, domain: :personal)

    assert {:ok, creator} =
             Repo.transaction(fn ->
               {:ok, _} = Ontic.Projects.update(:owner, owner, %{domain: :work})

               blocked_task(repo, fn ->
                 Ontology.create_node(:owner, %{
                   kind: "decision",
                   name: nickname,
                   project_id: String.upcase(owner.id)
                 })
               end)
             end)

    assert {:ok, ^existing} = Task.await(creator)
    refute Ontology.node_named("decision", nickname, domain: :work, aliases: false)
  end

  defp committed_repo! do
    database = "ontic_patch_" <> String.replace(Ecto.UUID.generate(), "-", "")

    config =
      Keyword.merge(Repo.config(),
        database: database,
        pool: DBConnection.ConnectionPool,
        pool_size: 4
      )

    adapter = Repo.__adapter__()
    :ok = adapter.storage_up(config)
    on_exit(fn -> :ok = adapter.storage_down(config) end)
    repo = start_supervised!({Repo, Keyword.put(config, :name, nil)})
    Ecto.Migrator.run(Repo, :up, all: true, dynamic_repo: repo, log: false)
    Repo.put_dynamic_repo(repo)
    repo
  end

  defp blocked_writer(repo, hold, file, write) do
    blocked_task(repo, fn ->
      assert Holds.get(hold).used_at
      assert {:ok, _} = write.()
      File.read!(file)
    end)
  end

  defp blocked_task(repo, fun) do
    parent = self()

    task =
      Task.async(fn ->
        Repo.put_dynamic_repo(repo)

        Repo.checkout(fn ->
          [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(parent, {:writer_backend, pid})
          fun.()
        end)
      end)

    assert_receive {:writer_backend, pid}

    assert eventually(fn ->
             Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]).rows == [
               [true]
             ]
           end)

    task
  end
end
