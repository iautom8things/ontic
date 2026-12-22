defmodule Ontic.Ontology.RefsTest do
  # Fact refs: "f-", 6 characters and a Luhn mod 32 check character. Every
  # single-character change fails the check, and a drawn ref that is taken is
  # drawn again.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  alias Ontic.Ontology
  alias Ontic.Ontology.{Fact, Ref}

  @shape ~r/\Af-[0-9a-hjkmnp-tv-z]{7}\z/

  setup do
    Ontology.Seeds.run!()
    {:ok, node} = Ontology.create_node(:owner, %{kind: :note, name: "Ref probe", domain: :work})
    %{node: node}
  end

  defp assert_note!(node, value, opts \\ []) do
    {:ok, %{fact: fact}} =
      Ontology.assert(
        {:system, :fixture},
        %{subject_id: node.id, predicate: "note", value: value},
        opts
      )

    fact
  end

  # Every ref one character away from `ref`, the check character included.
  defp typos(ref) do
    "f-" <> body = ref
    alphabet = Ref.alphabet() ++ ~c"ilou-_"

    for i <- 0..6,
        char <- alphabet,
        char != :binary.at(body, i),
        do: "f-" <> binary_part(body, 0, i) <> <<char>> <> binary_part(body, i + 1, 6 - i)
  end

  @tag spec: "ontic.ontology.req.fact_refs_check_character"
  test "every generated ref has the shape, passes its check, and fails it after any one-character change" do
    for _ <- 1..200 do
      ref = Ref.generate()
      assert ref =~ @shape
      assert Ref.valid?(ref)
      assert Enum.reject(typos(ref), &(not Ref.valid?(&1))) == []
    end
  end

  @tag spec: "ontic.ontology.req.fact_refs_check_character"
  test "refs redraw on collision, reject 16-byte/typo lookups, and resolve uppercase UUIDs", %{
    node: node
  } do
    taken = assert_note!(node, "first")
    fresh = assert_note!(node, "second", refs: [taken.ref])

    assert fresh.ref != taken.ref
    assert fresh.ref =~ @shape and Ref.valid?(fresh.ref)
    assert Repo.aggregate(from(f in Fact, where: f.ref == ^taken.ref), :count) == 1

    for malformed <- [
          "f-12345678901234",
          hd(typos(taken.ref)),
          Ecto.UUID.dump!(taken.id),
          Ecto.UUID.dump!(node.id)
        ] do
      assert {:error, :not_found} = Ontology.get(malformed)
      assert {:error, :unknown_fact} = Ontology.explain(malformed)
    end

    assert {:ok, %Fact{id: id}} = Ontology.get(String.upcase(taken.id))
    assert id == taken.id
    assert {:ok, %{fact: %{id: ^id}}} = Ontology.explain(taken.ref)
  end
end
