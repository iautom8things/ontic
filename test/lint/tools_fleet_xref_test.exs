defmodule Ontic.Lint.ToolsFleetXrefTest do
  # An agent's tool reaches another machine only with an agent key
  # (ontic.tools.agent_key_only): no Ontic.Tools.* module, and no fleet
  # module one of them calls, names the fleet store, the live peer
  # processes or their request marker, and so never the operator key.
  use ExUnit.Case, async: true

  @moduletag :lint

  alias Ontic.Fleet.AgentRpc

  @forbidden [Ontic.Fleet.Store, Ontic.Fleet.Peer, Ontic.Fleet.Manager, :ontic_fleet]

  @tag spec: "ontic.tools.agent_key_only"
  test "no tool module, nor a fleet module a tool calls, names the store, the peers or the operator key" do
    {:ok, modules} = :application.get_key(:ontic, :modules)
    tools = Enum.filter(modules, &tool?/1)
    assert Ontic.Tools.Workers in tools

    reached = reach(tools, MapSet.new())
    assert AgentRpc in reached

    found = for mod <- reached, atom <- atoms(mod), atom in @forbidden, do: {mod, atom}
    assert found == []

    assert_raise FunctionClauseError, fn -> AgentRpc.key_path("annex", :operator) end
  end

  defp tool?(mod) do
    name = Atom.to_string(mod)
    name == "Elixir.Ontic.Tools" or String.starts_with?(name, "Elixir.Ontic.Tools.")
  end

  # The tool modules, and every Ontic.Fleet module reachable from them
  # through other Ontic.Fleet modules.
  defp reach([], seen), do: seen

  defp reach([mod | rest], seen) do
    if mod in seen do
      reach(rest, seen)
    else
      fleet = for atom <- atoms(mod), fleet?(atom), do: atom
      reach(fleet ++ rest, MapSet.put(seen, mod))
    end
  end

  defp fleet?(atom),
    do:
      String.starts_with?(Atom.to_string(atom), "Elixir.Ontic.Fleet.") and
        is_list(:code.which(atom))

  defp atoms(mod) do
    {:ok, {^mod, [atoms: atoms]}} = :beam_lib.chunks(:code.which(mod), [:atoms])
    Enum.map(atoms, &elem(&1, 1))
  end
end
