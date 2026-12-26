defmodule Ontic.Workers.TruthChecksCommitTest do
  # async: false -- migrates an isolated database for independent committing connections
  use Ontic.DataCase, async: false
  @moduletag :workers
  @moduletag :tmp_dir
  import Ontic.ToolsHelpers, only: [put_env: 2]
  alias Ontic.{Holds, LockWait, Ontology}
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
  test "a profile change and a cross-project domain sync commit while Git writes, and the patch stops",
       %{tmp_dir: dir} do
    file = Path.join(dir, "frozen")
    File.write!(file, "before\n")
    {_, 0} = System.cmd("git", ~w(init -q), cd: dir)
    {_, 0} = System.cmd("git", ~w(add frozen), cd: dir)
    repo = LockWait.start!()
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

    {:ok, _} =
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

    git = Path.join(dir, ".git")
    File.mkdir_p!(Path.join(git, "info"))
    File.write!(Path.join(git, "info/attributes"), "* filter=slow\n")

    File.write!(Path.join(git, "slow.sh"), """
    if mkdir "#{git}/writing" 2>/dev/null; then
      while [ ! -e "#{git}/go" ]; do sleep 0.02; done
    fi
    cat
    """)

    {_, 0} =
      System.cmd("git", ["config", "filter.slow.smudge", "sh '#{git}/slow.sh'"], cd: dir)

    patch =
      Task.async(fn ->
        Repo.put_dynamic_repo(repo)
        Apply.submit(session.id, @patch, check)
      end)

    assert Ontic.RuntimeCase.eventually(fn -> File.exists?(Path.join(git, "writing")) end)

    # Each writer has a connection of its own, so a lock held through Git's work
    # would keep it waiting.
    for write <- [
          fn -> Ontic.Domains.set_profile_domain(:owner, profile, :work) end,
          fn -> Ontic.Projects.update(:owner, owner, %{domain: :work}) end
        ] do
      assert {:ok, _} =
               Task.await(
                 Task.async(fn ->
                   Repo.put_dynamic_repo(repo)
                   write.()
                 end)
               )
    end

    refute Task.yield(patch, 0)
    refute Holds.get(hold).used_at
    File.write!(Path.join(git, "go"), "")

    assert {:error, {:refused, "Profile access changed."}} = Task.await(patch, 30_000)
    assert File.read!(file) == "before\n"
    refute Holds.get(hold).used_at
    assert Ontic.Domains.domain_of(profile) == :work
    assert Repo.get!(Ontic.Ontology.Node, node.id).domain == :work
  end

  @tag spec: "ontic.ontology.req.signed_truth"
  @tag spec: "ontic.ontology.req.project_decision_writes"
  @tag timeout: 120_000
  test "signed import waits before taking project foreign keys and rejects a changed destination" do
    repo = LockWait.start!()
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

               assert [_unlocked] =
                        Repo.all(
                          from p in Ontic.Projects.Project,
                            where: p.id == ^target.id,
                            lock: "FOR UPDATE SKIP LOCKED"
                        )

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
    repo = LockWait.start!()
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

  defp blocked_task(repo, fun) do
    {task, _backend} = LockWait.waiting(repo, LockWait.backend(), fun)
    task
  end
end
