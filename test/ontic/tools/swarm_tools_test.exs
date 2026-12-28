defmodule Ontic.Tools.SwarmToolsTest do
  # What the swarm tools read from their arguments, and who holds them
  # (ontic.tools.swarm). The rules of a swarm are tested with Ontic.Swarms.
  use Ontic.DataCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers

  alias Ontic.{Agents, Context, Tools}

  @tools ~w(swarm.start swarm.post swarm.read swarm.finish swarm.stop)

  setup :clean_secrets

  setup do
    s = seed!()
    {:ok, seeded: s, ctx: s.pm |> session!() |> ctx()}
  end

  defp refused(ctx, tool, args) do
    assert {:error, message} = Tools.call(ctx, tool, args)
    message
  end

  @tag spec: "ontic.tools.swarm"
  test "arguments that cannot be read are refused with what to change", %{ctx: ctx} do
    start = fn members ->
      refused(ctx, "swarm.start", %{"goal" => "Ship", "members" => members})
    end

    assert start.([]) =~ "at least one member"
    assert start.(["api"]) =~ "object with a handle"
    assert start.([%{"task" => "Look"}]) =~ "handle is required"
    assert start.([%{"handle" => "api"}]) =~ "Give api a task or a ticket_ref"

    assert start.([%{"handle" => "api", "task" => "Look", "ticket_ref" => "bw-9k1"}]) =~
             "not both"

    assert start.([%{"handle" => "api", "task" => "Look", "role" => "boss"}]) =~
             "author or reviewer"

    assert refused(ctx, "swarm.post", %{"text" => " "}) =~ "text is required"

    # Dropped, an unreadable name would wake the thread that started the swarm instead.
    for wake <- [["api", 7], ["api", ""], %{"api" => true}] do
      assert refused(ctx, "swarm.post", %{"text" => "Hi", "wake" => wake}) =~ "list of handles"
    end

    assert refused(ctx, "swarm.post", %{"text" => "Hi", "shows" => ["lib/a.ex", 7]}) =~
             "list of image ids and paths"

    assert refused(ctx, "swarm.read", %{"post" => "the last"}) =~ "post must be the number"
    assert refused(ctx, "swarm.read", %{"after" => -1}) =~ "after must be the number"
    assert refused(ctx, "swarm.finish", %{}) =~ "summary is required"
  end

  @tag spec: "ontic.tools.swarm"
  test "who may start workers starts a swarm, and who may write messages posts", %{seeded: s} do
    names = fn session -> session |> ctx() |> Tools.list() |> Enum.map(& &1["name"]) end
    wire = Enum.map(@tools, &Tools.wire_name/1)

    for {agent, kind} <- [{s.pm, :chat}, {s.worker, :worker}, {Agents.get("helper"), :helper}],
        do: assert(wire -- names.(session!(agent, kind: kind)) == [])

    # The seeded chief starts no workers. A session that only reads holds none.
    assert Enum.filter(wire, &(&1 in names.(session!(s.chief)))) == ~w(swarm_post swarm_read)
    extractor = names.(session!(s.extractor, kind: :eval))
    refute Enum.any?(wire, &(&1 in extractor))
  end

  @tag spec: "ontic.tools.swarm"
  test "the family stays small in every agent's context", %{ctx: ctx} do
    swarm = Enum.filter(Tools.list(ctx), &String.starts_with?(&1["name"], "swarm_"))
    assert length(swarm) == 5
    assert swarm |> Jason.encode!() |> Context.tokens() <= 800
  end
end
