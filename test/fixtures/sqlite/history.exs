# Run by the import test, in one VM for each database. A Postgres build makes a
# project's facts in an empty database and copies it, and a SQLite build imports
# the copy. Both then print what the project's past and its undos look like.
[port, name, dir] = System.argv()

alias Ontic.{Ontology, Projects, Release, Repo}
alias Ontic.Ledger.Change
alias Ontic.Ontology.{Fact, Timeline}
import Ecto.Query

source = [hostname: "127.0.0.1", port: String.to_integer(port), username: System.get_env("USER")]
sqlite? = Application.fetch_env!(:ontic, :db) == :sqlite

if sqlite? do
  file = [database: Path.join(dir, "ontic.db"), pool: Repo.Pool, priv: "priv/sqlite"]
  Application.put_env(:ontic, Repo, file)
  :ok = Release.import_postgres([database: name <> "_copy"] ++ source)
  # The first migrate after an import adds the seeds, and changes nothing here.
  :ok = Release.migrate()
else
  :ok = Ecto.Adapters.Postgres.storage_up([database: name] ++ source)

  config =
    Keyword.take(Repo.config(), [
      :migration_primary_key,
      :migration_foreign_key,
      :migration_timestamps
    ])

  Application.put_env(
    :ontic,
    Repo,
    [database: name, pool_size: 5, log: false] ++ source ++ config
  )

  {:ok, _, _} = Ecto.Migrator.with_repo(Repo, &Ecto.Migrator.run(&1, :up, all: true, log: false))
  {:ok, _, _} = Ecto.Migrator.with_repo(Repo, fn _repo -> Ontology.Seeds.run!() end)
end

{:ok, _} = Application.ensure_all_started(:ontic)

unless sqlite? do
  {:ok, project} = Projects.create(:owner, %{name: "Quokka", domain: :work})

  assert! = fn node, predicate, value ->
    attrs = %{subject_id: node.id, predicate: predicate, value: value, project_id: project.id}
    {:ok, %{fact: fact}} = Ontology.assert(:owner, attrs)
    fact
  end

  [ticket, other, note] =
    for name <- ["Migration", "Cleanup", "Runbook"] do
      {:ok, node} =
        Ontology.create_node(:owner, %{kind: "decision", name: name, project_id: project.id})

      node
    end

  review = assert!.(ticket, "status", "In review")
  {:ok, _} = Ontology.replace(:owner, review.id, %{value: "Done"}, nil)
  assert!.(other, "status", "Open")
  assert!.(other, "status", "Closed")
  gone = assert!.(note, "note", "123")
  {:ok, _} = Ontology.retract(:owner, gone.id)
  assert!.(note, "note", "Runs \"hourly\" 🙂")
end

project = Repo.get_by!(Projects.Project, name: "Quokka")
changes = Repo.all(from c in Change, where: c.actor_kind == :owner, order_by: [c.at, c.id])

nodes =
  Repo.all(
    from f in Fact,
      where: f.project_id == ^project.id,
      distinct: true,
      order_by: f.subject_id,
      select: f.subject_id
  )

facts = fn ->
  Repo.all(from f in Fact, order_by: f.id)
  |> Enum.map(&{&1.ref, &1.value, &1.status, &1.review, &1.end_reason, &1.retired_at != nil})
end

past =
  for change <- changes, node <- nodes do
    for fact <- Ontology.facts_for(node, as_of: change.at), do: Map.drop(fact, [:__meta__])
  end

timeline = Timeline.list(project, last_visit_at: nil)

unless sqlite? do
  # Postgres copies a database only when no one is connected to it.
  :ok = Application.stop(:ontic)
  :ok = Ecto.Adapters.Postgres.storage_up([database: name <> "_copy", template: name] ++ source)
  {:ok, _} = Application.ensure_all_started(:ontic)
end

undone =
  for change <- Enum.reverse(changes) do
    result = with {:ok, _} <- Ontology.undo(:owner, change.id), do: :ok
    {change.id, result, facts.()}
  end

answers = %{past: past, timeline: timeline, undone: undone}
IO.puts("ANSWERS " <> Base.encode64(:erlang.term_to_binary(answers)))
