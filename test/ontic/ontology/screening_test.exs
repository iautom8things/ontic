defmodule Ontic.Ontology.ScreeningTest do
  # Agent text in B1's list and map fields goes through the ledger's screen
  # leaf by leaf, and a finding that straddles two texts redacts both.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  alias Ontic.{Ledger, Ontology}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.Node

  # Finds SCREEN-ME, and with the process's :straddle set to two words, a
  # finding from the last letter of the first to the first letter of the
  # second, across the newline that joins them.
  defmodule FakeSecrets do
    @behaviour Ontic.Secrets
    @impl Ontic.Secrets
    def screen(text, _opts) do
      found =
        for {start, length} <- :binary.matches(text, "SCREEN-ME"),
            do: %{kind: "fake", start: String.length(binary_part(text, 0, start)), length: length}

      straddle =
        case Process.get(:straddle) do
          nil ->
            []

          :newline ->
            [%{kind: "fake", start: String.length(hd(String.split(text, "\n"))), length: 1}]

          {a, b} ->
            straddle(text, a, b) ++ straddle(text, b, a)
        end

      case found ++ straddle do
        [] -> :clean
        findings -> {:found, findings}
      end
    end

    defp straddle(text, first, second) do
      case :binary.match(text, first <> "\n" <> second) do
        {at, _length} ->
          [
            %{
              kind: "fake",
              start: String.length(binary_part(text, 0, at)) + String.length(first) - 1,
              length: 3
            }
          ]

        :nomatch ->
          []
      end
    end
  end

  setup do
    Ontic.TestEnv.put(Ontic.Secrets, impl: FakeSecrets)

    Ontology.Seeds.run!()
    %{agent: {:agent, Ontic.Agents.get("triage-pm").id, Ecto.UUID.generate(), 2}}
  end

  @tag spec: "ontic.ledger.screens_before_transaction"
  test "aliases and props are screened leaf by leaf and keep their shape", %{agent: agent} do
    {:ok, node} =
      Ontology.create_node(agent, %{
        kind: :person,
        name: "Zuri Yale",
        domain: :work,
        aliases: ["Zuri", "token SCREEN-ME here"],
        props: %{"pager" => "SCREEN-ME", "team" => ["triage", "SCREEN-ME"], "floor" => 3}
      })

    assert node.aliases == ["Zuri", "token [redacted] here"]

    assert node.props == %{
             "pager" => "[redacted]",
             "team" => ["triage", "[redacted]"],
             "floor" => 3
           }

    [change] = Repo.all(from c in Change, where: c.actor_kind == :agent)
    assert Enum.sort(change.redacted_fields) == ["nodes.aliases", "nodes.props"]
    refute inspect(Repo.get!(Node, node.id)) =~ "SCREEN-ME"
  end

  @tag spec: "ontic.ledger.screens_before_transaction"
  test "a finding across the join of two texts redacts both, and refuses archive text", %{
    agent: agent
  } do
    Process.put(:straddle, {"Ann", "Bob"})
    texts = %{name: {Node, :name, "Ann"}, aliases: {Node, :aliases, ["Bob"]}}

    {:ok, {change, stored}} =
      Ledger.transact(agent, "add", fn change -> {:ok, change.texts} end, texts: texts)

    assert stored.name in ["An[redacted]", "[redacted]nn"]
    assert hd(stored.aliases) in ["[redacted]ob", "Bo[redacted]"]
    assert Enum.sort(change.redacted_fields) == ["nodes.aliases", "nodes.name"]

    assert {:error, {:archive_text_refused, _fields, :secret_found}} =
             Ledger.transact({:backfill, "run-1"}, "add", fn _ -> {:ok, nil} end,
               texts: texts,
               archive: true
             )

    # A finding on a joining newline touches no text and still refuses.
    Process.put(:straddle, :newline)

    assert {:error, {:archive_text_refused, fields, :secret_found}} =
             Ledger.transact({:backfill, "run-1"}, "add", fn _ -> {:ok, nil} end,
               texts: texts,
               archive: true
             )

    assert "nodes.name" in fields
  end
end
