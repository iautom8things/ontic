defmodule Ontic.CommandRoutines.TellingFlowTest do
  # From the end of a run to the agent's chat, through the engine, the log on disk,
  # the job and the inbox (ontic.command_routines).
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{CommandRoutines, Domains, FakeHarness, Ontology, Repo, Runtime, ToolsHelpers}
  alias Ontic.CommandRoutines.{Exec, Routine, Run, Runs}
  alias Ontic.Runtime.Inbox

  setup do
    put_env(Ontic.Watches, ready: true)
    dir = Ontic.TestTmp.dir!("telling-flow")
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))
    :ok
  end

  defp routine!(fields) do
    struct!(
      %Routine{name: "Nightly tests", script: "make test", domain: :work, delivery: :main_chat},
      fields
    )
    |> Repo.insert!()
  end

  defp running!(routine, fields) do
    struct!(
      %Run{
        routine_id: routine.id,
        trigger: "scheduled",
        name: routine.name,
        script: routine.script,
        folder: "~",
        time_limit_minutes: 240,
        started_at: DateTime.add(DateTime.utc_now(), -60)
      },
      fields
    )
    |> Repo.insert!()
  end

  defp settle!(run, fields, result) do
    ending = %{exit_code: 0, reason: nil, finished_at: DateTime.utc_now(), retry?: true}

    assert {:ended, run} =
             Runs.settle(run, Map.merge(ending, fields), %{result: result, last_line: nil})

    run
  end

  defp deliver!, do: assert(%{success: 1} = Oban.drain_queue(queue: :delivery))

  defp worker!(s, project, profile) do
    id =
      start!(s.worker,
        kind: :worker,
        ticket_ref: "telling-#{System.unique_integer([:positive])}",
        project: project,
        worktree: Ontic.TestTmp.dir!("telling-turn"),
        harness: :claude,
        profile: profile,
        model: "sonnet"
      )

    say!(id, "busy", "!hang")
    await_status(id, :running)
    id
  end

  # A run the busy worker `id` started. Its message waits for the worker's next turn.
  defp queued!(s, id, domain) do
    asked = [trigger: "agent", asked_by_agent_id: s.worker.id, asked_by_session_id: id]
    run = routine!(domain: domain) |> running!(asked) |> settle!(%{outcome: "ok"}, "Done")
    deliver!()
    assert %{tell: "sent"} = Repo.reload!(run)
    run
  end

  @tag spec: "ontic.command_routines.req.saved_first"
  @tag spec: "ontic.command_routines.req.data"
  test "a failure is saved, then sent with its text and the end of its log, screened", %{
    seeded: s
  } do
    pm = ToolsHelpers.session!(s.pm)
    run = running!(routine!(agent_id: s.pm.id), [])
    dir = Exec.dir(run.id, 1)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "output.log"), "step 1\n  using ghp_ to log in\nstep 3\n")

    ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)

    run =
      settle!(run, %{outcome: "failed", exit_code: 1, reason: "Exit code 1."}, "3 suites failed")

    assert %{tell: "pending", tell_kind: "result"} = run
    assert Inbox.waiting(pm.id) == []

    deliver!()
    assert [%{text: text}] = Inbox.waiting(pm.id)
    assert text =~ "\n~~~~\n3 suites failed\n~~~~\n"
    assert text =~ "\n~~~~\nstep 1\n  using [redacted] to log in\nstep 3\n~~~~\n"
    assert %{tell: "sent", outcome: "failed"} = Repo.reload!(run)
  end

  @tag spec: "ontic.command_routines.req.saved_first"
  test "a message the inbox skips lands on Home, and Send again arrives under a new id", %{
    seeded: s,
    log: log
  } do
    id = worker!(s, s.triage, "work")
    run = queued!(s, id, :work)

    {:ok, %{fact: fact}} =
      Ontology.capture_agreement(
        :owner,
        s.triage,
        Ecto.UUID.generate(),
        "deny model claude/sonnet",
        %{}
      )

    :ok = Runtime.stop_turn(id)
    assert eventually(fn -> Repo.reload!(run).tell == "failed" end)

    assert %{outcome: "ok", result: "Done", tell_error: error} = Repo.reload!(run)
    assert error == "A rule of its project does not let it read this."

    assert {:ok, _} = Ontology.revise_agreement(:owner, fact, :retire)
    assert {:ok, %{tell: "pending"}} = CommandRoutines.send_again(run.id)
    deliver!()

    sent = fn ->
      for %{"id" => "cmd-" <> _ = message_id} <- FakeHarness.prompts(log), do: message_id
    end

    assert eventually(fn -> sent.() != [] end)
    assert [message_id] = sent.()
    assert Run.from_message_id(message_id) == run.id
    refute message_id == Run.message_id(run)
    assert %{tell: "sent"} = Repo.reload!(run)
  end

  @tag fake_opts: [extra_profiles: ["telling-remap"]]
  @tag spec: "ontic.command_routines.req.domain"
  test "a personal result that waits is not read by a profile that turned to work", %{
    seeded: s,
    log: log
  } do
    name = "telling-remap"
    {:ok, project} = Ontic.Projects.create(:owner, %{name: name, domain: :personal})
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, name}, :personal)
    id = worker!(s, project, name)
    run = queued!(s, id, :personal)

    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, name}, :work)
    :ok = Runtime.stop_turn(id)
    assert eventually(fn -> Repo.reload!(run).tell == "failed" end)

    assert %{result: "Done", tell_error: "Its profile may not read what is personal."} =
             Repo.reload!(run)

    refute Run.message_id(run) in Enum.map(FakeHarness.prompts(log), & &1["id"])
  end
end
