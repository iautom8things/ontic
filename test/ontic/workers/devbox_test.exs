Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.DevboxTest do
  # Workers on the devbox target (ontic.workers.devbox_target): a scratch
  # folder instead of a worktree, the kickoff that names the lane, the gate
  # row that allows the worker's own lane on every launch, and the checks
  # that refuse before anything is written. Fake harness, fake git.
  use Ontic.RuntimeCase, async: true

  @moduletag :workers

  import Ontic.WorkersHelpers

  alias Ontic.{FakeHarness, Paths, Repo, Runtime, Workers}
  alias Ontic.Repos.Catalog
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.{Normalize, Rows}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @long "bw-" <> String.duplicate("a", 61)

  setup %{seeded: s} do
    owner = self()
    on_exit(fn -> Catalog.reset_owner!(owner) end)

    t =
      boards!(%{
        "triage" => [project: "triage", tickets: ["bw-9k1", "bw-7q2", @long]],
        "home" => [domain: :personal, tickets: ["hm-1"]]
      })

    devbox!(true)
    %{bearer: bearer} = caller!(s.pm)
    {:ok, t: t, bearer: bearer}
  end

  defp devbox!(on?) do
    put_env(Workers, Keyword.put(Ontic.Env.get(Workers, []), :devbox, on?))
  end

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

  defp kickoff!(log, id) do
    assert eventually(fn -> Enum.any?(FakeHarness.prompts(log), &(&1["session"] == id)) end)
    [%{"text" => text} | _] = Enum.filter(FakeHarness.prompts(log), &(&1["session"] == id))
    text
  end

  defp verdict(row, command) do
    %{tool: "Bash", command: command, cwd: row.cwd}
    |> Normalize.call(row)
    |> Gate.classify(row)
  end

  defp nothing_written!(t, ref) do
    assert Repo.get_by(Worker, ticket_ref: ref) == nil
    refute Repo.exists?(from x in Session, where: x.ticket_ref == ^ref)
    assert calls(t.log, "git") == [] and calls(t.log, "make") == []
    refute File.exists?(Paths.worker_scratch(ref))
  end

  @tag spec: "ontic.workers.devbox_target"
  @tag spec: "ontic.workers.scenario.devbox_ticket_worker"
  @tag spec: "ontic.tools.workers_start_target"
  test "a devbox worker on a ticket runs in an empty scratch folder with its own lane open", %{
    t: t,
    bearer: bearer,
    log: log
  } do
    [start | _] = Ontic.Tools.Workers.tools()
    assert start.input_schema["properties"]["target"]["enum"] == ["local", "devbox"]

    answer = start_worker!(bearer, "bw-9k1", %{"target" => "devbox"})
    scratch = Paths.worker_scratch("bw-9k1")

    assert %{"target" => "devbox", "lane" => "bw-9k1", "worktree" => ^scratch} = answer
    assert answer["message"] =~ "in the devbox lane bw-9k1"
    refute answer["message"] =~ "stack"

    worker = worker!("bw-9k1")
    assert {worker.target, worker.worktree} == {:devbox, scratch}
    assert File.ls(scratch) == {:ok, []}
    assert calls(t.log, "git") == [] and calls(t.log, "make") == []

    id = answer["session_id"]
    assert Repo.get!(Session, id).cwd == scratch

    kickoff = kickoff!(log, id)
    assert kickoff =~ "the lane bw-9k1 of triage"
    assert kickoff =~ "devbox new triage bw-9k1"
    assert kickoff =~ "devbox rm bw-9k1"

    row = Rows.get(id)
    assert row.devbox? == true
    assert verdict(row, "devbox run bw-9k1 mix test") == :allow
    # The worker runs free, so another lane's rm runs too; ask-me holds it.
    assert verdict(row, "devbox rm bw-7q2") == :allow
    assert {:hold, _} = verdict(%{row | mode: :ask}, "devbox rm bw-7q2")

    # The session ends, the folder stays, and a resume reads the target again.
    follow!(id)
    :ok = Runtime.close(id)
    await_status(id, :ended)
    assert File.dir?(scratch)

    assert {:ok, resumed} = Runtime.resume_for_message(Repo.get!(Session, id))
    assert Rows.get(resumed).devbox? == true
    assert Repo.get!(Session, resumed).cwd == scratch
  end

  @tag spec: "ontic.workers.devbox_target"
  @tag spec: "ontic.workers.scenario.devbox_brief_worker"
  test "a brief on a work repo runs on the devbox, and Retry keeps it there", %{
    t: t,
    bearer: bearer,
    log: log
  } do
    repo!(t, "api", :work)

    answer =
      start_worker!(bearer, nil, %{
        "prompt" => "Profile the slow query in lib/api/report.ex.",
        "repo" => "octocat/api",
        "target" => "devbox"
      })

    ref = answer["ticket"]
    worker = worker!(ref)

    assert {worker.mode, worker.target, worker.worktree} ==
             {:prompt, :devbox, Paths.worker_scratch(ref)}

    assert calls(t.log, "git") == []

    id = answer["session_id"]
    kickoff = kickoff!(log, id)
    assert kickoff =~ "the lane #{ref} of api" and kickoff =~ "devbox new api #{ref}"
    assert kickoff =~ "Profile the slow query"
    assert Rows.get(id).devbox? == true

    follow!(id)
    :ok = Runtime.close(id)
    await_status(id, :ended)

    assert {:ok, %{session_id: again}} = Workers.retry(Workers.owner(), ref)
    assert worker!(ref).target == :devbox
    assert Rows.get(again).devbox? == true
  end

  @tag spec: "ontic.workers.devbox_target"
  @tag spec: "ontic.workers.scenario.devbox_refusals"
  test "a personal repo, a long lane or a Mac with no devbox is refused before anything is written",
       %{t: t, bearer: bearer} do
    repo!(t, "notes", :personal)

    # The owner sees the personal board a work session cannot.
    assert {:error, "Devbox runs work repos only."} =
             Workers.start(Workers.owner(), "hm-1", target: :devbox)

    nothing_written!(t, "hm-1")

    assert {:error, "Devbox runs work repos only."} =
             Workers.start_brief(Workers.owner(), "Tidy the notes index.",
               repo: "octocat/notes",
               target: :devbox
             )

    refute Repo.exists?(from w in Worker, where: w.mode == :prompt)

    assert {:tool_error, message} =
             call!(bearer, "workers.start", %{"ticket_ref" => @long, "target" => "devbox"})

    assert message =~ "63 characters"
    nothing_written!(t, @long)

    devbox!(false)

    assert {:tool_error, "This Mac has no devbox set up. Start the worker here instead."} =
             call!(bearer, "workers.start", %{"ticket_ref" => "bw-9k1", "target" => "devbox"})

    nothing_written!(t, "bw-9k1")
  end
end
