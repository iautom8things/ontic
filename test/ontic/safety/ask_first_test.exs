defmodule Ontic.Safety.AskFirstTest do
  # An agent that asks first stays so (ontic.workers.keeps_ask): the owner's two switches, and what
  # starts, restores or adds an agent on this machine. The starts of workers, threads and swarms
  # stand in the tests of those.
  # async: false -- row 1 writes every agent, the seeded ones too.
  use Ontic.RuntimeCase, async: false

  @moduletag :runtime
  @moduletag spec: "ontic.web.shell.req.safety_page"

  alias Ontic.{Agents, Flows, Helpers, Operator, Projects, Repo, Runtime, Safety, Settings}
  alias Ontic.{Threads, Tools, ToolsHelpers, Workers}
  alias Ontic.Agents.Blueprints
  alias Ontic.Helpers.Guest
  alias Ontic.Safety.{AskFirst, Switches}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  defp ask_stays!, do: :ok = Switches.switch(:owner, :ask_first, false)
  defp permission(agent), do: Agents.current_version(Agents.get(agent.id)).permission
  defp saved, do: Map.take(Settings.Resolve.export(), ~w(permission safety_preset))

  defp agent!(permission) do
    name = "Kip #{System.unique_integer([:positive])}"

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        name: name,
        slug: String.replace(String.downcase(name), " ", "-"),
        kind: :chat,
        harness: :claude,
        profile: "work",
        model: "opus",
        permission: permission
      })

    agent
  end

  defp worker!(fields) do
    {:ok, {_change, worker}} =
      Ontic.Ledger.transact({:system, :test}, "A worker", fn _change ->
        {:ok,
         Repo.insert!(
           struct!(
             %Worker{
               ticket_ref: "harbor-#{System.unique_integer([:positive])}",
               title: "Paint the shed",
               board: "/tmp/b",
               repo: "/tmp/b",
               status: :started
             },
             fields
           )
         )}
      end)

    worker
  end

  test "the switch makes everybody ask, also what waits or ended, and everybody free again", %{
    seeded: s
  } do
    asked = agent!(:run_free)
    away = agent!(:run_free)
    {:ok, _} = Agents.archive(:owner, away)
    {:ok, thread} = Threads.create_standalone(%{permission: :run_free}, by: :owner)
    live = start!(asked, kind: :chat)

    # Each of these takes Run free from the chat that started it, and none has a pick.
    starter = ToolsHelpers.session!(s.pm, %{mode: :run_free, status: :ended})
    over = worker!(%{started_by_session_id: starter.id, status: :dequeued})
    there = worker!(%{started_by_remote: %{"peer" => "annex", "run_free" => true}})
    helper = ToolsHelpers.session!(s.pm, %{kind: :helper, mode: :run_free, status: :ended})
    # Idle with no program, on a version that runs free.
    idle = ToolsHelpers.session!(asked, %{status: :idle})
    for w <- [over, there], do: assert(Workers.permission(w.ticket_ref) == :run_free)

    assert :ok = AskFirst.switch(:owner, false)
    assert saved() == %{"permission" => "ask", "safety_preset" => "by_hand"}
    assert %{free: %{agents: 0, others: []}, new_agents: :ask} = Safety.read()
    for agent <- [asked, away], do: assert(permission(agent) == :ask)
    assert Threads.get(thread.id).permission == :ask
    assert Runtime.info(live).mode == :ask
    for w <- [over, there], do: assert(Workers.permission(w.ticket_ref) == :ask)
    for row <- [helper, idle], do: assert(Repo.reload!(row).mode == :ask)
    # An old failure does not look new, and one that waits keeps its place.
    for w <- [over, there], do: assert(Repo.reload!(w).updated_at == w.updated_at)

    assert :ok = AskFirst.switch(:owner, true)
    assert saved() == %{"permission" => "run_free", "safety_preset" => "by_hand"}
    state = Safety.read()
    assert state.free.agents == state.free.total
    assert state.new_agents == :run_free
    assert Threads.get(thread.id).permission == :run_free
    assert Runtime.info(live).mode == :gate_answered
    assert Workers.permission(over.ticket_ref) == :run_free
    assert Helpers.permission(Repo.reload!(idle)) == :run_free
    assert Repo.reload!(helper).mode == :gate_answered
  end

  @tag spec: "ontic.workers.keeps_ask"
  test "an idle chat that was made to ask still asks when it can only go on in a new session" do
    Ontic.TestEnv.put(Ontic.FakeHarness, resumable: false)
    agent = agent!(:run_free)
    idle = ToolsHelpers.session!(agent, %{status: :idle, mode: :run_free, turn: 0})
    :ok = AskFirst.switch(:owner, false)

    assert {:ok, id} = Runtime.wake_for_message(Repo.reload!(idle))
    assert id != idle.id
    assert Repo.reload!(idle).status == :ended
    assert Runtime.info(id).mode == :ask
  end

  test "it keeps a preset that was picked, and only the owner has it" do
    :ok = Settings.put_now(:owner, "safety_preset", "open")
    assert :ok = AskFirst.switch(:owner, false)
    assert saved() == %{"permission" => "ask", "safety_preset" => "open"}
    assert {:error, :owner_only} = AskFirst.switch({:system, :test}, true)
    assert saved()["permission"] == "ask"
  end

  test "new agents start as today until the owner picked, and then as they said" do
    draft = &Blueprints.apply_to_draft(%{}, &1).permission
    assert {draft.("project_pm"), draft.("research_analyst")} == {:run_free, :ask}
    # Setup writes this one too, so it is no pick.
    :ok = Settings.put_now(:owner, "permission", "ask")
    assert draft.("project_pm") == :run_free

    :ok = AskFirst.switch(:owner, false)
    assert draft.("project_pm") == :ask
    {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})
    {:ok, pm} = Projects.Lead.ensure(:owner, garden)
    assert permission(pm) == :ask

    # The PM's template can run free again alone, and a new PM still starts as the owner said.
    template = Agents.get(Projects.Lead.template_slug())
    {:ok, _} = Agents.update(:owner, template, %{permission: :run_free}, template.version)
    {:ok, letters} = Projects.create(:owner, %{name: "Letters", domain: :personal})
    {:ok, pm} = Projects.Lead.ensure(:owner, letters)
    assert permission(pm) == :ask

    :ok = AskFirst.switch(:owner, true)
    assert draft.("research_analyst") == :run_free
  end

  @tag spec: ["ontic.web.shell.req.safety_page", "ontic.web.shell.req.diagnose_run_free"]
  test "once the owner picked, the Operator goes by its own switch and a restart leaves it" do
    :ok = AskFirst.switch(:owner, false)
    Ontic.Ontology.Seeds.run!()
    operator = Operator.agent()
    assert permission(operator) == :ask
    assert operator |> start!(kind: :chat) |> Runtime.info() |> Map.fetch!(:mode) != :run_free
    refute Safety.read().free.agents > 0
  end

  describe "an agent that asks" do
    setup %{seeded: s} do
      ctx = fn mode -> s.chief |> ToolsHelpers.session!(%{mode: mode}) |> ToolsHelpers.ctx() end
      %{asks: ctx.(:ask), free: ctx.(:run_free)}
    end

    test "turns on Run free only while the switch is on", c do
      kip = agent!(:ask)
      update = &Tools.call(&1, "agents.update", %{"agent" => kip.slug, "permission" => &2})
      assert {:ok, _} = update.(c.asks, "run_free")
      assert {:ok, _} = update.(c.asks, "ask")

      ask_stays!()

      assert {:error, "You ask first, and an agent that asks cannot set Run free" <> _} =
               update.(c.asks, "run_free")

      assert permission(kip) == :ask

      new = %{
        "slug" => "reed",
        "name" => "Reed",
        "kind" => "chat",
        "harness" => "claude",
        "model" => "opus",
        "profile" => "personal",
        "permission" => "run_free"
      }

      assert {:error, "You ask first" <> _} = Tools.call(c.asks, "agents.create", new)
      assert Agents.get("reed") == nil
      assert {:ok, _} = Tools.call(c.asks, "agents.create", %{new | "permission" => "ask"})
      # One that runs free itself may.
      assert {:ok, _} = update.(c.free, "run_free")
    end

    test "restores a version without its permission, and the owner with it", c do
      kip = agent!(:run_free)
      {:ok, _} = Agents.update(:owner, kip, %{permission: :ask, model: "sonnet"}, 1)
      restore = &Tools.call(&1, "agents.restore_version", %{"agent" => kip.slug, "version" => 1})

      ask_stays!()
      assert {:ok, _} = restore.(c.asks)
      assert %{permission: :ask, model: "opus"} = Agents.current_version(Agents.get(kip.id))

      # After a pick also with the switch on, and for one that runs free.
      :ok = Switches.switch(:owner, :ask_first, true)
      :ok = Settings.put_now(:owner, "safety_preset", "by_hand")
      assert {:ok, _} = restore.(c.free)
      assert permission(kip) == :ask

      {:ok, _} = Agents.restore_version(:owner, Agents.get(kip.id), 1, Agents.get(kip.id).version)
      assert permission(kip) == :run_free
    end
  end

  test "a flow that nobody started runs free until the owner picked", %{seeded: s} do
    step = fn ->
      {:ok, run} =
        Flows.start_run(%{
          title: "Count the seeds",
          mode: :sequential,
          project_id: s.triage.id,
          domain: :work,
          steps: [%{name: "count", prompt: "Count them", harness: "claude"}]
        })

      {:ok, _} = Flows.advance(run.id)
      [%{session_id: id}] = Flows.get_run(run.id).steps
      Helpers.permission(Repo.get!(Session, id))
    end

    assert step.() == :run_free
    :ok = AskFirst.switch(:owner, false)
    assert step.() == :ask
  end

  test "a linked machine's word that its agent runs free counts for a helper while the switch is on" do
    Ontic.FleetStub.use_stub!()

    ask = fn ->
      actor = {:remote_agent, "annex", "pm", Ecto.UUID.generate(), :work}
      args = %{"brief" => "Count them", "harness" => "claude", "run_free" => true}
      {:ok, %{session_id: id}} = Guest.ask(actor, Ecto.UUID.generate(), args)
      Helpers.permission(Repo.get!(Session, id))
    end

    assert ask.() == :run_free
    ask_stays!()
    assert ask.() == :ask
  end
end
