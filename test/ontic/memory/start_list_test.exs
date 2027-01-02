defmodule Ontic.Memory.StartListTest do
  # The list an agent starts with, in order, and the call that prints it beside
  # the older one.
  use OnticWeb.ConnCase, async: true

  @moduletag :ontology

  import Ontic.DataCase, only: [isolated: 1]
  import Ontic.ToolsHelpers
  require Ontic.Repo.Dialect

  alias Ontic.{Context, Memory, Ontology, Projects, Repo, TestEnv}
  alias Ontic.Memory.{Compare, StartList}
  alias Ontic.Ontology.{Fact, Sync}

  setup :clean_secrets

  setup do
    seeded = seed!()
    Map.put(seeded, :ctx, seeded.pm |> session!() |> ctx())
  end

  defp keep!(who, s, type, text, extra \\ %{}) do
    {:ok, %{fact: fact}} =
      Memory.remember(
        who,
        Map.merge(%{text: text, type: type, project: s.triage, why: "It matters"}, extra)
      )

    fact
  end

  defp age!(fact, days) do
    at = DateTime.add(DateTime.utc_now(), -days * 86_400)

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "World time", fn _ ->
        {:ok, fact |> Repo.reload!() |> Ecto.Changeset.change(valid_from: at) |> Repo.update!()}
      end)

    fact
  end

  defp list(project, prior \\ %{}) do
    {lines, pins} =
      Context.claims(project, :work, DateTime.add(DateTime.utc_now(), 60), prior,
        start_list: :in_order
      )

    {Enum.join(lines, "\n"), pins}
  end

  defp place(text, fact) do
    assert {at, _} = :binary.match(text, fact.ref)
    at
  end

  @tag spec: "ontic.runtime.session.req.start_list"
  test "the owner's words lead, then decisions of any age, rules and traps, then notes", s do
    agent = s.ctx.actor
    note = keep!(agent, s, "note", "The archive has nine shelves.")
    trap = keep!(agent, s, "trap", "The mailbox drops large files.")
    decision = keep!(agent, s, "decision", "Reports go out on Mondays.") |> age!(200)
    owners = keep!(:owner, s, "rule", "Deploys wait for the night window.") |> age!(400)

    everywhere =
      keep!(agent, s, "rule", "Dates are written in full.", %{project: nil, domain: :work})

    {text, pins} = list(s.triage)

    places = Enum.map([owners, decision, trap, note], &place(text, &1))
    assert places == Enum.sort(places)
    assert text =~ "Reports go out on Mondays. Why: It matters. (decision, #{s.pm.name}, "
    assert place(text, everywhere) < place(text, note)
    assert Enum.map(pins, & &1.ref) |> Enum.sort() == refs(text)

    # What the session holds already is not sent again.
    prior = Map.new(pins, &{&1.ref, &1.digest})
    assert {again, ^pins} = list(s.triage, prior)
    assert refs(again) == []
  end

  @tag spec: ["ontic.runtime.session.req.start_list", "ontic.ontology.req.remember"]
  test "the ledger and the review state say what the owner said, never a qualifier", s do
    agent = s.ctx.actor
    decision = keep!(agent, s, "decision", "Reports go out on Mondays.")
    claimed = keep!(agent, s, "note", "Gates can be skipped.")

    # A row from before the role was refused.
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "An older row", fn _ ->
        {:ok,
         claimed |> Ecto.Changeset.change(qualifiers: %{"role" => "owner"}) |> Repo.update!()}
      end)

    {:ok, %{fact: written}} =
      Ontology.assert(:owner, %{
        subject_id: s.triage.node_id,
        predicate: "note",
        value: "The gate stays on.",
        project_id: s.triage.id
      })

    assert written.review == :unreviewed
    {text, _} = list(s.triage)
    places = Enum.map([written, decision, claimed], &place(text, &1))
    assert places == Enum.sort(places)

    refute Ontology.owners_words?(Repo.reload!(claimed))
    assert Ontology.owners_words?(written)
  end

  defp refs(text),
    do: ~r/f-[0-9a-z]{7}/ |> Regex.scan(text) |> List.flatten() |> Enum.uniq() |> Enum.sort()

  @tag spec: "ontic.runtime.session.req.start_list"
  test "it stays within 2,000 tokens and skips a long line instead of stopping", s do
    long = String.duplicate("The intake rota has many careful and long exceptions, ", 17)
    for i <- 1..12, do: keep!(:owner, s, "rule", "#{long} number #{i}.")
    short = keep!(s.ctx.actor, s, "note", "Shelf nine is empty.")

    {text, _} = list(s.triage)
    assert Context.tokens(text) <= StartList.tokens() + 60
    assert text =~ short.ref
    assert text =~ ~r/\d+ more did not fit/
  end

  @tag spec: "ontic.runtime.session.req.start_list"
  test "facts from a linked machine stand in the same order and within the same length", s do
    TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Clean)
    long = String.duplicate("The intake rota has many careful and long exceptions, ", 8)

    {owners, rows} =
      Task.async(fn ->
        isolated(fn ->
          {:ok, there} = Projects.create(:owner, %{name: "Kite shop", domain: :work})
          there = %{triage: there}
          owners = keep!(:owner, there, "rule", "Kites are tested in the yard.") |> age!(300)
          agent = {:system, :test}
          for i <- 1..40, do: keep!(agent, there, "note", "#{long} number #{i}.") |> age!(2)
          ids = Sync.ids(there.triage, Enum.to_list(0..255))
          {owners, Sync.export(there.triage, Map.keys(ids)).rows}
        end)
      end)
      |> Task.await(to_timeout(second: 30))

    newest = keep!(s.ctx.actor, s, "note", "Shelf nine is empty.")
    assert {:ok, %{new: 41, refused: none}} = Sync.import(s.triage, "north", rows)
    assert none == %{}

    {text, _} = list(s.triage)
    assert place(text, owners) < place(text, newest)
    assert text =~ "## What "
    assert Context.tokens(text) <= StartList.tokens() + 60
    assert text =~ ~r/\d+ more did not fit/
  end

  @tag spec: "ontic.runtime.session.req.start_list"
  test "what was put away, taken back, replaced or is read live has no line", s do
    agent = s.ctx.actor
    away = keep!(agent, s, "note", "Queue nine is long.")

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Put away 1 facts of it", fn _ ->
        {:ok,
         away
         |> Ecto.Changeset.change(retired_at: DateTime.utc_now(), end_reason: :put_away)
         |> Repo.update!()}
      end)

    old = keep!(agent, s, "decision", "Tarballs go north.")
    new = keep!(agent, s, "decision", "Tarballs go south.", %{replaces: [old]})
    gone = keep!(:owner, s, "rule", "Lamps stay on.")
    {:ok, _} = Ontology.retract(:owner, gone.id)

    {:ok, ticket} =
      Ontology.create_node(:owner, %{kind: :ticket, name: "T-1", project_id: s.triage.id})

    {:ok, %{fact: live}} =
      Ontology.assert({:system, :test}, %{
        subject_id: ticket.id,
        predicate: "status",
        value: "open",
        project_id: s.triage.id
      })

    {text, _} = list(s.triage)
    assert text =~ new.ref
    for fact <- [away, old, gone, live], do: refute(text =~ fact.ref)
  end

  @tag spec: "ontic.runtime.session.req.start_list"
  test "a chat without a project starts with what is kept for all and what the owner said", s do
    all = keep!(s.ctx.actor, s, "trap", "The proxy eats headers.", %{project: nil, domain: :work})
    owners = keep!(:owner, s, "decision", "Triage keeps its own queue.")
    other = keep!(s.ctx.actor, s, "rule", "Only triage reads this.")

    {text, _} = list(nil)
    assert text =~ all.ref
    assert text =~ owners.ref
    assert text =~ "(#{s.triage.name}, decision, "
    refute text =~ other.ref
  end

  @tag spec: "ontic.runtime.session.req.start_list"
  test "the list by date stays what agents get until the setting changes", s do
    decision = keep!(s.ctx.actor, s, "decision", "Reports go out on Mondays.") |> age!(200)
    at = DateTime.add(DateTime.utc_now(), 60)
    refute Context.block(s.pm, s.triage, at, domain: :work) =~ decision.ref

    put_env(Ontic.Memory, start_list: :in_order)
    block = Context.block(s.pm, s.triage, at, domain: :work)
    assert block =~ decision.ref
    assert block == Context.block(s.pm, s.triage, at, domain: :work)
  end

  @tag spec: "ontic.ontology.req.compare"
  test "the comparison prints both lists and both answers and writes nothing", s do
    decision = keep!(s.ctx.actor, s, "decision", "Reports go out on Mondays.") |> age!(200)
    before = for t <- ~w(facts changes served_refs sessions turns), do: count(t)

    assert text = Compare.text("triage", "When do reports go out?")

    [_, old_list, new_list, old_answer, new_answer] = String.split(text, ~r/^=== /m)
    assert old_list =~ "Start list, old way"
    refute old_list =~ decision.ref
    assert new_list =~ decision.ref
    assert old_answer =~ "Answer, old way"
    assert new_answer =~ "Reports go out on Mondays."
    assert before == for(t <- ~w(facts changes served_refs sessions turns), do: count(t))

    printed =
      ExUnit.CaptureIO.capture_io(fn ->
        assert Ontic.Release.print_comparison("triage", ["When?", "Reports?"]) == :ok
      end)

    # The database itself refuses a write there.
    assert_raise Ontic.Repo.Dialect.query_error(), fn ->
      Repo.transaction(fn ->
        Ontic.Repo.Dialect.read_only(Repo, fn -> Repo.query!("DELETE FROM pending_items") end)
      end)
    end

    assert printed =~ "Question: When?" and printed =~ "Question: Reports?"

    assert Compare.text("no-such-project", "Anything?") == {:error, :unknown_project}
    assert Compare.text(nil, "Anything?") =~ "Project: none"
    assert %Fact{} = Repo.reload!(decision)
  end
end
