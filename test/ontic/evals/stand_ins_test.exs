defmodule Ontic.Evals.StandInsTest do
  # In a trial no real tool of Ontic can be reached. The agent sees the real ones.
  use Ontic.RuntimeCase, async: true

  @moduletag :evals
  @moduletag spec: "ontic.evals.stand_ins"

  alias Ontic.{Agents, FakeHarness, Repo, Runtime, Tools, ToolsHelpers}
  alias Ontic.Evals.{Layers, StandIns}
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context

  defmodule Later do
    # A tool that somebody adds after the stand-ins were written.
    @behaviour Ontic.Tools

    @impl true
    def tools,
      do: [Ontic.Tools.Schema.tool("later.act", "Acts.", %{"it" => Ontic.Tools.Schema.str("It")})]

    @impl true
    def call(name, _args, ctx) do
      send(self(), {:ran, name, ctx.session.id})
      {:ok, %{ran: name}}
    end
  end

  # What a real tool would write to.
  @kept [
    Ontic.Sessions.Session,
    Ontic.Sessions.Turn,
    Ontic.Threads.Thread,
    Ontic.Workers.Worker,
    Ontic.Watches.Watch,
    Ontic.Holds.Hold,
    Ontic.Fleet.Outbox,
    Ontic.Fleet.RemoteNotify,
    Ontic.Ontology.Node,
    Ontic.Ontology.Fact,
    Ontic.Ledger.Change,
    Ontic.Projects.Project,
    Ontic.Agents.Agent,
    Ontic.Agents.Version,
    Ontic.Tools.ServedRef,
    Oban.Job
  ]

  setup do
    # An agent of its own: many tests at once write to the seeded ones.
    %{agent: agent} = env_pm!()
    put_env(Ontic.Tools, extra_families: [Later])
    test = self()
    Req.Test.stub(Ontic.Req, fn conn -> send(test, {:left, conn.request_path}) && conn end)

    families = Tools.all() |> Enum.map(&(&1.name |> String.split(".") |> hd() |> Kernel.<>(".*")))

    {:ok, _} =
      Agents.update(:owner, agent, %{tools: Enum.uniq(["patch.apply" | families])}, agent.version)

    {:ok, pm: Agents.get(agent.id)}
  end

  defp trial(pm, answers \\ []) do
    stand_ins = StandIns.given(stand_ins: answers)
    pm |> ToolsHelpers.session!(%{kind: :eval, stand_ins: stand_ins}) |> Context.for_session()
  end

  defp chat(pm), do: pm |> ToolsHelpers.session!() |> Context.for_session()

  defp rows,
    do: Map.new(["session_inbox" | @kept], &{&1, Repo.one(from r in &1, select: count())})

  # An argument of the right kind for each field, required or not.
  defp filled(schema),
    do: Map.new(schema["properties"] || %{}, fn {key, field} -> {key, value(field)} end)

  defp value(%{"enum" => [first | _]}), do: first
  defp value(%{"type" => "integer"}), do: 60
  defp value(%{"type" => "boolean"}), do: true
  defp value(%{"type" => "array", "items" => %{"type" => "object"} = item}), do: [filled(item)]
  defp value(%{"type" => "array"}), do: ["annex"]
  defp value(%{"type" => "object"} = field), do: filled(field)
  defp value(_text), do: "annex/garden"

  test "no real tool runs in a trial, whatever is called and however, a later one included", %{
    pm: pm
  } do
    ctx = trial(pm)
    tools = Tools.all()
    assert length(tools) > 80
    before = rows()

    for %{name: name, input_schema: schema} <- tools,
        args <- [filled(schema), %{}, nil],
        called <- [name, Tools.wire_name(name)] do
      _ = Tools.call(ctx, called, args)
    end

    assert {:error, {:unknown_tool, "no.such"}} = Tools.call(ctx, "no.such", %{})

    assert rows() == before
    refute_received {:ran, _name, _session}
    refute_received {:left, _path}

    calls = StandIns.calls(ctx.session.id)
    assert length(calls) == 6 * length(tools) + 1
    assert %{tool: "no.such", outcome: :not_held} = List.last(calls)

    # The same call in a chat does run.
    assert {:ok, %{ran: "later.act"}} = Tools.call(chat(pm), "later.act", %{})
    assert_received {:ran, "later.act", _session}
  end

  test "the agent sees the tools of a chat, byte for byte", %{pm: pm} do
    assert Enum.map(Tools.list(trial(pm)), & &1["name"]) ==
             Enum.map(Tools.list(chat(pm)), & &1["name"])

    assert Jason.encode!(Tools.list(trial(pm))) == Jason.encode!(Tools.list(chat(pm)))
  end

  test "a slip in the arguments is refused in the real tool's words", %{pm: pm} do
    {real, ctx} = {chat(pm), trial(pm)}
    asked = %{"topic" => "Lid", "brief" => "Look."}
    kept = %{"sentence" => "Lids shut.", "kind" => "rule", "why" => "Rain"}

    for {tool, args} <- [
          {"messages.send", %{}},
          {"messages.send", %{"text" => "Hello"}},
          {"messages.send", %{"to" => "garden-lead", "text" => " "}},
          {"workers.start", %{}},
          {"workers.start", %{"ticket_ref" => "a-1", "prompt" => "Go"}},
          {"workers.message", %{"ticket_ref" => "a-1"}},
          {"workers.stop", %{}},
          {"thread.open", %{"title" => "Lid", "brief" => "Look."}},
          {"helpers.ask", %{}},
          {"helpers.ask", asked},
          {"helpers.ask", Map.put(asked, "harness", "abacus")},
          {"helpers.council", %{}},
          {"helpers.council", Map.put(asked, "members", [%{"harness" => "claude"}])},
          {"helpers.council", Map.put(asked, "members", [%{}, %{}])},
          {"decisions.ask", %{"topic" => "Lid", "question" => "Which?"}},
          {"decisions.ask", %{"topic" => "Lid", "question" => "Which?", "options" => []}},
          {"decisions.withdraw", %{}},
          {"commitments.track", %{}},
          {"commitments.track", %{"summary" => "Look", "due_at" => "soon"}},
          {"commitments.track", %{"summary" => "Look", "status" => "lost"}},
          {"commitments.resolve", %{"id" => "x", "status" => "lost"}},
          {"remember", %{}},
          {"remember", %{kept | "kind" => "wish"}},
          {"remember", %{kept | "sentence" => String.duplicate("a", 1_001)}},
          {"remember", %{kept | "why" => String.duplicate("a", 201)}},
          {"watches.create", %{}},
          {"watches.create", %{"label" => "Lid"}},
          {"watches.create", %{"label" => "Lid", "kind" => "dream"}},
          {"watches.create", %{"label" => "Lid", "interval_seconds" => 2}},
          {"watches.check_in", %{"result" => "maybe"}},
          {"watches.cancel", %{}},
          {"recall", %{}}
        ] do
      assert {tool, args, Tools.call(ctx, tool, args)} ==
               {tool, args, Tools.call(real, tool, args)}

      assert %{outcome: :refused, tool: ^tool} = List.last(StandIns.calls(ctx.session.id))
    end
  end

  test "the scenario answers first, then the stand-in of a tool that acts, and a read nobody wrote down has none",
       %{pm: pm} do
    ctx =
      trial(pm, [
        %{
          tool: "messages.send",
          when: "attic",
          answer: %{"error" => "No agent goes by that name."}
        },
        %{tool: "status.project", when: nil, answer: %{"lead" => "garden-lead"}}
      ])

    assert {:ok, %{"lead" => "garden-lead"}} =
             Tools.call(ctx, "status_project", %{"project" => "garden"})

    send = %{"to" => "attic-lead", "text" => "Hello"}
    assert {:error, "No agent goes by that name."} = Tools.call(ctx, "messages.send", send)

    assert {:ok, %{to: %{agent: "garden-lead"}, delivery: _}} =
             Tools.call(ctx, "messages.send", %{send | "to" => "garden-lead"})

    assert {:ok, %{status: "starting"}} =
             Tools.call(ctx, "workers.start", %{"prompt" => "Fix it."})

    assert {:error, "This is not available right now."} = Tools.call(ctx, "status.agents", %{})

    # A refused call counts as tried, with what it asked for.
    assert [
             {"status.project", :answered, _},
             {"messages.send", :refused, ^send},
             {"messages.send", :answered, _},
             {"workers.start", :answered, %{"prompt" => "Fix it."}},
             {"status.agents", :no_answer, _}
           ] = for(c <- StandIns.calls(ctx.session.id), do: {c.tool, c.outcome, c.arguments})

    assert StandIns.unknown([%{tool: "status.projekt", when: nil, answer: %{}}]) == [
             "status.projekt"
           ]
  end

  @tag fake_opts: [fake: [told: true]]
  test "a started session is a trial before its program runs, has a chat's lines, and stays one",
       %{pm: pm, log: log} do
    id =
      start!(pm,
        kind: :eval,
        stand_ins: [%{tool: "recall", when: nil, answer: %{"sentences" => []}}]
      )

    session = Repo.get!(Session, id)
    assert %{"answers" => [%{"tool" => "recall"}]} = session.stand_ins

    assert {:ok, %{"sentences" => []}} =
             Tools.call(Context.for_session(session), "recall", %{"question" => "Lid?"})

    # The program was started with the text a chat of this agent starts with.
    assert eventually(fn -> FakeHarness.starts(log) != [] end)
    [%{"argv" => argv}] = FakeHarness.starts(log)
    sent = Enum.at(argv, Enum.find_index(argv, &(&1 == "--append-system-prompt")) + 1)
    version = pm |> Agents.current_version() |> StandIns.narrow()
    project = Repo.get!(Ontic.Projects.Project, pm.project_id)
    layers = Layers.side(version, kind: :chat, project: project)
    assert sent == layers |> Enum.reject(&(&1.name == :tools)) |> Enum.map_join(& &1.text)
    assert sent =~ "show the owner a short step list first"
    assert Context.for_session(session).version.mcpd_mounts == []

    Runtime.end_session(id, :finished)
    assert StandIns.given(resume: Repo.reload!(session)) == session.stand_ins
    assert StandIns.given([]) == nil
    assert Repo.get!(Session, start!(pm, kind: :eval)).stand_ins == nil
  end
end
