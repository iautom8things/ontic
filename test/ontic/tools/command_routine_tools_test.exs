defmodule Ontic.Tools.CommandRoutineToolsTest do
  # The routine tools an agent holds (ontic.command_routines.req.tools): what a
  # proposal keeps, what a read shows and what an agent may switch.
  use Ontic.DataCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers

  alias Ontic.{Agents, CommandRoutines, FoundSecrets, Ledger, Projects, Schedules, Tools}
  alias Ontic.CommandRoutines.{Exec, Routine, Run}
  alias Ontic.Holds.Hold

  @missing "No routine has that id."

  setup :clean_secrets

  setup do
    seed!()
    {pm, ctx} = pm!(:work)
    %{pm: pm, ctx: ctx}
  end

  # A project manager of a fresh project, and the context of its session.
  defp pm!(domain, attrs \\ %{}) do
    slug = "cedar-#{System.unique_integer([:positive])}"
    attrs = Map.merge(%{name: slug, slug: slug, domain: domain}, attrs)
    {:ok, project} = Projects.create(:owner, attrs)
    {:ok, pm} = Projects.Lead.ensure(:owner, project)
    {pm, ctx(session!(pm))}
  end

  defp propose(ctx, args),
    do:
      Tools.call(
        ctx,
        "routines.propose_command",
        Map.merge(%{"name" => "Nightly tests", "command" => "make test"}, args)
      )

  defp holds(ctx),
    do: Repo.all(from h in Hold, where: h.session_id == ^ctx.session.id, order_by: h.n)

  defp routine!(attrs) do
    {:ok, routine} =
      %{"name" => "Nightly tests", "script" => "make test", "cron" => "47 4 * * *"}
      |> Map.merge(attrs)
      |> CommandRoutines.create(allow_secret: true)

    routine
  end

  defp run!(routine, fields) do
    Repo.insert!(
      struct!(
        %Run{
          routine_id: routine.id,
          trigger: "scheduled",
          name: routine.name,
          script: routine.script,
          folder: routine.folder,
          time_limit_minutes: 240,
          started_at: ~U[2026-12-24 04:47:00.000000Z],
          finished_at: ~U[2026-12-24 05:20:00.000000Z],
          outcome: "ok"
        },
        fields
      )
    )
  end

  defp log!(run, text) do
    dir = Exec.dir(run.id, run.attempt)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "output.log"), text)
  end

  defp control(ctx, routine, action, args \\ %{}),
    do:
      Tools.call(
        ctx,
        "routines.control",
        Map.merge(%{"routine_id" => routine.id, "action" => action}, args)
      )

  describe "routines.propose_command" do
    @tag spec: ["ontic.command_routines.req.tools", "ontic.tools.routines"]
    test "opens a hold that keeps every field of the command and no prompt", %{pm: pm, ctx: ctx} do
      assert {:ok, answer} =
               propose(ctx, %{
                 "command" => "set -u\r\nmake test\n",
                 "cron" => " 47  4 * * * ",
                 "folder" => "~/dev/app",
                 "environment" => [
                   %{"name" => "CI", "value" => "1"},
                   %{"name" => "PATH", "value" => "$HOME/bin:$PATH"}
                 ],
                 "time_limit_minutes" => 30,
                 "retries" => 1,
                 "instruction" => "Fix it if it is ours.",
                 "reason" => "Red nights go unseen."
               })

      assert %{status: "pending", cadence: "Daily at 4:47\u00A0AM", tell: tell} = answer
      assert tell == pm.slug
      assert answer.message =~ "launchd job or a crontab line"

      assert [%Hold{kind: :routine_proposal, status: :pending, payload: payload} = hold] =
               holds(ctx)

      assert hold.id == answer.hold_id
      assert hold.project_id == pm.project_id

      assert payload == %{
               "runs" => "command",
               "name" => "Nightly tests",
               "script" => "set -u\nmake test",
               "folder" => "~/dev/app",
               "environment" => "CI=1\nPATH=$HOME/bin:$PATH",
               "cron" => "47 4 * * *",
               "cadence" => "Daily at 4:47\u00A0AM",
               "time_limit_minutes" => 30,
               "retries" => 1,
               "retry_minutes" => 5,
               "agent_id" => pm.id,
               "agent_slug" => pm.slug,
               "agent_name" => pm.name,
               "instruction" => "Fix it if it is ours.",
               "delivery" => "own_thread",
               "domain" => "work",
               "reason" => "Red nights go unseen.",
               "turn" => 1
             }

      assert CommandRoutines.list() == []
    end

    @tag spec: "ontic.command_routines.req.tools"
    test "without a cron it only runs when started, and the owner can be the one who hears", %{
      ctx: ctx
    } do
      assert {:ok, %{cadence: "Only when started", tell: "owner"}} =
               propose(ctx, %{"tell" => "owner"})

      assert [%{payload: payload}] = holds(ctx)
      assert %{"cron" => nil, "agent_id" => nil, "domain" => "work", "folder" => "~"} = payload
    end

    @tag spec: "ontic.command_routines.req.tools"
    test "a proposal that could not be saved is refused with its reason", %{ctx: ctx} do
      for {args, reason} <- [
            {%{"command" => " "}, "command is required"},
            {%{"cron" => "0 0 30 2 *"}, "cron: That schedule never comes"},
            {%{"time_limit_minutes" => 0}, "time_limit_minutes: "},
            {%{"retries" => "often"}, "retries: "},
            {%{"command" => String.duplicate("a", 70_000)}, "command: "},
            {%{"delivery" => "email"}, "delivery must be"},
            {%{"tell" => "nobody-here"}, "Name one of the chat agents in tell"},
            {%{"environment" => "CI=1"}, "environment takes a list"},
            {%{"environment" => [%{"name" => "CI", "value" => 1}]}, "environment takes a list"},
            {%{"environment" => [%{"name" => "CI", "value" => "1\nPATH=/evil"}]}, "line break"},
            {%{"environment" => [%{"name" => "A=B", "value" => "1"}]}, "not a variable's name"},
            {%{"environment" => [%{"name" => "#A", "value" => "1"}]}, "not a variable's name"},
            {%{"environment" => [%{"name" => "ONTIC_X", "value" => "1"}]}, "are taken"}
          ] do
        assert {:error, message} = propose(ctx, args)
        assert message =~ reason
      end

      assert holds(ctx) == []
    end

    @tag spec: "ontic.command_routines.req.approval"
    test "with routines_auto it starts at once, and a prompt more often than every 5 minutes waits" do
      {pm, ctx} = pm!(:work, %{autonomy: %{"routines_auto" => true}})

      assert {:ok, %{status: "active", routine_id: id, tell: tell}} =
               propose(ctx, %{"cron" => "* * * * *", "retries" => 5})

      assert tell == pm.slug
      assert holds(ctx) == []

      assert [%{id: ^id, script: "make test", cron: "* * * * *", retries: 5} = routine] =
               CommandRoutines.list()

      assert routine.proposed_by_agent_id == pm.id
      assert %DateTime{} = routine.next_run_at

      # The owner's own words place it, since no agent hears it.
      assert {:ok, %{status: "active", tell: "owner"}} = propose(ctx, %{"tell" => "owner"})

      use_secrets(impl: FoundSecrets)

      assert {:error, "This script looks like it holds a secret." <> _} =
               propose(ctx, %{"command" => "curl -H 'x: ghp_abc' example.com"})

      sweep = %{"name" => "Sweep", "prompt" => "Look at the board."}

      for {cron, status} <- [{"*/5 * * * *", "active"}, {"* * * * *", "pending"}] do
        assert {:ok, %{status: ^status}} =
                 Tools.call(ctx, "routines.propose", Map.put(sweep, "cron", cron))
      end
    end

    @tag spec: "ontic.command_routines.req.approval"
    @tag :capture_log
    test "without a verdict it waits for the owner as unscreened, also with routines_auto" do
      for autonomy <- [%{}, %{"routines_auto" => true}] do
        {_pm, ctx} = pm!(:work, %{autonomy: autonomy})
        unfinished_secrets()

        assert {:ok, %{status: "pending", hold_id: id}} = propose(ctx, %{})
        assert %{status: :pending, payload: %{"unscreened" => true}} = Ontic.Holds.get(id)
      end

      assert CommandRoutines.list() == []
    end

    @tag spec: "ontic.command_routines.req.approval"
    test "a secret in any text of it opens no hold", %{ctx: ctx} do
      use_secrets(impl: FoundSecrets)

      for args <- [
            %{"command" => "curl -H 'x: ghp_abc' example.com"},
            %{"instruction" => "Log in with ghp_abc"},
            %{"environment" => [%{"name" => "KEY", "value" => "ghp_abc"}]}
          ] do
        assert {:error, "This script looks like it holds a secret." <> _} = propose(ctx, args)
      end

      assert holds(ctx) == []
      assert {:ok, _} = propose(ctx, %{})
    end

    @tag spec: "ontic.command_routines.req.tools"
    test "its text says how to be heard, which bash runs and that the owner decides" do
      spec = Enum.find(Tools.all(), &(&1.name == "routines.propose_command"))
      command = spec.input_schema["properties"]["command"]["description"]

      assert spec.description =~ "ONTIC_RESULT"
      assert spec.description =~ "has routines_auto autonomy enabled, it starts at once"
      assert command =~ ~S(>> "${ONTIC_RESULT:-/dev/null}")
      assert command =~ "On a Mac this is bash 3.2"
      assert spec.input_schema["required"] == ["name", "command"]
    end
  end

  describe "routines.list and routines.read" do
    @tag spec: ["ontic.command_routines.req.tools", "ontic.tools.routines"]
    test "the list holds prompts and commands with their last run", %{pm: pm, ctx: ctx} do
      {:ok, prompt} =
        Schedules.create(%{
          "name" => "Sweep",
          "prompt" => "Look at the board.",
          "cron" => "0 9 * * *",
          "agent_id" => pm.id
        })

      nightly = routine!(%{"agent_id" => pm.id})
      sync = routine!(%{"name" => "Sync", "cron" => nil, "domain" => "work"})
      failed = run!(nightly, outcome: "failed", exit_code: 1, result: "3 suites failed\na, b, c")
      open = run!(sync, finished_at: nil, outcome: nil, pid: 4711)

      assert {:ok, %{routines: rows}} = Tools.call(ctx, "routines.list", %{})
      rows = Map.new(rows, &{&1.id, &1})

      assert %{kind: "prompt", tells: tells, paused: false, path: "/schedules"} = rows[prompt.id]
      assert tells == pm.slug

      assert %{
               kind: "command",
               cadence: "Daily at 4:47\u00A0AM",
               tells: ^tells,
               last: %{state: :failed, output: "3 suites failed"} = last
             } = rows[nightly.id]

      assert last.run_id == failed.id
      refute Map.has_key?(rows[nightly.id], :running_since)

      assert %{cadence: "Only when started", tells: "owner", last: %{state: :running}} =
               rows[sync.id]

      assert rows[sync.id].running_since == open.started_at
      refute Map.has_key?(rows[sync.id], :next_run_at)
    end

    @tag spec: "ontic.command_routines.req.tools"
    test "a routine reads with its script, the names of its environment and its runs", %{ctx: ctx} do
      routine =
        routine!(%{
          "domain" => "work",
          "environment" => "CI=1\n# where it posts\nHOOK=https://example.com/hook"
        })

      for n <- 1..12,
          do: run!(routine, inserted_at: DateTime.add(~U[2026-12-24 05:00:00.000000Z], n, :hour))

      assert {:ok, page} = Tools.call(ctx, "routines.read", %{"routine_id" => routine.id})
      assert page.script == "make test"
      assert page.environment_names == ["CI", "HOOK"]
      assert length(page.runs) == 10
      assert page.path == Routine.path(routine)
      refute inspect(page) =~ "example.com"
    end

    @tag spec: ["ontic.command_routines.req.tools", "ontic.tools.routines"]
    test "a run reads with its result and the end of its log", %{ctx: ctx} do
      run =
        run!(routine!(%{"domain" => "work"}),
          outcome: "failed",
          exit_code: 1,
          reason: "Exit code 1.",
          result: "3 suites failed"
        )

      log!(run, Enum.map_join(1..100, "\n", &"line #{&1}") <> "\n")

      assert {:ok, page} = Tools.call(ctx, "routines.read", %{"run_id" => run.id})

      assert %{state: :failed, exit_code: 1, output: %{result: "3 suites failed", log: log}} =
               page

      assert log =~ "line 100"
      assert log =~ "line 41"
      refute log =~ "line 40"
      assert page.log_path == Path.join(Exec.dir(run.id, 1), "output.log")

      assert {:ok, %{output: %{log: two}}} =
               Tools.call(ctx, "routines.read", %{"run_id" => run.id, "lines" => 2})

      assert String.split(two, "\n", trim: true) == ["line 99", "line 100"]

      assert {:ok, %{output: %{log: "line 7\nline 70"}}} =
               Tools.call(ctx, "routines.read", %{
                 "run_id" => run.id,
                 "pattern" => "LINE 70?$"
               })

      assert {:error, "Pass routine_id or run_id."} = Tools.call(ctx, "routines.read", %{})
    end

    @tag spec: "ontic.command_routines.req.tools"
    test "a script and a log reach an agent without their secrets, or not at all", %{ctx: ctx} do
      routine = routine!(%{"domain" => "work", "script" => "curl -H ghp_abc example.com"})
      run = run!(routine, outcome: "failed", exit_code: 1)
      log!(run, "sent ghp_abc\n")

      use_secrets(impl: FoundSecrets)
      {:ok, page} = Tools.call(ctx, "routines.read", %{"routine_id" => routine.id})
      assert page.script == "curl -H [redacted]abc example.com"
      {:ok, page} = Tools.call(ctx, "routines.read", %{"run_id" => run.id})
      assert page.output.log =~ "sent [redacted]abc"

      unfinished_secrets()
      {:ok, page} = Tools.call(ctx, "routines.read", %{"routine_id" => routine.id})
      refute Map.has_key?(page, :script)
      assert page.left_out =~ Routine.path(routine)
      {:ok, page} = Tools.call(ctx, "routines.read", %{"run_id" => run.id})
      refute Map.has_key?(page.output, :log)
      assert page.log_note == "Ontic could not check the log for secrets."
      assert page.log_path
    end

    @tag spec: ["ontic.command_routines.req.tools", "ontic.tools.routines"]
    test "an answer stays under 60,000 bytes", %{ctx: ctx} do
      line = String.duplicate("a", 99) <> "\n"
      routine = routine!(%{"domain" => "work", "script" => String.duplicate(line, 600)})
      run = run!(routine, result: String.duplicate(line, 160))
      log!(run, String.duplicate("b", 90_000) <> "\nthe end\n")

      for args <- [%{"routine_id" => routine.id}, %{"run_id" => run.id}] do
        {:ok, page} = Tools.call(ctx, "routines.read", args)
        assert byte_size(Jason.encode!(page)) < 60_000
      end
    end
  end

  describe "routines.control" do
    setup %{pm: pm}, do: %{routine: routine!(%{"agent_id" => pm.id})}

    @tag spec: "ontic.command_routines.req.tools"
    test "a run starts in the agent's name, once, and can be stopped", %{
      pm: pm,
      ctx: ctx,
      routine: routine
    } do
      assert {:ok, %{status: "started", run_id: id, message: message}} =
               control(ctx, routine, "run")

      assert message =~ "You get one message when it ends."

      assert %{trigger: "agent", asked_by_agent_id: by, asked_by_session_id: session} =
               CommandRoutines.get_run(id)

      assert {by, session} == {pm.id, ctx.session.id}

      assert {:ok, %{status: "already_running", run_id: ^id, message: message}} =
               control(ctx, routine, "run")

      assert message =~ "Nothing was started, and you get one message when it ends."

      Repo.update_all(from(r in Run, where: r.id == ^id), set: [asked_by_agent_id: nil])
      assert {:ok, %{message: message}} = control(ctx, routine, "run")
      assert message =~ "you get no message about it"

      Repo.update_all(from(r in Run, where: r.id == ^id), set: [boot_id: "b", pid: 4711])
      assert {:ok, %{status: "stopping", message: message}} = control(ctx, routine, "stop")
      assert message == "Asked it to stop. It has 30 seconds to clean up."
      assert CommandRoutines.get_run(id).stopped_by == pm.slug

      reasons = Repo.all(from c in Ledger.Change, where: c.session_id == ^ctx.session.id)

      assert Enum.map(reasons, & &1.reason) |> Enum.sort() |> Enum.uniq() ==
               [~s(Started routine "Nightly tests"), ~s(Stopped routine "Nightly tests")]
    end

    @tag spec: "ontic.command_routines.req.tools"
    test "a stop with nothing running says so", %{ctx: ctx, routine: routine} do
      assert {:ok, %{status: "not_running"}} = control(ctx, routine, "stop")
    end

    @tag spec: ["ontic.command_routines.req.tools", "ontic.tools.routines"]
    test "an agent resumes what an agent paused, never what the owner paused", %{
      pm: pm,
      ctx: ctx,
      routine: routine
    } do
      assert {:error, "Say why in note." <> _} = control(ctx, routine, "pause")

      assert {:ok, %{message: "Paused."}} =
               control(ctx, routine, "pause", %{"note" => "the backup\nis done"})

      paused = CommandRoutines.get(routine.id)
      assert %{enabled: false, pause_note: "the backup is done", next_run_at: nil} = paused
      assert paused.paused_by == pm.slug

      # A paused routine can still be started.
      assert {:ok, %{status: "started"}} = control(ctx, routine, "run")
      assert {:ok, %{status: "active"}} = control(ctx, routine, "resume")

      assert %{enabled: true, paused_by: nil, next_run_at: %DateTime{}} =
               resumed = CommandRoutines.get(routine.id)

      {:ok, _} = CommandRoutines.set_enabled(resumed, false, by: "owner")

      # Pausing it again must not make the pause the agent's own.
      assert {:ok, %{status: "paused"}} = control(ctx, routine, "pause", %{"note" => "again"})
      assert {:error, message} = control(ctx, routine, "resume")
      assert message =~ "paused this one. Ask them to resume it."
      refute CommandRoutines.get(routine.id).enabled
    end

    @tag spec: "ontic.command_routines.req.tools"
    test "a routine without a time has nothing to pause", %{ctx: ctx} do
      routine = routine!(%{"cron" => nil, "domain" => "work"})

      assert {:ok, %{message: "It has no schedule, so there is nothing to pause."}} =
               control(ctx, routine, "pause", %{"note" => "why"})

      assert {:error, "action is run, stop, pause or resume."} = control(ctx, routine, "delete")
    end

    @tag spec: "ontic.command_routines.req.tools"
    test "a prompt routine has no controls here", %{pm: pm, ctx: ctx} do
      {:ok, prompt} =
        Schedules.create(%{
          "name" => "Sweep",
          "prompt" => "Look at the board.",
          "cron" => "0 9 * * *",
          "agent_id" => pm.id
        })

      assert {:error, "\"Sweep\" sends a prompt." <> _} = control(ctx, prompt, "run")
    end
  end

  @tag spec: "ontic.command_routines.req.domain"
  test "a work session sees and touches no personal routine, and proposes none", %{ctx: ctx} do
    {_personal_pm, personal} = pm!(:personal)
    hidden = routine!(%{"agent_id" => personal.agent.id})
    run = run!(hidden, result: "a personal line")

    draft = run!(%{hidden | id: nil}, result: "a personal line")

    assert {:ok, %{routines: rows}} = Tools.call(ctx, "routines.list", %{})
    refute hidden.id in Enum.map(rows, & &1.id)

    for id <- [hidden.id, Ecto.UUID.generate(), "nonsense"] do
      assert {:error, @missing} = Tools.call(ctx, "routines.read", %{"routine_id" => id})

      for action <- ~w(run stop pause resume),
          do: assert({:error, @missing} = control(ctx, %{id: id}, action))
    end

    for id <- [run.id, draft.id, Ecto.UUID.generate()] do
      assert {:error, "No routine has a run with that id."} =
               Tools.call(ctx, "routines.read", %{"run_id" => id})
    end

    assert {:error, refusal} = propose(ctx, %{"tell" => personal.agent.slug})
    assert refusal =~ "personal domain"
    assert holds(ctx) == []

    # A personal session sees both.
    work = routine!(%{"agent_id" => ctx.agent.id})
    assert {:ok, %{routines: rows}} = Tools.call(personal, "routines.list", %{})
    ids = Enum.map(rows, & &1.id)
    assert hidden.id in ids and work.id in ids
    assert {:ok, _} = Tools.call(personal, "routines.read", %{"run_id" => run.id})
  end

  @tag spec: "ontic.command_routines.req.tools"
  test "PMs and the Operator hold all of them" do
    names = fn slug ->
      for %{name: "routines." <> _ = name} <-
            slug |> Agents.get() |> Agents.current_version() |> Tools.granted(),
          do: name
    end

    assert names.("operator") == names.("triage-pm")

    assert names.("project-manager") ==
             ~w(routines.propose routines.propose_command routines.list routines.read routines.control)

    assert Ontic.Evals.ToolSet.reads() |> Enum.filter(&String.starts_with?(&1, "routines.")) == []
  end
end
