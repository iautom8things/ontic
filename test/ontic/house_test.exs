defmodule Ontic.HouseTest do
  # Ontic's own model on a stub runner: which messages count, what a turn
  # queues, whose titles and descriptions it may rewrite, the daily cap,
  # Suggest a name with its Undo, and what a personal-to-work switch
  # clears. Every thread and project is new to this test.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Ontic.{Agents, ClaudeTranscript, House, Projects, Repo, Threads}
  alias Ontic.House.Run
  alias Ontic.Jobs.House, as: HouseJob
  alias Ontic.Sessions.Session

  setup do
    Ontic.TestEnv.put(Ontic.House, enabled: true, runner: runner(%{}))
    :ok
  end

  # A runner that answers `answer` as JSON and tells the test it ran.
  defp runner(answer, error \\ nil) do
    test = self()

    fn pick, _system, prompt ->
      send(test, {:ran, pick, prompt})
      if error, do: {:error, error}, else: {:ok, %{text: Jason.encode!(answer), usage: %{}}}
    end
  end

  defp thread!(attrs \\ %{}) do
    {:ok, thread} =
      Threads.create_standalone(%{profile: "personal", harness: :claude}, by: :owner)

    thread
    |> Ecto.Changeset.change(attrs)
    |> Repo.update!()
  end

  # A live chat session of `thread` whose Claude transcript holds `prompts`.
  defp session!(thread, prompts) do
    records =
      prompts
      |> Enum.with_index()
      |> Enum.flat_map(fn {text, i} ->
        at = "2026-12-11T10:0#{i}:00Z"
        [ClaudeTranscript.prompt(text, at), ClaudeTranscript.said("m#{i}", "Sure.", at)]
      end)

    {id, pointer} = ClaudeTranscript.write!(records, "house")
    version = Agents.current_version(Agents.get(thread.agent_id))

    Repo.insert!(%Session{
      agent_id: thread.agent_id,
      agent_version_id: version.id,
      thread_id: thread.id,
      kind: :chat,
      harness: :claude,
      model: "opus",
      profile: thread.profile,
      domain: :personal,
      status: :idle,
      started_at: DateTime.utc_now(),
      harness_session_id: id,
      pointer: pointer
    })
  end

  describe "substantive?/2" do
    @tag spec: "ontic.house.req.substantive"
    test "greetings and filler never count, a real ask or an attached file does" do
      for text <- ["hi", "hey", "thanks", "ok", "test", "hey there, thanks so much!", "", nil],
          do: refute(House.substantive?(text), inspect(text))

      assert House.substantive?("Plan the Lisbon trip in March with the kids")
      assert House.substantive?("hi", attachments: [%{name: "notes.pdf"}])
      refute House.substantive?("fix the bug now")

      thread = thread!()
      assert {:ok, %{title: "hi"} = greeted} = Threads.name_from_message(thread, "hi")

      assert {:ok, %{title: "Plan the Lisbon trip in March", title_source: :first_message}} =
               Threads.name_from_message(greeted, "Plan the Lisbon trip in March")
    end
  end

  describe "the first message's name" do
    @tag spec: "ontic.house.req.first_name"
    test "a project's thread takes it as the message is sent, and the lists hear of it" do
      project = Ontic.ToolsHelpers.seed!().triage
      {:ok, thread} = Threads.create(project, %{}, by: :owner)
      session = session!(thread, [])
      Phoenix.PubSub.subscribe(Ontic.PubSub, Agents.Presence.topic())
      id = thread.id

      :ok = Threads.name_from_session(session.id, "Fix the tide table\nIt is an hour off.")
      assert_receive {:thread_changed, {:thread, ^id}}
      assert %{title: "Fix the tide table", title_source: :first_message} = Repo.reload!(thread)

      :ok = Threads.name_from_session(session.id, "Now look at the harbor lights as well")
      assert Repo.reload!(thread).title == "Fix the tide table"
    end

    @tag spec: "ontic.house.req.first_name"
    test "a leading command stays out of it, and a path is no command" do
      for {text, name} <- [
            {"/implement Fix the duplicate invoices", "Fix the duplicate invoices"},
            {"/dev:implement\n\nMove the harbor lights.\nThen report.",
             "Move the harbor lights."},
            {"$review the tide table", "the tide table"},
            {"/code-review", "Code review"},
            {"/dev:ship_it  ", "Ship it"},
            {"/srv/tides is full", "/srv/tides is full"},
            {"$HOME is wrong in the script", "$HOME is wrong in the script"}
          ] do
        assert {:ok, %{title: ^name}} = Threads.name_from_message(thread!(), text)
      end
    end

    @tag spec: "ontic.house.req.first_name"
    test "an older thread takes it at boot, from the start of a long transcript" do
      opener =
        "<ontic-context>\n\n# harbor\nKind: unit.\n</ontic-context>\n\nMove the harbor lights.\nThen report."

      filler = String.duplicate("word ", 8_000)
      thread = thread!()
      session!(thread, [opener] ++ List.duplicate(filler, 9))
      mine = thread!(%{title: "Mine", title_source: :manual})
      blank = thread!()
      woken = thread!()

      session!(woken, [
        "[Ontic: Watch · harbor, sent on watch. Not from the owner.]\n\nThe tide gauge went quiet.",
        "Look at the tide gauge"
      ])

      :ok = Threads.Names.run()

      assert Repo.reload!(woken).title == "Look at the tide gauge"

      assert %{title: "Move the harbor lights.", title_source: :first_message} =
               Repo.reload!(thread)

      assert Repo.reload!(mine).title == "Mine"
      assert Repo.reload!(blank).title == nil
    end
  end

  describe "message_sent/3" do
    @tag spec: "ontic.house.req.jobs"
    @tag spec: "ontic.house.scn.greeting_then_ask"
    test "hi and thanks queue nothing; a message that says something queues naming once" do
      thread = thread!()
      session = session!(thread, [])

      :ok = House.message_sent(session.id, "hi")
      :ok = House.message_sent(session.id, "thanks")
      refute_enqueued(worker: HouseJob)

      :ok = House.message_sent(session.id, "Plan the Lisbon trip in March with the kids")
      assert_enqueued(worker: HouseJob, args: %{task: "name_thread", id: thread.id})
      refute_enqueued(worker: HouseJob, args: %{task: "describe_thread"})

      :ok = House.message_sent(session.id, "Find flights under 600 euros for four people")
      assert [_one] = all_enqueued(worker: HouseJob, args: %{task: "name_thread"})
      assert_enqueued(worker: HouseJob, args: %{task: "describe_thread", id: thread.id})
      assert Repo.reload!(thread).substantive_turns == 2
    end

    @tag spec: "ontic.house.req.jobs"
    test "after a description, describing waits 8 more messages" do
      Ontic.TestEnv.put(Ontic.House, enabled: true, runner: runner(%{description: "A trip."}))
      thread = thread!(%{title: "Mine", title_source: :manual, substantive_turns: 1})
      session = session!(thread, ["Plan the Lisbon trip in March with the kids"])
      ask = "Find flights under 600 euros for four people"

      :ok = House.message_sent(session.id, ask)
      assert_enqueued(worker: HouseJob, args: %{task: "describe_thread", id: thread.id})
      assert :ok = perform_job(HouseJob, %{task: "describe_thread", id: thread.id})
      assert %{described_turn: 2, description: "A trip."} = Repo.reload!(thread)
      Repo.delete_all(Oban.Job)

      for _turn <- 3..9, do: :ok = House.message_sent(session.id, ask)
      refute_enqueued(worker: HouseJob, args: %{task: "describe_thread"})

      :ok = House.message_sent(session.id, ask)
      assert [_one] = all_enqueued(worker: HouseJob, args: %{task: "describe_thread"})
    end
  end

  describe "the jobs" do
    @tag spec: "ontic.house.req.jobs"
    test "naming writes Ontic's title and description from the thread's own prose" do
      Ontic.TestEnv.put(Ontic.House,
        enabled: true,
        runner: runner(%{title: "Lisbon trip in March", description: "Planning a family trip."})
      )

      thread = thread!(%{substantive_turns: 1})
      session!(thread, ["Plan the Lisbon trip in March with the kids"])

      assert :ok = perform_job(HouseJob, %{task: "name_thread", id: thread.id})
      assert_received {:ran, %{model: "haiku", profile: "personal"}, prompt}
      assert prompt =~ "Owner: Plan the Lisbon trip"

      thread = Repo.reload!(thread)
      assert {thread.title, thread.title_source} == {"Lisbon trip in March", :ontic}

      assert {thread.description, thread.description_source} ==
               {"Planning a family trip.", :ontic}

      assert [%Run{task: "name_thread", error: nil}] = runs(thread.id)
    end

    @tag spec: "ontic.house.req.jobs"
    test "a first message is enough for a title, however much stands before and after it" do
      Ontic.TestEnv.put(Ontic.House, enabled: true, runner: runner(%{title: "Lisbon in March"}))
      ask = "Plan the Lisbon trip in March with the kids"
      facts = for n <- 1..240, do: "- Fact #{n}: " <> String.duplicate("harbor ", 12)
      at = "2026-12-11T10:00:00Z"

      calls =
        for n <- 1..10,
            record <- [
              ClaudeTranscript.thinks_and_calls("m#{n}", "Look.", "c#{n}", "Bash", %{}, at),
              ClaudeTranscript.result("c#{n}", String.duplicate("tide ", 400), at)
            ],
            do: record

      prompt = Ontic.Context.wrap([["# harbor" | facts]]) <> "\n\n" <> ask

      {id, pointer} =
        ClaudeTranscript.write!([ClaudeTranscript.prompt(prompt, at) | calls], "house")

      thread = thread!()
      session = session!(thread, [])
      Repo.update!(Ecto.Changeset.change(session, harness_session_id: id, pointer: pointer))

      :ok = Threads.name_from_session(session.id, ask)
      :ok = House.message_sent(session.id, ask)
      [job] = all_enqueued(worker: HouseJob, args: %{task: "name_thread"})
      refute inspect(job.args) =~ "Lisbon"

      assert :ok = perform_job(HouseJob, job.args)
      assert_received {:ran, _pick, "Owner: " <> ^ask}
      assert %{title: "Lisbon in March", title_source: :ontic} = Repo.reload!(thread)
    end

    @tag spec: ["ontic.house.req.jobs", "ontic.house.req.daily_cap"]
    test "a name that waited for midnight still comes, and the log says why it waited" do
      ask = "Plan the Lisbon trip in March with the kids"
      thread = thread!()
      session = session!(thread, [])
      :ok = House.message_sent(session.id, ask)
      [job] = all_enqueued(worker: HouseJob, args: %{task: "name_thread"})
      Repo.insert!(%Run{task: "name_thread", harness: :claude, model: "haiku", profile: "p"})
      Ontic.TestEnv.put(Ontic.House, enabled: true, daily_cap: 1)
      Logger.put_module_level(House, :info)
      on_exit(fn -> Logger.delete_module_level(House) end)

      log = capture_log(fn -> assert {:snooze, _} = perform_job(HouseJob, job.args) end)
      assert log =~ "name_thread of #{thread.id}: today's runs reached the limit"
      refute log =~ "Lisbon"

      for _turn <- 2..5, do: :ok = House.message_sent(session.id, ask)
      Ontic.TestEnv.put(Ontic.House, enabled: true, runner: runner(%{title: "Lisbon in March"}))
      assert :ok = perform_job(HouseJob, job.args)
      assert Repo.reload!(thread).title == "Lisbon in March"
    end

    @tag spec: "ontic.house.req.sources"
    test "a title the owner gives while the model thinks stays" do
      thread = thread!()
      session = session!(thread, [])
      :ok = House.message_sent(session.id, "Plan the Lisbon trip in March with the kids")
      [job] = all_enqueued(worker: HouseJob, args: %{task: "name_thread"})

      rename = fn _pick, _system, _prompt ->
        {:ok, _} = Threads.update(Repo.reload!(thread), %{title: "Mine"}, by: :owner)
        {:ok, %{text: ~s({"title": "Other"}), usage: %{}}}
      end

      Ontic.TestEnv.put(Ontic.House, enabled: true, runner: rename)
      assert :ok = perform_job(HouseJob, job.args)
      assert %{title: "Mine", title_source: :manual} = Repo.reload!(thread)
    end

    @tag spec: "ontic.house.req.jobs"
    test "a tool's output never reaches the model, however many lines it runs to" do
      Ontic.TestEnv.put(Ontic.House, enabled: true, runner: runner(%{title: "Lisbon in March"}))
      thread = thread!(%{substantive_turns: 1})
      at = "2026-12-11T10:00:00Z"

      records = [
        ClaudeTranscript.prompt("Plan the Lisbon trip in March with the kids", at),
        ClaudeTranscript.thinks_and_calls("m0", "Look.", "c0", "Bash", %{}, at),
        ClaudeTranscript.result("c0", "exit 0\nsecret line two\nsecret line three", at),
        ClaudeTranscript.said("m1", "Flights are cheapest midweek.", at)
      ]

      {id, pointer} = ClaudeTranscript.write!(records, "house")
      session = session!(thread, [])
      Repo.update!(Ecto.Changeset.change(session, harness_session_id: id, pointer: pointer))

      assert {:ok, _} = House.name_thread(Repo.reload!(thread))
      assert_received {:ran, _pick, prompt}
      assert prompt =~ "Owner: Plan the Lisbon trip"
      assert prompt =~ "Agent: Flights are cheapest midweek."
      refute prompt =~ "secret line"
      refute prompt =~ "exit 0"
    end

    @tag spec: "ontic.house.req.prose"
    test "what Ontic put into the conversation never reaches the model" do
      Ontic.TestEnv.put(Ontic.House, enabled: true, runner: runner(%{title: "Harbor lights"}))
      sender = Ecto.UUID.generate()
      watch = "[Ontic: Watch · harbor, sent on watch. Not from the owner.]\n\n"

      context =
        Ontic.Context.wrap([
          ["# harbor", "Kind: unit."],
          ["## Decisions, last 30 days", "- The vendor agreement is signed."]
        ])

      thread = thread!(%{substantive_turns: 1})

      session!(thread, [
        context <> "\n\nMove the harbor lights",
        "[Ontic: recovery]\n\nOntic restarted during your last turn.",
        watch <> "The tide gauge went quiet.",
        "[Ontic: command routine \"tides\". Not from the owner.]\n\nHigh water at noon.",
        "[Ontic: Pilot, session #{sender}, sent this with messages.send. Not from the owner.]\n\nThe pier is closed.",
        "[Ontic: the owner's routine \"Morning\", sent on schedule.]\n\nCheck the lamps."
      ])

      for name_or_describe <- [&House.name_thread/1, &House.describe_thread/1] do
        name_or_describe.(Repo.reload!(thread))
        assert_received {:ran, _pick, prompt}

        assert String.split(prompt, "\n\n") -- List.duplicate("Agent: Sure.", 6) == [
                 "Owner: Move the harbor lights",
                 "Agent: The pier is closed.",
                 "Owner: Check the lamps."
               ]
      end
    end

    @tag spec: "ontic.house.req.prose"
    test "a block cut off before its end, or a thread only Ontic wrote in, names nothing" do
      Ontic.TestEnv.put(Ontic.House, enabled: true, runner: runner(%{title: "Wrong"}))
      cut = "<ontic-context>\n\n# harbor\n\n## Decisions, last 30 days\n- The vendor agr"

      for text <- [cut, "[Ontic: recovery]\n\nOntic restarted during your last turn."] do
        thread = thread!(%{substantive_turns: 1})
        session = session!(thread, [])
        records = [ClaudeTranscript.prompt(text, "2026-12-11T10:00:00Z")]
        {id, pointer} = ClaudeTranscript.write!(records, "house")
        Repo.update!(Ecto.Changeset.change(session, harness_session_id: id, pointer: pointer))

        assert :skip = House.name_thread(Repo.reload!(thread))
      end

      refute_received {:ran, _pick, _prompt}
    end

    @tag spec: "ontic.house.req.sources"
    test "a title or description the owner or an agent wrote is never touched" do
      Ontic.TestEnv.put(Ontic.House,
        enabled: true,
        runner: runner(%{title: "Other", description: "Other."})
      )

      for source <- [:manual, :agent] do
        thread =
          thread!(%{
            title: "Kept",
            title_source: source,
            description: "Kept too.",
            description_source: source,
            substantive_turns: 1
          })

        session!(thread, ["Plan the Lisbon trip in March with the kids"])

        assert :ok = perform_job(HouseJob, %{task: "name_thread", id: thread.id})
        assert :ok = perform_job(HouseJob, %{task: "describe_thread", id: thread.id})
        assert %{title: "Kept", description: "Kept too."} = Repo.reload!(thread)
      end

      refute_received {:ran, _pick, _prompt}

      {:ok, project} =
        Projects.create(:owner, %{
          name: "House #{System.unique_integer([:positive])}",
          domain: :personal,
          description: "Owner's words."
        })

      assert project.description_source == :manual
      assert :ok = perform_job(HouseJob, %{task: "describe_project", id: project.id})
      assert Repo.reload!(project).description == "Owner's words."
    end

    @tag spec: "ontic.house.req.daily_cap"
    test "once today's runs reach the cap a job snoozes until midnight" do
      Ontic.TestEnv.put(Ontic.House, enabled: true, daily_cap: 1, runner: runner(%{}))
      thread = thread!()

      Repo.insert!(%Run{task: "name_thread", harness: :claude, model: "haiku", profile: "p"})

      before_run = House.until_midnight()

      assert {:snooze, seconds} =
               HouseJob.perform(%Oban.Job{args: %{"task" => "name_thread", "id" => thread.id}})

      assert seconds in House.until_midnight()..before_run
      refute_received {:ran, _pick, _prompt}
    end
  end

  describe "the README in a project's description" do
    @describetag :tmp_dir
    @describetag spec: "ontic.house.req.jobs"

    # The prompt the model gets for a project that works in `dir`.
    defp described(dir) do
      Ontic.TestEnv.put(Ontic.House,
        enabled: true,
        runner: runner(%{description: "Predicts tides."})
      )

      {:ok, project} =
        Projects.create(:owner, %{
          name: "Tides #{System.unique_integer([:positive])}",
          domain: :personal,
          workdir: dir
        })

      assert {:ok, %{description: "Predicts tides."}} = House.describe_project(project)
      assert_received {:ran, _pick, prompt}
      assert prompt =~ "Project: #{project.name}"
      prompt
    end

    test "a regular file is read", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "README.md"), "Tide tables for small harbors.")
      assert described(dir) =~ "README:\nTide tables for small harbors."
    end

    test "a symlink is not followed, out of the folder or within it", %{tmp_dir: tmp} do
      dir = Path.join(tmp, "project")
      File.mkdir_p!(dir)
      link = Path.join(dir, "README.md")

      for target <- [Path.join(tmp, "outside.md"), Path.join(dir, "inside.md")] do
        File.write!(target, "Words behind the link.")
        File.ln_s!(target, link)
        refute described(dir) =~ "README:"
        File.rm!(link)
      end
    end

    test "only the start of a large file is read, and less is sent", %{tmp_dir: dir} do
      Ontic.SecretsProbe.use!()
      # Two bytes a letter after the first, so the read ends inside a letter.
      File.write!(Path.join(dir, "README.md"), "a" <> String.duplicate("é", 500_000))

      assert [_, sent] = String.split(described(dir), "README:\n")
      assert String.length(sent) == 1_500

      assert_received {:scanned, "aé" <> _ = scanned, _in_transaction?}
      assert byte_size(scanned) == 8_191
    end

    test "a secret in it, or a screen with no verdict, leaves it out", %{tmp_dir: dir} do
      # The secret stands past the part that would be sent.
      File.write!(
        Path.join(dir, "README.md"),
        "Tide tables. " <> String.duplicate("word ", 400) <> "ghp_madeup"
      )

      Ontic.ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)
      refute described(dir) =~ "README:"

      Ontic.SecretsProbe.use!(fn text ->
        if text =~ "Tide tables", do: {:error, "No scanner to run."}, else: :clean
      end)

      refute described(dir) =~ "README:"
    end
  end

  describe "Suggest a name" do
    @tag spec: "ontic.house.req.suggest_name"
    test "renames over the owner's title, and Undo puts theirs back" do
      Ontic.TestEnv.put(Ontic.House, enabled: false, runner: runner(%{title: "Lisbon in March"}))
      thread = thread!(%{title: "Mine", title_source: :manual})
      session!(thread, ["Plan the Lisbon trip in March with the kids"])

      assert {:ok, named} = House.name_thread(thread, force: true)
      assert {named.title, named.title_source} == {"Lisbon in March", :ontic}

      assert {:ok, back} = Threads.restore_title(named, thread.title, "manual")
      assert {back.title, back.title_source} == {"Mine", :manual}
    end

    @tag spec: ["ontic.house.req.suggest_name", "ontic.house.req.daily_cap"]
    test "names a thread after the daily cap, and never counts toward it" do
      Ontic.TestEnv.put(Ontic.House, daily_cap: 1, runner: runner(%{title: "Lisbon in March"}))
      thread = thread!()
      session!(thread, ["Plan the Lisbon trip in March with the kids"])

      assert {:ok, _} = House.name_thread(thread, force: true)
      assert House.runs_today() == 0

      Repo.insert!(%Run{task: "name_thread", harness: :claude, model: "haiku", profile: "p"})
      assert {:ok, %{title: "Lisbon in March"}} = House.name_thread(thread, force: true)
      assert House.runs_today() == 1
    end
  end

  defp runs(subject_id),
    do: Repo.all(from r in Run, where: r.subject_id == ^subject_id)

  @tag spec: "ontic.house.req.domain_guard"
  test "Auto skips the disabled default and pinned tasks cannot run" do
    Ontic.TestEnv.put(Ontic.Domains, defaults: %{personal: {:claude, "opus", "trial"}})
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, check_installed: false)
    pair = {:claude, "trial"}
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, pair, :personal)
    assert %{profile: "trial"} = House.pick(:personal)
    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, pair, true)
    refute match?(%{profile: "trial"}, House.pick(:personal))
  end

  @tag spec: "ontic.house.req.daily_cap"
  test "House.reconcile_interrupted excludes stale unfinished runs from runs_today and requeues executing jobs" do
    # Noon, so that a minute earlier is the same day whenever this runs.
    now = ~U[2026-12-11 12:00:00.000000Z]
    before = DateTime.add(now, -60)

    Repo.insert!(%Run{
      task: "name_thread",
      harness: :claude,
      model: "haiku",
      profile: "p",
      error: "The run did not finish.",
      inserted_at: DateTime.add(before, -30)
    })

    job =
      Repo.insert!(%Oban.Job{
        worker: inspect(HouseJob),
        queue: "house",
        state: "executing",
        args: %{"task" => "sweep"},
        attempt: 1,
        max_attempts: 1,
        attempted_at: DateTime.add(before, -30),
        scheduled_at: before
      })

    assert House.runs_today(now) == 1

    assert %{requeued_jobs: [requeued_id], reconciled_runs: 1} =
             House.reconcile_interrupted(before: before, now: now)

    assert requeued_id == job.id
    assert House.runs_today(now) == 0
    assert %{state: "available", attempt: 0} = Repo.reload!(job)
  end
end
