defmodule Ontic.Memory.SharedNoteTest do
  # What is remembered without a project stands on one note for each domain. The test
  # helper saves both, so these tests retire them first: a sentence must make the
  # note of its own domain and never land on the other's.
  # async: false -- it locks the committed notes and inserts new ones, and every other
  # test that needs one would wait until this one ends.
  use Ontic.DataCase, async: false

  @moduletag :ontology

  alias Ontic.{Ledger, Memory}
  alias Ontic.Ontology.Node

  setup do
    notes =
      from n in Node,
        where: n.kind_key == "note" and n.name == "Everywhere" and is_nil(n.retired_at)

    {:ok, _} =
      Ledger.transact({:system, :test}, "Retired the shared notes", fn _change ->
        {:ok, Repo.update_all(notes, set: [retired_at: DateTime.utc_now()])}
      end)

    refute Repo.exists?(notes)
    :ok
  end

  for {first, second} <- [work: :personal, personal: :work] do
    @tag spec: [
           "ontic.ontology.req.remember",
           "ontic.ontology.req.work_sessions_never_read_personal"
         ]
    test "without a project a sentence stays in its domain, #{first} first" do
      for type <- ~w(rule trap note decision), domain <- [unquote(first), unquote(second)] do
        {:ok, %{fact: fact}} =
          Memory.remember(:owner, %{
            text: "The #{type} is a #{domain} zebra.",
            type: type,
            domain: domain
          })

        assert Repo.get!(Node, fact.subject_id).domain == domain
      end

      {_fit, lines} = Memory.recall("zebra", as: {:agent, :work})
      assert length(lines) == 4
      assert Enum.all?(lines, &(&1.sentence =~ "work zebra"))
    end
  end

  @tag spec: "ontic.ontology.req.work_sessions_never_read_personal"
  test "two sentences without a project, kept at once, each stay in their domain" do
    kept =
      [:work, :personal, :work, :personal]
      |> Enum.with_index()
      |> Task.async_stream(fn {domain, n} ->
        {:ok, %{fact: fact}} =
          Memory.remember(:owner, %{text: "Lamp #{n} is #{domain}.", type: "rule", domain: domain})

        {domain, Repo.get!(Node, fact.subject_id).domain}
      end)

    for {:ok, {domain, stored}} <- kept, do: assert(stored == domain)
  end
end
