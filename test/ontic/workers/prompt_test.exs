Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.PromptTest do
  # Workers on an ad-hoc brief (ontic.workers.prompt_workers): a listed repo
  # with no bw board, the brief's file under the state root, the domain
  # rule and the caller's domain, on the fake harness and the fake git.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :workers

  import Ontic.WorkersHelpers

  alias Ontic.{FakeHarness, Messages, Paths, Repo, Runtime, Workers}
  alias Ontic.Repos.Catalog
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context
  alias Ontic.Workers.Worker

  defmodule FakeSecrets do
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(text, _opts) do
      case :binary.matches(text, "SCREEN-ME") do
        [] ->
          :clean

        found ->
          findings =
            for {at, length} <- found,
                do: %{
                  kind: "fake",
                  start: String.length(binary_part(text, 0, at)),
                  length: length
                }

          {:found, findings}
      end
    end
  end

  setup %{seeded: s} do
    owner = self()
    on_exit(fn -> Catalog.reset_owner!(owner) end)

    t = boards!(%{"triage" => [project: "triage"]})
    %{session: pm, bearer: bearer} = caller!(s.pm)
    {:ok, t: t, pm: pm, bearer: bearer}
  end

  # A checkout with no beadwork branch, listed in the repo catalog.
  defp repo!(t, name, domain) do
    path = Path.join(t.root, name)
    File.mkdir_p!(Path.join(path, ".git"))

    :ok =
      Catalog.put_for_test(%{
        repo_key: "octocat/#{name}",
        remote_owner: "octocat",
        basename: name,
        display_name: name,
        path: path,
        alternate_paths: [],
        domain: domain,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    path
  end

  @tag spec: "ontic.workers.prompt_workers"
  test "work callers can start and see briefs on their own shared project only", %{t: t} do
    %{project: own, agent: agent} = env_pm!()

    {:ok, own} =
      Ontic.Projects.update(:owner, own, %{
        workdir: repo!(t, "shared", :personal)
      })

    {:ok, other} =
      Ontic.Projects.create(:owner, %{
        name: "Books",
        domain: :personal,
        workdir: repo!(t, "books", :personal)
      })

    {:ok, %{ticket: hidden}} =
      Workers.start_brief(Workers.owner(other), "Review accounts.", profile: "work")

    session = Ontic.ToolsHelpers.session!(agent, profile: "work", domain: :work)
    args = %{"prompt" => "Review tooling.", "profile" => "work"}

    assert {:error, _} =
             Ontic.Tools.Workers.call(
               "workers.start",
               Map.put(args, "project", other.slug),
               Context.for_session(session)
             )

    assert {:ok, %{ticket: visible}} =
             Ontic.Tools.Workers.call(
               "workers.start",
               Map.put(args, "project", own.slug),
               Context.for_session(session)
             )

    assert worker!(visible).project_id == own.id
    assert worker!(hidden).project_id == other.id

    assert {:ok, %{workers: [%{ticket: ^visible}]}} =
             Ontic.Tools.Workers.call("workers.status", %{}, Context.for_session(session))
  end

  @tag spec: "ontic.workers.prompt_workers"
  @tag spec: "ontic.helpers.any_agent"
  test "a helper starts a worker, which counts in the thread that asked the helper", %{
    t: t,
    seeded: s,
    pm: pm
  } do
    repo!(t, "api", :work)

    helper =
      Ontic.ToolsHelpers.session!(Ontic.Agents.get("helper"), %{
        kind: :helper,
        parent_session_id: pm.id,
        project_id: s.triage.id,
        profile: "work",
        domain: :work
      })

    args = %{"prompt" => "!hang", "repo" => "octocat/api"}

    assert {:ok, %{ticket: ref}} =
             Ontic.Tools.call(Context.for_session(helper), "workers.start", args)

    assert eventually(fn -> Workers.live_session(ref) end)
    live = Workers.live_session(ref)
    assert live.parent_session_id == helper.id
    assert live.root_session_id == pm.id
    # The helper and its worker.
    assert Ontic.Agents.Presence.children()[{:chat, s.pm.id}] == 2
  end

  @tag spec: "ontic.domains.req.scoped_reads"
  test "a work session reads and stops a brief on its own personal project, and no other",
       %{t: t} do
    %{project: own, agent: agent} = env_pm!()

    {:ok, own} =
      Ontic.Projects.update(:owner, own, %{
        workdir: repo!(t, "shared", :personal)
      })

    {:ok, other} =
      Ontic.Projects.create(:owner, %{
        name: "Books",
        domain: :personal,
        workdir: repo!(t, "books", :personal)
      })

    {:ok, %{ticket: hidden}} =
      Workers.start_brief(Workers.owner(other), "Review accounts.", profile: "work")

    session = Ontic.ToolsHelpers.session!(agent, profile: "work", domain: :work)
    call = fn tool, args -> Ontic.Tools.Workers.call(tool, args, Context.for_session(session)) end
    args = %{"prompt" => "Review tooling.", "profile" => "work", "project" => own.slug}

    assert {:ok, %{ticket: ref}} = call.("workers.start", args)
    assert worker!(ref).domain == :personal
    assert {:ok, %{ticket: ^ref}} = call.("workers.read", %{"ticket_ref" => ref})
    assert {:ok, %{status: "ended"}} = call.("workers.stop", %{"ticket_ref" => ref})
    refute Workers.live_session(ref)

    # Another personal project's brief stays out of sight.
    for tool <- ~w(workers.read workers.stop) do
      assert call.(tool, %{"ticket_ref" => hidden}) == {:error, "#{hidden} has no worker."}
    end
  end

  @tag spec: "ontic.domains.req.scoped_reads"
  test "a work session stops a personal-profile brief on its shared project and reads its lifecycle, never its output",
       %{t: t} do
    %{project: own, agent: agent} = env_pm!()

    {:ok, own} =
      Ontic.Projects.update(:owner, own, %{
        workdir: repo!(t, "shared", :personal)
      })

    session = Ontic.ToolsHelpers.session!(agent, profile: "work", domain: :work)
    call = fn tool, args -> Ontic.Tools.Workers.call(tool, args, Context.for_session(session)) end
    brief = "Review tooling.\n!tool Bash git status --short\n!tool_done clean\n!reply All clean."
    args = %{"prompt" => brief, "profile" => "personal", "project" => own.slug}

    assert {:ok, %{ticket: ref}} = call.("workers.start", args)
    assert Workers.live_session(ref).domain == :personal

    # The owner sees the output, so there is output to withhold.
    assert eventually(fn ->
             match?({:ok, %{tool_calls: [_ | _]}}, Workers.read(Workers.owner(), ref))
           end)

    assert {:ok, live} = call.("workers.read", %{"ticket_ref" => ref})
    assert %{ticket: ^ref, live: true, events: [], tool_calls: []} = live
    assert live.session_id == Workers.live_session(ref).id

    refute Enum.any?(
             ~w(prose_tail stderr_tail transcript_tail last_action)a,
             &Map.has_key?(live, &1)
           )

    assert {:ok, %{status: "ended"}} = call.("workers.stop", %{"ticket_ref" => ref})
    assert {:ok, ended} = call.("workers.read", %{"ticket_ref" => ref})
    assert %{live: false, events: [], tool_calls: [], end_reason: _} = ended
    refute Enum.any?(~w(prose_tail stderr_tail transcript_tail)a, &Map.has_key?(ended, &1))
  end

  @tag spec: "ontic.workers.prompt_workers"
  @tag spec: "ontic.domains.req.cross_domain_notice"
  @tag spec: "ontic.domains.req.crossing_caution"
  test "a shared personal brief to a Work repo is a caution, then goes for the whole thread",
       %{t: t} do
    cap!(0)
    %{project: own, agent: agent} = env_pm!()
    session = Ontic.ToolsHelpers.session!(agent, profile: "work", domain: :work)
    ctx = Context.for_session(session)
    _repo = repo!(t, "api", :work)

    args = %{"repo" => "octocat/api", "prompt" => "Review tooling.", "profile" => "work"}
    start = fn params -> Ontic.Tools.call(ctx, "workers.start", params) end
    assert {:error, "api is work, so this crosses" <> _} = start.(args)
    refute Repo.exists?(Worker)

    {:ok, _} =
      Ontic.Runtime.Inbox.put(session.id, %{message_id: "yes", by: :owner, text: "Yes."})

    assert {:ok, %{status: "queued", ticket: ref}} = start.(Map.put(args, "owner_agreed", true))
    assert File.read!(Paths.worker_brief(ref)) == args["prompt"]

    assert {:ok, %{status: "queued", ticket: ref2}} =
             start.(Map.put(args, "prompt", "Change tooling."))

    refute ref2 == ref
    assert Repo.aggregate(Worker, :count) == 2
  end

  defp session_of(ref), do: Repo.one!(from x in Session, where: x.ticket_ref == ^ref)

  defp prompts(log, id), do: Enum.filter(FakeHarness.prompts(log), &(&1["session"] == id))

  @tag spec: "ontic.workers.prompt_workers"
  @tag spec: "ontic.workers.scenario.brief_on_boardless_repo"
  test "the PM starts a worker on a brief for a repo with no board, on a work profile", %{
    t: t,
    pm: pm,
    bearer: bearer,
    log: log
  } do
    api = repo!(t, "api", :work)

    brief =
      "Review the retry logic in lib/api/client.ex and report what breaks." <>
        String.duplicate(" Check.", 700)

    answer =
      start_worker!(bearer, nil, %{
        "prompt" => brief,
        "repo" => "octocat/api",
        "title" => "Review the retry logic",
        "name" => "Review retry",
        "profile" => "work"
      })

    ref = answer["ticket"]
    assert ref =~ ~r/\Aadhoc-review-retry-[0-9a-f]{4}\z/

    worker = worker!(ref)

    assert {worker.mode, worker.board, worker.repo, worker.domain, worker.project_id} ==
             {:prompt, nil, api, :work, nil}

    assert {worker.title, worker.status} == {"Review the retry logic", :started}

    # The work repo's domain stands in for a project, so a work profile runs it.
    row = session_of(ref)
    assert {row.profile, row.cwd, row.parent_session_id} == {"work", "#{api}-#{ref}", pm.id}
    assert [%{args: "worktree add -b " <> _}] = calls(t.log, "git")

    assert eventually(fn -> prompts(log, row.id) != [] end)
    assert [%{"text" => kickoff}] = prompts(log, row.id)
    assert kickoff =~ "ad-hoc brief" and kickoff =~ brief and kickoff =~ "branch #{ref}"

    # Delivered, the brief leaves disk, and no column ever held it.
    refute Workers.brief?(ref)
    refute worker |> Map.from_struct() |> inspect() =~ "lib/api/client.ex"
  end

  @tag spec: "ontic.workers.prompt_workers"
  @tag spec: "ontic.house.req.jobs"
  @tag spec: "ontic.house.req.domain_guard"
  test "House names a launched worker and its session and announces the screened result", %{t: t} do
    repo!(t, "api", :personal)
    brief = "# You are **Claude Fable**. Review `uploads`."

    runner = fn _, _, input ->
      send(self(), {:naming, input})
      {:ok, %{text: Jason.encode!(%{title: "Review SCREEN-ME uploads"})}}
    end

    Ontic.TestEnv.put(Ontic.Secrets, impl: FakeSecrets)
    Ontic.TestEnv.put(Ontic.House, enabled: true, runner: runner)

    assert {:ok, %{ticket: ref}} =
             Workers.start_brief(Workers.owner(), brief, repo: "octocat/api")

    assert Ontic.Agents.Icon.mark_for(worker!(ref)) == :template
    assert worker!(ref).title == "You are Claude Fable. Review uploads."
    assert [job] = all_enqueued(worker: Ontic.Jobs.House, args: %{task: "name_session"})

    assert {:ok, _} = Ontic.House.save_pick(:claude, "work", "haiku")
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Agents.Presence.topic())
    assert :ok = Ontic.Jobs.House.perform(job)
    assert_received {:naming, ^brief}
    assert_received {:thread_changed, {:worker, ^ref}}
    assert worker!(ref).title == "Review [redacted] uploads"
    assert session_of(ref).title == worker!(ref).title
  end

  @tag spec: "ontic.workers.prompt_workers"
  @tag spec: "ontic.workers.scenario.queued_brief_keeps_file"
  test "a queued brief waits in a private file, and Start now delivers it and deletes it", %{
    t: t,
    log: log
  } do
    repo!(t, "api", :personal)
    cap!(0)

    runner = fn _, _, _ -> {:ok, %{text: ~s({"title":"Fix upload flakiness"})}} end
    Ontic.TestEnv.put(Ontic.House, enabled: true, runner: runner)

    assert {:ok, %{status: "queued", ticket: ref}} =
             Workers.start_brief(Workers.owner(), "Fix the flaky upload test.",
               repo: "octocat/api"
             )

    assert ref =~ ~r/\Aadhoc-api-[0-9a-f]{4}\z/
    # With no title, the brief's opening words name the worker.
    assert worker!(ref).title == "Fix the flaky upload test."

    # A long title gives its first words, so the ref stays short.
    assert {:ok, %{ticket: long}} =
             Workers.start_brief(Workers.owner(), "Reconcile them.",
               repo: "octocat/api",
               title: "Reconcile Stripe payouts against ledger entries for the November close"
             )

    assert long =~ ~r/\Aadhoc-reconcile-stripe-[0-9a-f]{4}\z/
    assert [job] = all_enqueued(worker: Ontic.Jobs.House, args: %{task: "name_session"})
    assert :ok = Ontic.Jobs.House.perform(job)
    assert worker!(ref).title == "Fix upload flakiness"

    assert worker!(long).title ==
             "Reconcile Stripe payouts against ledger entries for the November close"

    path = Paths.worker_brief(ref)
    assert File.read!(path) == "Fix the flaky upload test."
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert calls(t.log, "git") == []

    # The row and the file are all a restart keeps, and Start now reads them.
    assert {:ok, %{session_id: id}} = Workers.start_now(:owner, ref)
    assert session_of(ref).title == "Fix upload flakiness"
    assert eventually(fn -> prompts(log, id) != [] end)
    assert [%{"text" => kickoff}] = prompts(log, id)
    assert kickoff =~ "Fix the flaky upload test."
    refute File.exists?(path)
  end

  @tag spec: "ontic.workers.prompt_workers"
  test "a secret in the brief and in an agent's title is screened before it is written", %{
    t: t,
    bearer: bearer
  } do
    Ontic.TestEnv.put(Ontic.Secrets, impl: FakeSecrets)
    repo!(t, "api", :work)
    cap!(0)

    answer =
      start_worker!(bearer, nil, %{
        "prompt" => "Call the API with SCREEN-ME and check the reply.",
        "repo" => "octocat/api",
        "title" => "Check SCREEN-ME"
      })

    ref = answer["ticket"]
    assert answer["message"] =~ "The brief held a secret"

    assert File.read!(Paths.worker_brief(ref)) ==
             "Call the API with [redacted] and check the reply."

    assert worker!(ref).title == "Check [redacted]"
  end

  @tag spec: "ontic.workers.prompt_workers"
  @tag spec: "ontic.domains.req.scoped_reads"
  @tag spec: "ontic.workers.scenario.work_never_reaches_personal_brief"
  test "a work session starts or wakes no worker on a personal repo before a yes, and sees none",
       %{
         seeded: s,
         t: t,
         bearer: bearer
       } do
    notes = repo!(t, "notes", :personal)
    repo!(t, "api", :work)

    assert {:tool_error, "octocat/notes is personal, so this crosses" <> _} =
             call!(bearer, "workers.start", %{
               "prompt" => "Tidy the notes.",
               "repo" => "octocat/notes"
             })

    refute Repo.exists?(Worker)

    {:ok, %{ticket: personal, session_id: id}} =
      Workers.start_brief(Workers.owner(), "Tidy the notes.", repo: notes)

    {:ok, %{ticket: work}} =
      Workers.start_brief(Workers.owner(), "Tidy the API.", repo: "octocat/api", profile: "work")

    assert [%{ticket: ^work}] = Workers.status(nil, DateTime.utc_now(), work_only: true)

    assert Enum.sort(Enum.map(Workers.status(), & &1.ticket)) == Enum.sort([personal, work])

    {_pid, ref} = monitor!(id)
    :ok = Runtime.end_session(id, :idle)
    assert_receive {:DOWN, ^ref, :process, _, _}

    work_caller = s.pm |> Ontic.ToolsHelpers.session!() |> Context.for_session()

    assert {:error, "That worker is personal, so this crosses" <> _} =
             Messages.send(work_caller, personal, "Keep going.", "messages.send")

    assert Repo.aggregate(from(x in Session, where: x.ticket_ref == ^personal), :count) == 1
  end
end
