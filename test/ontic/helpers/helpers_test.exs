defmodule Ontic.HelpersTest do
  # helpers.ask from a live parent session on the fake harness: the helper
  # session it starts, the refusals that write nothing, the watcher's answer
  # back to the parent, a parent that ended, a helper that crashed, the
  # parent's work item and a restart (ontic.helpers).
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  alias Ontic.{Agents, FakeHarness, Helpers, Paths, Repo, Runtime, Tools}
  alias Ontic.Harness.Claude
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.{Asks, Inbox, Recovery, Records}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Tools.Tokens

  defp ask(parent_id, args),
    do: Tools.call(Ontic.ToolsHelpers.ctx(Repo.get!(Session, parent_id)), "helpers.ask", args)

  defp helpers(parent_id),
    do:
      Repo.all(from s in Session, where: s.kind == :helper and s.parent_session_id == ^parent_id)

  defp said(log, session_id) do
    for p <- FakeHarness.prompts(log), p["session"] == session_id, do: p["text"]
  end

  defp work(session_id), do: :sys.get_state(Runtime.whereis(session_id)).core.work

  defp mode(session_id), do: :sys.get_state(Runtime.whereis(session_id)).core.mode

  defp helper_row!(s, pm, attrs) do
    template = Agents.get("helper")

    Records.create!(
      Map.merge(
        %{
          agent_id: template.id,
          agent_version_id: Agents.current_version(template).id,
          kind: :helper,
          harness: :claude,
          model: "opus",
          profile: "work",
          domain: :work,
          project_id: s.triage.id,
          cwd: Paths.workdir("triage"),
          parent_session_id: pm,
          started_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  # What the helper's own Claude harness answers for an ordinary Bash call,
  # started from the launch the helper runs with: the reply's behavior and
  # the events it raised.
  defp ordinary_call(helper_id) do
    {_writes, state} = Claude.handshake(:sys.get_state(Runtime.whereis(helper_id)).launch)

    request =
      Jason.encode!(%{
        "type" => "control_request",
        "request_id" => "req-1",
        "request" => %{
          "subtype" => "can_use_tool",
          "tool_name" => "Bash",
          "input" => %{"command" => "mix test"},
          "tool_use_id" => "toolu_1"
        }
      })

    {events, replies, _state} = Claude.handle_line(request, state)

    behavior =
      for reply <- replies do
        %{"response" => %{"response" => %{"behavior" => b}}} =
          reply |> IO.iodata_to_binary() |> Jason.decode!()

        b
      end

    {behavior, events}
  end

  # Env PM, the personal-project agent RuntimeCase makes, with helpers.* granted.
  defp env_helpers! do
    %{agent: agent} = env = env_pm!()
    {:ok, _} = Agents.update(:owner, agent, %{tools: ["helpers.*"]}, agent.version)
    %{env | agent: Agents.get(agent.id)}
  end

  @tag spec: "ontic.deploy.req.in_app_update"
  test "a helper waiting on a hold can finish during drain", %{seeded: s} do
    dir = Ontic.TestTmp.dir!("helper-hold")
    put_env(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, dir))
    pm = start!(s.pm)

    {:ok, %{session_id: id}} =
      ask(pm, %{"brief" => "!approval Bash\n!reply Reviewed.", "harness" => "claude"})

    assert eventually(fn -> Runtime.info(id).status == :waiting end)
    File.touch!(Ontic.Ops.Quiet.drain_file())
    refute Ontic.Ops.Quiet.report().quiet
    [{watcher, _}] = Registry.lookup(Runtime.Registry, Helpers.Watcher.key(id))
    monitor = Process.monitor(watcher)
    assert :ok = Runtime.answer_waiting(id, "req-1", :allow)
    assert_receive {:DOWN, ^monitor, :process, ^watcher, :normal}, 5_000
    refute Helpers.owed?(Repo.get!(Session, id))
    assert eventually(fn -> Ontic.Ops.Quiet.report().quiet end)
  end

  @tag spec: "ontic.helpers.ask_starts_helper"
  @tag spec: "ontic.house.req.jobs"
  @tag spec: "ontic.house.req.domain_guard"
  test "House names only topicless helpers from the brief on the pick the owner saved", %{
    seeded: s,
    log: log
  } do
    runner = fn pick, _, input ->
      send(self(), {:naming, pick.profile, input})
      {:ok, %{text: Jason.encode!(%{title: ~s("**Review migration rollback**")})}}
    end

    put_env(Ontic.House, enabled: true, runner: runner)
    pm = start!(s.pm)
    args = %{"brief" => "Review the migration.\nCheck the rollback.", "harness" => "claude"}
    topic = String.duplicate("e\u0301", 60)
    long = Map.put(args, "brief", String.duplicate("Read. ", 3500) <> "Report.")
    assert {:ok, %{session_id: named}} = ask(pm, Map.put(long, "topic", " #{topic} extra "))
    assert Repo.get!(Session, named).title == topic

    assert {:ok, %{session_id: unnamed}} = ask(pm, args)
    assert Repo.get!(Session, unnamed).title == nil
    assert eventually(fn -> work(pm) == %{} end)

    assert [received] = said(log, named)
    assert received =~ long["brief"]

    assert [job] = all_enqueued(worker: Ontic.Jobs.House, args: %{task: "name_session"})
    assert job.args["id"] == unnamed
    refute inspect(job.args) =~ "Review the migration"
    assert :ok = Ontic.House.save_pick(:work, :claude, "work", "haiku")
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Agents.Presence.topic())
    assert :ok = Ontic.Jobs.House.perform(job)
    assert_received {:naming, "work", input}
    assert input == args["brief"]
    assert Repo.get!(Session, unnamed).title == "Review migration rollback"
    assert_received {:thread_changed, _}
    assert Repo.get!(Session, named).title == topic
  end

  @tag spec: "ontic.helpers.models_catalog"
  test "ask checks a catalog-only model and its effort on the requested profile", %{seeded: s} do
    pm = start!(s.pm)

    Ontic.Harness.Models.Catalog.put_for_test(:codex, "personal", [
      %{id: "gpt-preview", efforts: ["high"]}
    ])

    args = %{
      "brief" => "!hang",
      "harness" => "codex",
      "profile" => "personal",
      "model" => "gpt-preview",
      "effort" => "high"
    }

    assert {:error, "Codex has no model gpt-preview." <> _} =
             ask(pm, %{args | "profile" => "work"})

    assert {:error, "GPT-Preview has no effort level low. It takes high."} =
             ask(pm, %{args | "effort" => "low"})

    assert helpers(pm) == []
    assert {:ok, _} = ask(pm, args)
    assert [%{profile: "personal", model: "gpt-preview", effort: :high}] = helpers(pm)
    assert {:ok, %{model: "gpt-preview"}} = ask(pm, Map.delete(args, "model"))
  end

  describe "daybreak" do
    setup %{seeded: s} do
      # As Codex lists them: the default first, and not by age.
      Ontic.Harness.Models.Catalog.put_for_test(:codex, "work", [
        %{id: "gpt-6.3-astra", efforts: ["high"]},
        %{id: "gpt-5.6-sol", efforts: ["high"], daybreak: "daybreakBlue"},
        %{id: "gpt-6-sol", efforts: ["high"], daybreak: "daybreakBlue"},
        %{id: "gpt-6-luna", efforts: ["high"], daybreak: "daybreakRed"}
      ])

      %{pm: start!(s.pm), args: %{"brief" => "!hang", "harness" => "codex", "profile" => "work"}}
    end

    defp launched(id), do: :sys.get_state(Runtime.whereis(id)).launch.access_program

    @tag spec: "ontic.helpers.daybreak"
    test "a model that has it runs with the login's program, after a resume too", %{
      pm: pm,
      args: args
    } do
      args =
        Map.merge(args, %{"daybreak" => true, "model" => "gpt-6-luna", "brief" => "!reply Ok."})

      assert {:ok, %{session_id: id, model: "gpt-6-luna", daybreak: true}} = ask(pm, args)
      assert eventually(fn -> Runtime.whereis(id) == nil end, 15_000)
      assert %{access_program: "daybreakRed", status: :ended} = row = Repo.get!(Session, id)

      assert {:ok, ^id} = OnticWeb.SessionLive.resume(row)
      assert launched(id) == "daybreakRed"
    end

    @tag spec: "ontic.helpers.daybreak"
    test "with no model named the newest that has it runs", %{pm: pm, args: args} do
      assert {:ok, %{session_id: id, model: "gpt-6-sol", daybreak: true}} =
               ask(pm, Map.put(args, "daybreak", true))

      assert launched(id) == "daybreakBlue"
    end

    @tag spec: "ontic.helpers.daybreak"
    test "where there is none, nothing starts and the answer says which models have it", %{
      pm: pm,
      args: args
    } do
      Ontic.Harness.Models.Catalog.put_for_test(:codex, "personal", [%{id: "gpt-6-sol"}])
      args = Map.put(args, "daybreak", true)

      for {more, why} <- [
            {%{"model" => "gpt-6.3-astra"},
             "The Codex login work has no Daybreak for gpt-6.3-astra, but it has it for these, newest first: gpt-6-sol, gpt-6-luna, gpt-5.6-sol."},
            {%{"profile" => "personal"},
             "The Codex login personal has no Daybreak for any model."},
            {%{"harness" => "claude"},
             "Only Codex has Daybreak, so the Claude login work has it for no model."},
            {%{"daybreak" => "yes"}, "daybreak must be true or false."}
          ] do
        assert {:error, ^why} = ask(pm, Map.merge(args, more))
      end

      assert helpers(pm) == []
    end

    @tag spec: "ontic.helpers.daybreak"
    test "off runs the default model without it", %{pm: pm, args: args} do
      for off <- [%{}, %{"daybreak" => false}] do
        assert {:ok, %{session_id: id, model: "gpt-6.3-astra", daybreak: false}} =
                 ask(pm, Map.merge(args, off))

        assert launched(id) == nil
      end

      assert {:ok, %{session_id: id, daybreak: false}} =
               ask(pm, Map.put(args, "model", "gpt-6-sol"))

      assert Repo.get!(Session, id).access_program == nil
    end
  end

  @tag spec: "ontic.helpers.ask_starts_helper"
  @tag spec: "ontic.helpers.answer_returns"
  @tag spec: "ontic.helpers.parent_waits"
  @tag spec: "ontic.runtime.session.req.helper_kind_and_effort"
  test "helpers.ask starts a helper on the parent's project, and its answer comes back to the parent",
       %{seeded: s, log: log} do
    pm = start!(s.pm)

    assert {:ok, answer} =
             ask(pm, %{
               "brief" => "!reply The claims hold.",
               "harness" => "claude",
               "effort" => "xhigh"
             })

    assert [helper] = helpers(pm)
    assert answer.session_id == helper.id

    assert {helper.kind, helper.project_id, helper.parent_session_id} ==
             {:helper, s.triage.id, pm}

    assert {helper.harness, helper.model, helper.effort, helper.profile} ==
             {:claude, "opus", :xhigh, "work"}

    assert helper.agent_id == Agents.get("helper").id
    assert answer.helper == "Claude Opus xhigh"
    assert answer.thread == Helpers.thread_url(helper.id)

    # The helper's harness got the brief and the parent's name.
    assert eventually(fn -> said(log, helper.id) != [] end)
    assert [brief] = said(log, helper.id)

    assert brief =~
             "[Ontic: Triage PM, session #{pm}, sent this with helpers.ask. Not from Owner.]"

    assert Repo.get_by!(Turn, session_id: helper.id, seq: 1).by == :peer
    assert brief =~ "!reply The claims hold."
    assert brief =~ "Your parent is Triage PM, session #{pm}."

    assert eventually(fn -> Enum.any?(said(log, pm), &(&1 =~ "Claude Opus xhigh answered:")) end)
    text = Enum.find(said(log, pm), &(&1 =~ "answered:"))

    assert text =~
             "[Ontic: Claude Opus xhigh, session #{helper.id}, sent this with helpers.answer. Not from Owner.]"

    assert text =~ "Claude Opus xhigh answered:\n\nThe claims hold."
    assert text =~ "Its thread: " <> Helpers.thread_url(helper.id)

    assert eventually(fn -> not Helpers.answering?(helper.id) end)
    assert eventually(fn -> work(pm) == %{} end)
    refute Helpers.owed?(Repo.reload!(helper))

    assert eventually(fn -> Runtime.whereis(helper.id) == nil end)
    assert %Session{status: :ended, end_reason: :finished} = row = Repo.reload!(helper)
    assert Helpers.live(pm) == []
    refute Map.has_key?(Ontic.Agents.Presence.helpers(), {:chat, s.pm.id})

    # A later reply resumes the same thread without notifying the parent.
    assert {:ok, id} = OnticWeb.SessionLive.resume(row)
    assert id == helper.id
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(helper.id))
    :ok = Runtime.send_message(helper.id, "m-later", "!reply A later thought.")
    await_event(helper.id, {:message_done, _})
    await_event(helper.id, {:turn_done, _})
    refute Enum.any?(said(log, pm), &(&1 =~ "A later thought."))
  end

  @tag spec: "ontic.helpers.answer_returns"
  @tag spec: "ontic.helpers.first_class"
  test "The owner's message mid-turn is the helper's next turn, and the answer after it goes to the parent",
       %{seeded: s, log: log} do
    pm = start!(s.pm)
    file = Path.join(Ontic.TestTmp.dir!("helper-steer"), "turn.jsonl")

    File.write!(file, """
    {"event": "text_delta", "message_id": "a1", "text": "A first draft."}
    {"event": "message_done", "message_id": "a1"}
    {"sleep": 1500}
    """)

    {:ok, %{session_id: id}} = ask(pm, %{"brief" => "!replay " <> file, "harness" => "claude"})
    assert eventually(fn -> said(log, id) != [] end)
    :ok = Runtime.send_message(id, "m-steer", "!reply The steered answer.")

    assert eventually(
             fn ->
               Enum.any?(said(log, pm), &(&1 =~ "Claude Opus answered:\n\nThe steered answer."))
             end,
             8_000
           )

    refute Enum.any?(said(log, pm), &(&1 =~ "A first draft."))
  end

  @tag spec: "ontic.helpers.first_class"
  @tag spec: "ontic.helpers.parent_permission"
  test "Resume reopens an ended helper in its own row, on its model, effort and the permission they picked",
       %{seeded: s, log: log} do
    pm = start!(s.pm)

    {:ok, %{session_id: id}} =
      ask(pm, %{"brief" => "!reply Done.", "harness" => "claude", "effort" => "high"})

    assert eventually(fn -> Runtime.whereis(id) == nil end, 5_000)

    # Their pick on the ended helper's switch waits on its record.
    assert {:ok, :ask} = Helpers.set_permission(id, :ask)
    row = Repo.get!(Session, id)
    assert row.status == :ended
    assert OnticWeb.SessionLive.resumable?(row)

    assert {:ok, ^id} = OnticWeb.SessionLive.resume(row)
    assert Repo.get!(Session, id).status != :ended
    assert {Repo.get!(Session, id).model, Repo.get!(Session, id).effort} == {"opus", :high}

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.starts(log),
               &(&1["session"] == id and &1["resume"] == row.harness_session_id)
             )
           end)

    assert eventually(fn -> mode(id) == :ask end)
  end

  describe "switch" do
    @to %{model: "sonnet", effort: :high, access_program: nil}
    @was %{model: "opus", effort: nil, access_program: nil}

    defp slow_turn! do
      file = Path.join(Ontic.TestTmp.dir!("helper-switch"), "turn.jsonl")

      File.write!(file, """
      {"event": "text_delta", "message_id": "a1", "text": "The claims hold."}
      {"event": "message_done", "message_id": "a1"}
      {"sleep": 1500}
      """)

      "!replay " <> file
    end

    defp runs(id), do: Repo.get!(Session, id) |> Map.take([:model, :effort, :access_program])

    defp ran(id),
      do:
        Repo.all(from t in Turn, where: t.session_id == ^id, order_by: t.seq)
        |> Enum.map(& &1.ran)

    defp starts(log, id), do: Enum.filter(FakeHarness.starts(log), &(&1["session"] == id))

    @tag spec: "ontic.helpers.switch"
    test "a pick made while a turn runs waits for its end, and the parent still gets the answer",
         %{seeded: s, log: log} do
      pm = start!(s.pm)
      {:ok, %{session_id: id}} = ask(pm, %{"brief" => slow_turn!(), "harness" => "claude"})
      assert eventually(fn -> said(log, id) != [] end)

      assert :ok = Helpers.switch(id, @to)
      assert runs(id) == @was
      assert %{switching?: true, pick: @to} = Runtime.info(id)

      assert eventually(
               fn ->
                 Enum.any?(said(log, pm), &(&1 =~ "Claude Opus answered:\n\nThe claims hold."))
               end,
               8_000
             )

      assert eventually(fn -> Runtime.whereis(id) == nil end, 5_000)
      assert runs(id) == @to
      assert [%{"model" => "opus"}] = ran(id)
      assert [_once] = starts(log, id)
    end

    @tag spec: "ontic.helpers.switch"
    test "a message behind the turn runs on the pick in the same conversation, and its answer goes to the parent",
         %{seeded: s, log: log} do
      pm = start!(s.pm)
      {:ok, %{session_id: id}} = ask(pm, %{"brief" => slow_turn!(), "harness" => "claude"})
      assert eventually(fn -> said(log, id) != [] end)

      assert :ok = Helpers.switch(id, @to)
      :ok = Runtime.send_message(id, "m-next", "!reply On the new model.")

      assert eventually(
               fn -> Enum.any?(said(log, pm), &(&1 =~ "answered:\n\nOn the new model.")) end,
               10_000
             )

      refute Enum.any?(said(log, pm), &(&1 =~ "ended without an answer"))
      refute Enum.any?(said(log, pm), &(&1 =~ "The claims hold."))
      assert [_first, %{"resume" => resume}] = starts(log, id)
      assert resume == Repo.get!(Session, id).harness_session_id
      assert [%{"model" => "opus"}, nil] = ran(id)
      assert [_one] = helpers(pm)
    end

    @tag spec: "ontic.helpers.switch"
    test "a start on the pick that fails tells the parent", %{seeded: s, log: log} do
      pm = start!(s.pm)
      {:ok, %{session_id: id}} = ask(pm, %{"brief" => slow_turn!(), "harness" => "claude"})
      assert eventually(fn -> said(log, id) != [] end)

      assert :ok = Helpers.switch(id, @to)
      :ok = Runtime.send_message(id, "m-next", "!reply Never said.")
      launch = Ontic.Env.get(Ontic.Runtime.Launch, [])
      gone = Keyword.put(launch, :shim_dir, Ontic.TestTmp.dir!("no-harness"))
      FakeHarness.put_env(Ontic.Runtime.Launch, gone)

      assert eventually(
               fn ->
                 Enum.any?(
                   said(log, pm),
                   &(&1 =~ "Claude Opus ended without an answer: it hit an error.")
                 )
               end,
               10_000
             )

      assert %{status: :ended, end_reason: :error} = Repo.get!(Session, id)
    end

    @tag spec: "ontic.helpers.switch"
    test "picking again what runs takes the waiting pick back", %{seeded: s, log: log} do
      pm = start!(s.pm)
      {:ok, %{session_id: id}} = ask(pm, %{"brief" => slow_turn!(), "harness" => "claude"})
      assert eventually(fn -> said(log, id) != [] end)

      assert :ok = Helpers.switch(id, @to)
      assert :ok = Helpers.switch(id, @was)
      assert %{switching?: false} = Runtime.info(id)
      :ok = Runtime.send_message(id, "m-next", "!reply Still the same.")

      assert eventually(
               fn -> Enum.any?(said(log, pm), &(&1 =~ "answered:\n\nStill the same.")) end,
               10_000
             )

      assert [_once] = starts(log, id)
      assert runs(id) == @was
    end

    @tag spec: "ontic.helpers.switch"
    test "an ended helper starts on the pick, and an idle one starts again for its next message",
         %{seeded: s, log: log} do
      pm = start!(s.pm)
      {:ok, %{session_id: id}} = ask(pm, %{"brief" => "!reply Done.", "harness" => "claude"})
      assert eventually(fn -> Runtime.whereis(id) == nil end, 5_000)

      assert :ok = Helpers.switch(id, @to)
      assert runs(id) == @to
      assert {:ok, ^id} = OnticWeb.SessionLive.resume(Repo.get!(Session, id))
      launch = :sys.get_state(Runtime.whereis(id)).launch
      assert {launch.model, launch.effort} == {"sonnet", "high"}

      :ok = Runtime.send_message(id, "m-2", "!reply Two.")
      assert eventually(fn -> match?(%{status: :idle, turn_seq: 2}, Runtime.info(id)) end, 5_000)

      haiku = %{@to | model: "haiku", effort: nil}
      assert :ok = Helpers.switch(id, haiku)
      assert runs(id) == haiku
      assert %{status: :idle, switching?: false} = Runtime.info(id)
      assert :ok = Runtime.send_message(id, "m-3", "!reply Three.")
      assert eventually(fn -> match?(%{status: :idle, turn_seq: 3}, Runtime.info(id)) end, 8_000)
      assert :sys.get_state(Runtime.whereis(id)).launch.model == "haiku"
      assert [%{"model" => "opus"}, %{"model" => "sonnet", "effort" => "high"}, nil] = ran(id)
      assert "!reply Three." in Enum.map(said(log, id), &String.trim/1)
    end
  end

  @tag spec: "ontic.helpers.first_class"
  @tag spec: "ontic.runtime.floor.hello_or_ask_him"
  test "Run free on a helper with no live session waits gate-answered, so its next start never runs unchecked",
       %{seeded: s} do
    pm = start!(s.pm)
    {:ok, %{session_id: id}} = ask(pm, %{"brief" => "!reply Done.", "harness" => "claude"})
    assert eventually(fn -> Runtime.whereis(id) == nil end, 5_000)

    # One that ran free stays so; turned off and on again, it waits gate-answered.
    assert {:ok, :run_free} = Helpers.set_permission(id, :run_free)
    assert {:ok, :ask} = Helpers.set_permission(id, :ask)
    assert {:ok, :gate_answered} = Helpers.set_permission(id, :run_free)
    assert Repo.get!(Session, id).mode == :gate_answered

    assert {:ok, ^id} = OnticWeb.SessionLive.resume(Repo.get!(Session, id))
    assert mode(id) == :gate_answered
    assert :sys.get_state(Runtime.whereis(id)).launch.permission == :gate_answered
  end

  @tag spec: "ontic.helpers.parent_permission"
  test "a helper of a run-free parent runs free and asks nothing for an ordinary call; an ask-me parent's helper asks",
       %{seeded: s} do
    pm = start!(s.pm)
    assert Agents.current_version(s.pm).permission == :run_free
    {:ok, %{session_id: free}} = ask(pm, %{"brief" => "!hang", "harness" => "claude"})

    assert mode(free) == :run_free
    assert ordinary_call(free) == {["allow"], []}
    assert Repo.aggregate(Hold, :count) == 0

    %{agent: env_pm} = env_helpers!()
    assert Agents.current_version(env_pm).permission == :ask
    parent = start!(env_pm)
    {:ok, %{session_id: asking}} = ask(parent, %{"brief" => "!hang", "harness" => "claude"})

    assert mode(asking) == :ask
    assert {[], [{:approval_requested, %{request_id: "req-1"}}]} = ordinary_call(asking)
  end

  @tag spec: "ontic.helpers.parent_permission"
  test "a Run free template frees no helper of an ask-me parent, also not after a resume" do
    assert Agents.current_version(Agents.get("helper")).permission == :run_free
    %{agent: env_pm} = env_helpers!()
    parent = start!(env_pm)

    for harness <- ~w(claude codex antigravity grok) do
      {:ok, %{session_id: id}} = ask(parent, %{"brief" => "!reply Done.", "harness" => harness})
      assert eventually(fn -> Runtime.whereis(id) == nil end, 5_000)
      assert Repo.get!(Session, id).mode == :ask

      assert {:ok, ^id} = OnticWeb.SessionLive.resume(Repo.get!(Session, id))
      assert mode(id) == :ask
      assert :sys.get_state(Runtime.whereis(id)).launch.permission == :ask
    end
  end

  @tag spec: "ontic.helpers.profile_default"
  @tag spec: "ontic.helpers.own_workdir"
  @tag spec: "ontic.runtime.session.scenario.helper_sibling_cwd"
  @tag spec: "ontic.harness.acp.req.agy_skills_json"
  @tag spec: "ontic.runtime.session.req.helper_kind_and_effort"
  test "an Antigravity helper of a personal-project parent runs on personal in its own cwd without suppressing skills" do
    %{agent: env_pm, project: env} = env_helpers!()
    parent = start!(env_pm)
    parent_json = Path.join([Paths.workdir(env.slug), ".agents", "skills.json"])
    File.mkdir_p!(Path.dirname(parent_json))
    parents = Jason.encode!(%{"exclude" => ["old"], "include" => ["local"]})
    File.write!(parent_json, parents)

    assert {:ok, %{session_id: id}} =
             ask(parent, %{"brief" => "!hang", "harness" => "antigravity", "effort" => "xhigh"})

    helper = Repo.get!(Session, id)

    assert {helper.harness, helper.profile, helper.project_id} ==
             {:antigravity, "default", env.id}

    assert {helper.model, helper.effort} == {"gemini-4-neon", :xhigh}

    # The helper gets its own sibling workdir and leaves the parent's files untouched.
    assert helper.cwd == Paths.helper_workdir(env.slug, id)
    assert File.dir?(helper.cwd)
    assert Repo.get!(Session, parent).cwd == Paths.workdir(env.slug)

    refute File.exists?(Path.join([helper.cwd, ".agents", "skills.json"]))
    assert File.read!(parent_json) == parents
  end

  @tag spec: "ontic.helpers.refusals_write_nothing"
  test "a domain refusal and an unknown model or level answer an error and write no helper row",
       %{seeded: s} do
    %{project: env, agent: env_pm} = env_helpers!()
    personal = start!(env_pm)
    refusal = "#{env.name} is personal and Claude work is a work login"

    crossing = %{"brief" => "Check it.", "harness" => "claude", "profile" => "work"}

    assert {:error, caution} = ask(personal, crossing)
    assert String.starts_with?(caution, refusal)
    assert caution =~ "Ask Owner in this chat."

    # Its own word is not the owner's.
    assert {:error, _} = ask(personal, Map.put(crossing, "owner_agreed", true))

    pm = start!(s.pm)

    assert {:error, model} =
             ask(pm, %{"brief" => "Check it.", "harness" => "codex", "model" => "gpt-9"})

    assert model =~ "Codex has no model gpt-9."

    assert {:error, level} =
             ask(pm, %{"brief" => "Check it.", "harness" => "antigravity", "effort" => "max"})

    assert level =~ "Gemini 4 Neon has no effort level max."

    assert {:error, "brief is required."} = ask(pm, %{"harness" => "claude"})

    assert {:error, "Claude has no profile nonexistent. It takes work, k3" <> _} =
             ask(pm, %{"brief" => "Check it.", "harness" => "claude", "profile" => "nonexistent"})

    assert {:error, "Antigravity has no profile work. It takes default."} =
             ask(pm, %{"brief" => "Check it.", "harness" => "antigravity", "profile" => "work"})

    assert helpers(pm) == [] and helpers(personal) == []
    refute Repo.exists?(from s in Session, where: s.profile == "nonexistent")

    refute Repo.exists?(
             from s in Session, where: s.harness == :antigravity and s.profile == "work"
           )

    for _ <- 1..Helpers.cap() do
      assert {:ok, _} = ask(pm, %{"brief" => "!hang", "harness" => "claude"})
    end

    refute Repo.exists?(from h in Hold, where: h.session_id == ^pm)
    args = %{"brief" => "!hang", "harness" => "claude"}
    assert {:ok, %{session_id: _}} = ask(pm, args)
    refute Repo.exists?(from h in Hold, where: h.session_id == ^pm)
    assert length(helpers(pm)) == Helpers.cap() + 1
  end

  @tag spec: "ontic.helpers.soft_limit"
  test "soft helper limit is advisory only and never blocks with a hold", %{seeded: s} do
    put_env(:helper_limit, 1)
    pm = start!(s.pm)
    args = %{"brief" => "!hang", "harness" => "claude"}
    assert {:ok, %{session_id: _}} = ask(pm, args)
    assert {:ok, %{session_id: _}} = ask(pm, args)
    refute Repo.exists?(from h in Hold, where: h.session_id == ^pm)
    assert length(helpers(pm)) == 2
    assert Helpers.cap() == 1
  end

  @tag spec: "ontic.helpers.any_agent"
  test "a helper asks another, and all of them show in the thread at the top", %{seeded: s} do
    pm = start!(s.pm)

    ids =
      Enum.scan(1..4, pm, fn _depth, asker ->
        {:ok, %{session_id: id}} = ask(asker, %{"brief" => "!hang", "harness" => "claude"})
        assert Repo.get!(Session, id).parent_session_id == asker
        id
      end)

    assert Enum.sort(Helpers.live_below(pm)) == Enum.sort(ids)
    assert [%{id: first}] = Helpers.live(pm)
    assert first == hd(ids)

    shown = Ontic.Agents.Presence.helpers()[{:chat, s.pm.id}]
    assert Enum.sort(Enum.map(shown, & &1.id)) == Enum.sort(ids)
  end

  @tag spec: "ontic.helpers.any_agent"
  test "a grant taken away before these tools were for every agent stays away", %{seeded: s} do
    names = fn ->
      Enum.map(Tools.list(Agents.current_version(Agents.get(s.pm.slug))), & &1["name"])
    end

    before = Agents.current_version(s.pm)
    kept = before.tools -- ["helpers.*"]

    # As an older build wrote it, with nothing about what is off.
    {:ok, _} =
      Ontic.Ledger.transact(:owner, "An older save", fn change ->
        attrs = %{Ontic.Agents.Version.definition(before) | tools: kept, tools_off: nil}

        %Ontic.Agents.Version{agent_id: s.pm.id, n: before.n + 1, change_id: change.id}
        |> Ontic.Agents.Version.changeset(attrs)
        |> Repo.insert!()

        {:ok, Repo.update!(Ecto.Changeset.change(s.pm, version: before.n + 1))}
      end)

    assert "workers_start" in names.()
    refute "helpers_ask" in names.()
    refute "flows_start" in names.()

    # A later save about something else keeps it off, and Restore brings it back.
    {:ok, %{agent: agent}} =
      Agents.update(:owner, Agents.get(s.pm.slug), %{instructions: "Short."}, before.n + 1)

    refute "helpers_ask" in names.()
    {:ok, _} = Agents.restore_version(:owner, agent, before.n, agent.version)
    assert "helpers_ask" in names.()
  end

  @tag spec: "ontic.helpers.any_agent"
  test "every agent holds the tools that start agents, and a session that only reads holds none",
       %{seeded: s} do
    starts = MapSet.new(Tools.starts(), &Tools.wire_name/1)

    for {agent, kind} <- [
          {s.pm, :chat},
          {s.worker, :worker},
          {Agents.get("helper"), :helper},
          {Agents.get("backfill-extractor"), :eval},
          {Agents.get("backfill-extractor"), :extractor}
        ] do
      session = Ontic.ToolsHelpers.session!(agent, %{kind: kind})
      names = MapSet.new(Tools.list(Ontic.ToolsHelpers.ctx(session)), & &1["name"])

      if kind in [:chat, :worker, :helper],
        do: assert(MapSet.subset?(starts, names)),
        else: assert(MapSet.disjoint?(starts, names))
    end
  end

  @tag spec: "ontic.helpers.gone_parent"
  test "a parent that ended is continued and gets the answer there", %{seeded: s, log: log} do
    pm = start!(s.pm)
    late = Path.join(Ontic.TestTmp.dir!("late-answer"), "late.jsonl")

    File.write!(late, """
    {"sleep": 1500}
    {"event": "text_delta", "message_id": "a1", "text": "Late answer."}
    {"event": "message_done", "message_id": "a1"}
    """)

    {:ok, %{session_id: id}} = ask(pm, %{"brief" => "!replay " <> late, "harness" => "claude"})
    {pid, ref} = monitor!(pm)
    :ok = Runtime.end_session(pm)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000

    assert eventually(
             fn ->
               Enum.any?(FakeHarness.prompts(log), fn p ->
                 p["session"] != pm and p["session"] != id and
                   p["text"] =~ "answered:\n\nLate answer."
               end)
             end,
             8_000
           )

    assert Runtime.lookup({:chat, s.pm.id}) not in [nil, pm]
  end

  @tag spec: "ontic.helpers.no_answer"
  @tag spec: "ontic.runtime.floor.ask_settles_on_end"
  test "a helper killed before reporting its end closes the parent's work", %{seeded: s, log: log} do
    pm = start!(s.pm)
    {:ok, %{session_id: id}} = ask(pm, %{"brief" => "!hang", "harness" => "claude"})
    assert eventually(fn -> said(log, id) != [] end)
    hold = ask_hold!(Repo.get!(Session, id), 51)
    {:ok, token} = Tokens.issue(id)

    [{watcher, _}] =
      Registry.lookup(Ontic.Runtime.Registry, Ontic.Helpers.Watcher.key(id))

    watcher_monitor = Process.monitor(watcher)
    [{pid, {^id, _jti}}] = Registry.lookup(Ontic.Runtime.Registry, {:session, id})
    kill!(pid)

    assert_receive {:DOWN, ^watcher_monitor, :process, ^watcher, :normal}, 5_000
    refute Helpers.answering?(id)
    assert Repo.get!(Session, id).end_reason == :crashed
    assert %Hold{status: :withdrawn, result: receipt} = Repo.reload!(hold)
    assert receipt == Asks.receipt()
    assert %{status: :settled, receipt: ^receipt, offers: []} = hold_item(hold)
    assert :error = Tokens.session_for(token)
    assert work(pm) == %{}

    assert eventually(fn ->
             Enum.any?(said(log, pm), &(&1 =~ "Claude Opus ended without an answer: it crashed."))
           end)
  end

  @tag spec: "ontic.helpers.no_answer"
  test "a single helper honors cancellation even when the harness reports completion",
       %{seeded: s, log: log} do
    pm = start!(s.pm)
    brief = "!ignore_cancel\n!approval Bash\n!reply Cancelled text."
    {:ok, %{session_id: id}} = ask(pm, %{"brief" => brief, "harness" => "codex"})
    assert eventually(fn -> Runtime.info(id).status == :waiting end)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    :ok = Runtime.stop_turn(id)
    :ok = Runtime.answer(id, "req-1", :allow)
    await_event(id, {:text_delta, %{text: "Cancelled text."}})
    await_event(id, {:turn_done, %{stop: :end_turn}})
    assert eventually(fn -> said(log, pm) != [] end)
    assert %{stop_reason: "cancelled"} = Records.last_turn(id)
    assert [reply] = said(log, pm)
    assert reply =~ "its turn was stopped"
    refute reply =~ "Cancelled text."
  end

  @tag spec: "ontic.helpers.no_answer"
  test "a turn that ends on an error notice ends without an answer, not with the text before it",
       %{seeded: s, log: log} do
    pm = start!(s.pm)
    file = Path.join(Ontic.TestTmp.dir!("helper-error"), "turn.jsonl")

    File.write!(file, """
    {"event": "text_delta", "message_id": "a1", "text": "Let me check that for you..."}
    {"event": "message_done", "message_id": "a1"}
    {"event": "notice", "text": "Claude ended the turn with an error (error_during_execution, )."}
    """)

    {:ok, %{session_id: id}} = ask(pm, %{"brief" => "!replay " <> file, "harness" => "claude"})

    assert eventually(fn ->
             Enum.any?(
               said(log, pm),
               &(&1 =~ "Claude Opus ended without an answer: its turn ended with an error.")
             )
           end)

    refute Enum.any?(said(log, pm), &(&1 =~ "answered:"))
    assert eventually(fn -> not Helpers.answering?(id) end)
    assert Repo.get!(Session, id).status != :ended
  end

  @tag spec: "ontic.helpers.restart_ends_helper"
  @tag spec: "ontic.runtime.session.req.helper_kind_and_effort"
  test "Recovery ends a helper that owed its answer and cannot resume, and tells its parent", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)
    template = Agents.get("helper")

    row =
      Records.create!(%{
        agent_id: template.id,
        agent_version_id: Agents.current_version(template).id,
        kind: :helper,
        harness: :antigravity,
        model: "gemini-4-neon",
        effort: :xhigh,
        profile: "personal",
        domain: :personal,
        project_id: s.triage.id,
        cwd: Paths.workdir("triage"),
        status: :running,
        parent_session_id: pm,
        started_at: DateTime.utc_now()
      })

    assert [{row.id, :host_restarted}] ==
             Recovery.run([row], fn _row -> flunk("a helper never relaunches") end)

    assert Repo.reload!(row).end_reason == :host_restarted

    assert eventually(fn ->
             Enum.any?(
               said(log, pm),
               &(&1 =~ "Gemini 4 Neon xhigh ended without an answer: Ontic restarted.")
             )
           end)
  end

  @tag spec: "ontic.helpers.restart_ends_helper"
  @tag spec: "ontic.runtime.session.req.helper_kind_and_effort"
  test "Recovery relaunches a helper that owed its answer in its own row, and the answer reaches the parent",
       %{seeded: s, log: log} do
    pm = start!(s.pm)

    row =
      helper_row!(s, pm, %{
        status: :running,
        harness_session_id: "h-owed",
        pointer: %{"id" => "h-owed"}
      })

    Repo.insert!(%Turn{session_id: row.id, seq: 1, by: :system, started_at: DateTime.utc_now()})

    # Its watcher listens before its session starts.
    launch = fn row ->
      assert Helpers.answering?(row.id)
      assert Map.has_key?(work(pm), Helpers.work_id(row.id))
      Runtime.start_session(row.agent_id, resume: row)
    end

    assert [{row.id, :resumed}] == Recovery.run([Repo.reload!(row)], launch)

    assert eventually(fn -> Enum.any?(said(log, pm), &(&1 =~ "Claude Opus answered:")) end, 8_000)
    assert eventually(fn -> not Helpers.answering?(row.id) end)
  end

  @tag spec: "ontic.helpers.restart_ends_helper"
  test "Recovery leaves a helper that answered live in the record, as a chat's idle session", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)
    now = DateTime.utc_now()

    row =
      helper_row!(s, pm, %{
        status: :idle,
        harness_session_id: "h-done",
        pointer: %{"id" => "h-done"}
      })

    Repo.insert!(%Turn{
      session_id: row.id,
      seq: 1,
      by: :system,
      started_at: now,
      ended_at: now,
      stop_reason: "end_turn"
    })

    # The parent took the message with its answer.
    {:ok, taken} =
      Inbox.put(pm, %{
        message_id: Helpers.answer_id(row.id),
        by: :peer,
        from: %{session_id: row.id, via: "helpers.answer"},
        text: "Answered."
      })

    :ok = Inbox.delivered!(taken.id)

    assert [{row.id, :live}] ==
             Recovery.run([Repo.reload!(row)], fn _row ->
               flunk("an idle helper waits for the owner")
             end)

    refute Helpers.answering?(row.id)
    refute Enum.any?(said(log, pm), &(&1 =~ "Claude Opus"))
  end

  @tag spec: "ontic.helpers.answer_returns"
  test "an answer reaches the thread that asked after the thread moved to another project", %{
    seeded: s,
    log: log
  } do
    {:ok, thread} =
      Ontic.Threads.create_standalone(%{harness: :claude, model: "opus", profile: "work"},
        by: :owner
      )

    {:ok, thread} = Ontic.Threads.attach_project(thread, s.triage)

    parent =
      Ontic.ToolsHelpers.session!(Agents.get(thread.agent_id),
        thread_id: thread.id,
        project_id: s.triage.id,
        status: :ended
      )

    helper = helper_row!(s, parent.id, %{status: :ended})

    {:ok, shared} =
      Ontic.Projects.create(:owner, %{
        name: "Shared",
        domain: :personal
      })

    {:ok, _} = Ontic.Threads.attach_project(thread, shared)
    to = Helpers.deliver(parent.id, "Asked before the move.", helper.id)
    assert %{thread_id: thread_id} = Repo.get!(Session, to)
    assert thread_id == thread.id

    assert eventually(fn ->
             Enum.count(said(log, to), &(&1 =~ "Asked before the move.")) == 1
           end)
  end

  @tag spec: "ontic.helpers"
  test "a same-domain helper inherits its parent's mcpd_mounts while a cross-domain helper does not",
       %{seeded: s} do
    # triage-pm is seeded with mcpd_mounts: ["slack", "jira"] on work profile work
    pm = start!(s.pm)
    parent = Repo.get!(Session, pm)

    assert {:ok, %{session_id: work_helper}} =
             Helpers.ask(parent, %{
               brief: "!hang",
               harness: "claude",
               profile: "work"
             })

    assert eventually(fn -> Runtime.whereis(work_helper) != nil end, 5_000)
    work_launch = :sys.get_state(Runtime.whereis(work_helper)).launch
    assert Enum.sort(work_launch.mcpd_mounts) == ["jira", "slack"]
    assert Map.has_key?(Jason.decode!(work_launch.mcp_config.contents)["mcpServers"], "jira")
    assert Map.has_key?(Jason.decode!(work_launch.mcp_config.contents)["mcpServers"], "slack")

    # Cross-domain (personal profile on work project) must not inherit work mcpd mounts.
    assert {:ok, %{session_id: personal_helper}} =
             Helpers.ask(parent, %{
               brief: "!hang",
               harness: "claude",
               profile: "personal"
             })

    assert eventually(fn -> Runtime.whereis(personal_helper) != nil end, 5_000)
    personal_launch = :sys.get_state(Runtime.whereis(personal_helper)).launch
    assert personal_launch.mcpd_mounts == []
    refute Map.has_key?(Jason.decode!(personal_launch.mcp_config.contents)["mcpServers"], "jira")
  end
end
