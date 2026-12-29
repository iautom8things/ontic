defmodule Ontic.Tools.Aliases do
  @moduledoc """
  The other names agents use for an argument (ontic.tools.argument_aliases). Claude Code
  does not send an argument a tool's schema lacks, so each stands in the schema too.
  """

  @aliases %{
    "q" => ["query"],
    "question" => ["query", "q"],
    "session" => ["session_id"],
    "id" => ["ticket_ref", "ref"],
    "ticket_ref" => ["session_id"]
  }

  @doc "`schema` with the other names of its arguments."
  @spec declare(map()) :: map()
  def declare(%{"properties" => properties} = schema) do
    others =
      for {other, name} <- others(properties), into: %{} do
        {other, %{"type" => properties[name]["type"], "description" => "Same as #{name}."}}
      end

    %{schema | "properties" => Map.merge(others, properties)}
  end

  @doc "`args` under the names `schema` has. The tool's own name wins over another one."
  @spec accept(map(), map()) :: map()
  def accept(args, %{"properties" => properties}) do
    for {other, name} <- others(properties), Map.has_key?(args, other), reduce: args do
      args ->
        {value, args} = Map.pop!(args, other)
        Map.put_new(args, name, value)
    end
  end

  # Only a tool on tickets calls its id a ticket's, and a start names no session.
  defp others(properties) do
    for {name, others} <- @aliases,
        Map.has_key?(properties, name),
        name != "id" or Map.has_key?(properties, "board"),
        name != "ticket_ref" or not Map.has_key?(properties, "prompt"),
        other <- others,
        not Map.has_key?(properties, other),
        do: {other, name}
  end
end
