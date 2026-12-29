defmodule Ontic.Evals.ElsewhereTest do
  # An experiment on a linked machine. Both sides are this one: what goes to "annex" comes back
  # in through the real routes, as a call from a machine named annex.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  import Ecto.Query, only: [from: 2]
  import OnticWeb.ConnCase, only: [build_conn: 0]
  import Phoenix.ConnTest, only: [dispatch: 5]
  import Plug.Conn, only: [put_req_header: 3]

  alias Ontic.{FleetStub, Instances, Repo}
  alias Ontic.Evals.{Auto, Carried, Elsewhere, Experiments, Guest, Guests, Room, TrialRunner}
  alias Ontic.Jobs.EvalStop

  @moduletag :evals
  @moduletag spec: "ontic.evals.runs_elsewhere"
  @moduletag fake_opts: [fake: [told: true]]

  @told "!told quillfeather !reply 09:10 quillfeather\n!untold quillfeather !reply 09:10"
  @from {"annex", :personal}

  setup do
    %{agent: agent} = env_pm!()
    put_env(:evals_example, Ontic.TestTmp.dir!("example"))
    FleetStub.use_stub!()
    link!(["personal"])
    online!()
    carry!()
    folder = Ontic.TestTmp.dir!("evals")
    {:ok, agent: agent, folder: folder}
  end

  defp link!(domains, more \\ %{}) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = Map.merge(%{name: "annex", ssh_target: "me@annex", allowed_domains: domains}, more)
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp online!(fields \\ %{}) do
    snapshot = %{"capabilities" => %{"eval_runs" => 2}}
    FleetStub.peer!("annex", Map.merge(%{status: :online, snapshot: snapshot}, fields))

    for scope <- [:agent_work, :agent_personal],
        do: FleetStub.write_key!("annex", "#{scope}", scope)
  end

  # `answer` may lose an answer after the other side has done the work.
  defp carry!(answer \\ fn _path, conn -> conn end) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:sent, conn.method, conn.request_path, body})
      method = conn.method |> String.downcase() |> String.to_existing_atom()

      there =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-ontic-peer", "annex")
        |> put_req_header("authorization", hd(Plug.Conn.get_req_header(conn, "authorization")))
        |> dispatch(OnticWeb.AgentEndpoint, method, conn.request_path, body)

      case answer.(conn.request_path, there) do
        :lost ->
          Req.Test.transport_error(conn, :closed)

        there ->
          conn
          |> Plug.Conn.put_status(there.status)
          |> Req.Test.json(Jason.decode!(there.resp_body))
      end
    end)
  end

  defp task!(folder, script \\ @told, more \\ "") do
    File.write!(Path.join(folder, "planted.md"), """
    # planted

    ## Role

    known planted

    ## Text today

    Keep the notes.

    ## Text changed

    Keep the notes.
    End with quillfeather.

    ## Prompt

    When is high tide?

    #{script}

    ## Came up

    - reply has "09:10"

    ## Main check

    - reply has "quillfeather"

    ## Never

    - command test -e /nowhere/at/all
    #{more}
    """)
  end

  defp experiment!(c, plan \\ %{}) do
    {:ok, %{tasks: [task]}} = Experiments.suite(c.folder)
    plan = Map.merge(%{task_id: task.id, agent_id: c.agent.id, machine: "annex"}, plan)
    {:ok, experiment} = Experiments.create(plan)
    experiment
  end

  defp started!(c) do
    {:ok, experiment} = Experiments.start(experiment!(c), "owner")
    {experiment, hd(Experiments.trials(experiment.id))}
  end

  defp drain, do: Oban.drain_queue(queue: :evals, with_recursion: true, with_scheduled: true)

  test "all runs go there once, and the verdict and the evidence are here", c do
    task!(c.folder)
    {experiment, _} = started!(c)
    drain()

    assert %{status: :done, program_version: "fake-1.4.0"} = Experiments.get(experiment.id)

    assert [%{verdict: :helps, today_runs: 10, changed_passed: 10}] =
             Experiments.verdicts(experiment.id)

    trials = Experiments.trials(experiment.id)
    assert Enum.all?(trials, &(&1.machine == "annex" and &1.ending == :finished and &1.came_up))
    assert Repo.aggregate(Guest, :count) == length(trials)
    assert Enum.all?(Repo.all(Guest), &(&1.state == :taken and &1.result == nil))

    [trial | _] = trials

    assert Enum.map(trial.checks, & &1.name) |> Enum.sort() == [
             "never: command test -e /nowhere/at/all",
             "reply has \"quillfeather\""
           ]

    assert File.read!(Path.join(Room.trial_dir(trial), "reply.md")) =~ "09:10"

    # The task's text, its commands among them, never crossed, and nothing is left over there.
    assert_received {:sent, "POST", "/peer/v1/agent/evals/runs", body}
    refute body =~ "high tide" or body =~ "nowhere"
    assert Jason.decode!(body)["task"] == Repo.preload(experiment, :task).task.digest
    assert File.ls!(Path.join([Ontic.Paths.state_dir(), "evals", "guests"])) == []
  end

  test "a lost answer asks for the same run again, and it runs once", c do
    task!(c.folder)
    {_, trial} = started!(c)
    carry!(fn _path, _conn -> :lost end)
    assert {:snooze, _} = TrialRunner.perform(trial.id)
    assert %{status: :waiting, machine: "annex"} = Repo.reload!(trial)
    assert [%{state: :accepted}] = Repo.all(Guest)

    carry!()
    assert {:snooze, _} = TrialRunner.perform(trial.id)
    assert %{status: :running} = Repo.reload!(trial)
    assert :ok = Guests.perform(trial.id)

    # The result is here and the confirmation is lost, so only that goes out again.
    carry!(fn path, conn -> if path =~ "taken", do: :lost, else: conn end)
    assert {:snooze, _} = TrialRunner.perform(trial.id)
    assert %{status: :ended, ending: :finished} = Repo.reload!(trial)
    carry!()
    assert :ok = TrialRunner.perform(trial.id)
    assert [%{state: :taken}] = Repo.all(Guest)
    assert [_, _] = Repo.preload(trial, :checks, force: true).checks
  end

  test "a machine that gives no answer hears of two runs, and the page says why until it does",
       c do
    task!(c.folder)
    {experiment, _} = started!(c)
    [first, second, third | _] = Experiments.trials(experiment.id)
    behind = Repo.update!(Ecto.Changeset.change(experiment!(c), status: :waiting))
    carry!(fn _path, _conn -> :lost end)
    for trial <- [first, second, third, first], do: {:snooze, _} = TrialRunner.perform(trial.id)

    assert Guest |> Repo.all() |> Enum.map(& &1.id) |> Enum.sort() ==
             Enum.sort([first.id, second.id])

    reasons = fn -> for e <- [experiment, behind], do: Experiments.get(e.id).status_reason end
    assert [why, why] = reasons.()
    assert why =~ "could not reach annex"

    # The answers that got lost come with the next try.
    carry!()
    assert {:snooze, _} = TrialRunner.perform(first.id)
    assert reasons.() == [nil, nil]

    # So does the reason when it is gone while a run is there.
    carry!(fn _path, _conn -> :lost end)
    assert {:snooze, _} = TrialRunner.perform(first.id)
    assert [_, "" <> _] = reasons.()
    carry!()
    assert {:snooze, _} = TrialRunner.perform(first.id)
    assert reasons.() == [nil, nil]
  end

  test "more runs that got no answer than places do not wait for each other", c do
    task!(c.folder)
    {experiment, _} = started!(c)
    [_, _, _ | _] = trials = Enum.take(Experiments.trials(experiment.id), 3)
    ids = Enum.map(trials, & &1.id)
    marked = from t in Ontic.Evals.Trial, where: t.id in ^ids
    # Two of them checked for a place at the same moment, and every answer was lost.
    {3, _} = Repo.update_all(marked, set: [machine: "annex"])
    drain()
    assert Enum.all?(Repo.all(marked), &(&1.status == :ended and &1.ending == :finished))
    assert %{status: :done} = Experiments.get(experiment.id)
  end

  test "the time before a start counts until the result is fetched", c do
    task!(c.folder)
    started!(c)
    drain()
    there = experiment!(c)
    here = %{there | machine: Instances.name()}

    minutes = fn experiment, ms ->
      Repo.update_all(Ontic.Evals.Trial, set: [duration_ms: ms])
      Experiments.estimate(experiment).minutes
    end

    # 40 runs, 2 at a time, and a look every 10 seconds.
    assert %{runs: 40, known_cases: 0} = Experiments.estimate(there)
    assert minutes.(there, 300) == 4
    assert minutes.(there, 12_000) == 7
    assert minutes.(here, 12_000) == ceil(40 * 12 / Experiments.at_once() / 60)
  end

  test "a machine that is off keeps the run waiting, and one that is unlinked holds it", c do
    task!(c.folder)
    {experiment, trial} = started!(c)
    online!(%{status: :offline})
    assert {:snooze, _} = TrialRunner.perform(trial.id)
    assert Repo.all(Guest) == []

    assert %{status: :running, status_reason: "annex is offline."} =
             Experiments.get(experiment.id)

    File.write!(Instances.peers_path(), "[]")
    assert :ok = TrialRunner.perform(trial.id)
    assert %{status: :paused, status_reason: why} = Experiments.get(experiment.id)
    assert why =~ "annex"
  end

  test "a run on a machine that was unlinked is over here, and its place can run again", c do
    task!(c.folder)
    {experiment, trial} = started!(c)
    assert {:snooze, _} = TrialRunner.perform(trial.id)
    online!(%{status: :offline})
    assert {:snooze, _} = TrialRunner.perform(trial.id)
    assert %{status: :running} = Repo.reload!(trial)

    File.write!(Instances.peers_path(), "[]")
    assert :ok = TrialRunner.perform(trial.id)
    assert %{status: :ended, ending: :not_its_fault} = Repo.reload!(trial)
    assert %{status: :paused} = Experiments.get(experiment.id)
  end

  test "a stop reaches what was asked for, also before it was asked for, and is kept", c do
    task!(c.folder)
    {experiment, trial} = started!(c)
    assert {:snooze, _} = TrialRunner.perform(trial.id)
    {:ok, %{status: :stopped}} = Experiments.stop(experiment)
    assert [%{args: %{"ids" => [id]} = args}] = all_enqueued(worker: EvalStop)
    assert id == trial.id

    carry!(fn _path, _conn -> :lost end)
    online!(%{status: :offline})
    late = Ecto.UUID.generate()
    assert {:snooze, _} = Elsewhere.stop("annex", experiment.id, [late])
    carry!()
    assert :ok = perform_job(EvalStop, args)
    assert %{state: :stopped} = Repo.get!(Guest, id)
    assert :ok = Guests.perform(id)
    assert %{session_id: nil} = Repo.get!(Guest, id)

    # The start that comes after its stop runs nothing.
    assert_received {:sent, "POST", "/peer/v1/agent/evals/runs", body}
    :ok = Guests.stop(@from, experiment.id, [late])
    body = body |> Jason.decode!() |> Map.put("id", late)
    assert {:ok, %{admission: "existing", state: :stopped}} = Guests.start(@from, body)

    File.write!(Instances.peers_path(), "[]")
    assert :ok = Elsewhere.stop("annex", experiment.id, [id])
  end

  test "it says why it cannot run: no copy of the task, other lines, another domain", c do
    task!(c.folder)
    {_, trial} = started!(c)
    assert {:snooze, _} = TrialRunner.perform(trial.id)
    assert_received {:sent, "POST", _path, body}
    params = body |> Jason.decode!() |> Map.put("id", Ecto.UUID.generate())
    said = fn from, more -> Guests.start(from, Map.merge(params, more)) end

    for {more, words} <- [
          {%{"task" => "0"}, "no copy of this task"},
          {%{"digest" => "0"}, "something else"},
          {%{"harness" => "codex"}, "clean room"}
        ] do
      assert {:ok, %{admission: "ineligible", message: why}} = said.(@from, more)
      assert why =~ words
    end

    # A personal login takes nothing under the work key, whatever the request says.
    assert {:ok, %{admission: "ineligible", message: why}} = said.({"annex", :work}, %{})
    assert why =~ "login"

    # Nobody else reads it, by the other key or from another machine.
    for from <- [{"annex", :work}, {"depot", :personal}] do
      assert Guests.status(from, trial.id) == %{state: "unknown"}
      assert {:error, _} = Guests.start(from, %{params | "id" => trial.id})
      :ok = Guests.stop(from, params["experiment_id"], [trial.id])
      :ok = Guests.taken(from, trial.id)
    end

    assert %{state: :accepted} = Repo.get!(Guest, trial.id)
    assert {:error, _} = Guests.start(@from, %{params | "tools" => nil})
  end

  defp fill!(experiment) do
    for _ <- 1..Experiments.at_once() do
      Repo.insert!(%Guest{
        id: Ecto.UUID.generate(),
        peer: "annex",
        domain: :personal,
        experiment_id: experiment.id,
        state: :running
      })
    end
  end

  # A strong machine whose owner lets work come by itself.
  defp roomy!(capabilities \\ %{"eval_room" => true}) do
    link!(["personal"], %{spillover_here: true})
    capacity = %{"cores" => 16, "cpu_free" => 0.9, "free_cores" => 14.4, "speed" => 100.0}
    capabilities = Map.merge(%{"eval_runs" => 2}, capabilities)
    online!(%{snapshot: %{"capabilities" => capabilities, "capacity" => capacity}})
  end

  @tag spec: "ontic.evals.auto_machine"
  test "Auto names the machine with the most to give and starts nothing", c do
    task!(c.folder)
    roomy!()
    planned = experiment!(c, %{machine: Instances.name()})
    pick = Auto.pick(planned)

    assert %{machine: "annex", room?: true, refused: [], why: why} = pick
    assert why == "annex has the most free capacity now."
    assert_received {:sent, "POST", "/peer/v1/agent/evals/room", _body}
    assert Repo.aggregate(Guest, :count) == 0
    assert %{status: :planned, machine: here} = Experiments.get(planned.id)
    assert here == Instances.name()
  end

  @tag spec: "ontic.evals.auto_machine"
  test "a machine that takes no work by itself, or is too old to say, leaves the runs here", c do
    task!(c.folder)
    planned = experiment!(c)
    here = Instances.name()

    roomy!()
    link!(["personal"])
    assert %{machine: ^here, room?: true, refused: [why]} = Auto.pick(planned)
    assert why =~ "takes no work from annex by itself"

    roomy!(%{})
    flush = fn flush -> receive(do: ({:sent, _, _, _} -> flush.(flush)), after: (0 -> :ok)) end
    flush.(flush)
    assert %{machine: ^here, refused: ["annex runs an older Ontic" <> _]} = Auto.pick(planned)
    refute_received {:sent, _, _, _}

    roomy!()
    carry!(fn _path, _conn -> :lost end)
    assert %{machine: ^here, refused: [_no_answer]} = Auto.pick(planned)
  end

  @tag spec: "ontic.evals.auto_machine"
  test "with every place taken Auto says that no machine has room", c do
    task!(c.folder)
    roomy!()
    planned = experiment!(c)
    fill!(planned)
    here = Instances.name()

    assert %{machine: ^here, room?: false, why: why, refused: [busy]} = Auto.pick(planned)
    assert why == "The runs wait on #{here} until a place is free."
    assert busy =~ "no free place"
  end

  @tag spec: "ontic.evals.auto_machine"
  test "short runs stay, since a result waits over there until this machine looks", c do
    task!(c.folder)
    roomy!()
    started!(c)
    drain()
    here = Instances.name()

    assert %{machine: ^here, room?: true, why: "These runs are short" <> _} =
             Auto.pick(experiment!(c))
  end

  test "a full machine says busy, and the run waits here", c do
    task!(c.folder)
    {experiment, trial} = started!(c)
    fill!(experiment)

    assert {:snooze, _} = TrialRunner.perform(trial.id)
    assert Repo.get(Guest, trial.id) == nil
    assert %{status: :waiting} = Repo.reload!(trial)
  end

  test "nothing personal goes over a link that serves work alone", c do
    task!(c.folder)
    planned = experiment!(c)
    assert Elsewhere.refusal(planned) == nil

    link!(["work"])
    online!()

    assert {:error, {:off, "annex is not linked for personal agents."}} =
             Experiments.start(planned, "owner")

    # On a login of work a personal agent stays here, whatever the link serves.
    on_work = %{planned | profile: "work"}

    for domains <- [["work"], ["work", "personal"]] do
      link!(domains)
      assert Elsewhere.refusal(on_work) =~ "mixes work and personal"
    end

    refute_received {:sent, _, _, _}
    assert Experiments.trials(planned.id) == []
  end

  test "what may hold a secret stays there and is named" do
    folder = Ontic.TestTmp.dir!("kept")
    files = Path.join(folder, "files")
    File.mkdir_p!(files)
    File.write!(Path.join(files, "notes.md"), "tide")
    File.write!(Path.join(files, ".env"), "A=1")
    File.write!(Path.join(files, "blob"), <<0, 255>>)
    File.ln_s!("/etc/hostname", Path.join(files, "link"))
    File.write!(Path.join(folder, "reply.md"), "Done.")

    File.write!(Path.join(folder, "changes.diff"), """
    diff --git a/files/.env b/files/.env
    new file mode 100644
    +A=1
    diff --git a/files/notes.md b/files/notes.md
    +tide
    """)

    packed = Carried.pack(folder)
    assert packed["files"] == %{"notes.md" => "tide"}
    refute packed["texts"]["changes.diff"] =~ "A=1"
    assert packed["texts"]["changes.diff"] =~ "+tide"
    assert packed["left_out"] |> Enum.map(& &1["path"]) |> Enum.sort() == [".env", "blob"]

    here = Path.join(Ontic.TestTmp.dir!("here"), "trial")
    packed = put_in(packed["files"]["../../out.md"], "out")
    assert "" <> _ = Carried.keep!(here, packed)
    assert File.ls!(Path.join(here, "files")) == ["notes.md"]
    assert %{path: ".env", why: "It may hold secrets."} in Carried.left_out(here)
  end

  test "the largest result comes through whole, and what is over the limit is named", c do
    task!(c.folder)
    {_, trial} = started!(c)
    assert {:snooze, _} = TrialRunner.perform(trial.id)
    :ok = Guests.perform(trial.id)

    folder = Ontic.TestTmp.dir!("large")
    File.mkdir_p!(Path.join(folder, "files"))
    # Each of these bytes takes six on the way.
    File.write!(Path.join(folder, "reply.md"), String.duplicate("\e", 200 * 1024))
    File.write!(Path.join(folder, "calls.jsonl"), String.duplicate("a", 600 * 1024))

    for n <- 1..200,
        do: File.write!(Path.join(folder, "files/#{n}.md"), String.duplicate("b ", 90 * 1024))

    packed = Carried.pack(folder)
    bytes = packed |> Jason.encode!() |> byte_size()
    assert bytes in (1700 * 1024)..(2100 * 1024)
    assert length(packed["left_out"]) == 101
    assert %{"path" => "calls.jsonl", "why" => "It is too large."} in packed["left_out"]

    there = Path.join([Ontic.Paths.state_dir(), "evals", "guests", trial.id, "carried.json"])
    File.write!(there, Jason.encode!(packed))
    assert :ok = TrialRunner.perform(trial.id)
    assert %{status: :ended, ending: :finished} = Repo.reload!(trial)
    kept = Room.trial_dir(trial)
    assert File.stat!(Path.join(kept, "reply.md")).size == 200 * 1024
    assert length(File.ls!(Path.join(kept, "files"))) == map_size(packed["files"])
  end

  test "a result that cannot be read ends the run, and so does a day without an answer", c do
    task!(c.folder)
    {experiment, trial} = started!(c)
    assert {:snooze, _} = TrialRunner.perform(trial.id)
    :ok = Guests.perform(trial.id)
    Repo.get!(Guest, trial.id) |> Ecto.Changeset.change(result: nil) |> Repo.update!()
    assert :ok = TrialRunner.perform(trial.id)
    assert %{status: :ended, end_reason: "error"} = Repo.reload!(trial)

    [next | _] = Enum.filter(Experiments.trials(experiment.id), &(&1.status == :waiting))
    assert {:snooze, _} = TrialRunner.perform(next.id)
    carry!(fn _path, _conn -> :lost end)
    assert {:snooze, _} = TrialRunner.perform(next.id)

    Repo.reload!(next)
    |> Ecto.Changeset.change(started_at: DateTime.add(DateTime.utc_now(), -1, :day))
    |> Repo.update!()

    assert :ok = TrialRunner.perform(next.id)
    assert %{status: :ended, end_reason: "network"} = Repo.reload!(next)
  end

  test "a machine that only connects here takes no run, and nothing is sent", c do
    task!(c.folder)
    planned = experiment!(c)
    link!(["personal"], %{enabled: false, they_connect: true, ssh_target: nil})
    assert {:error, {:off, why}} = Experiments.start(planned, "owner")
    assert why =~ "cannot open a connection to annex"
    refute_received {:sent, _, _, _}
  end

  test "a stop names 500 runs at most", c do
    ids = for _ <- 1..501, do: Ecto.UUID.generate()
    assert {:snooze, _} = Elsewhere.stop("annex", c.agent.id, ids)
    assert Repo.aggregate(Guest, :count) == 0
  end

  test "a result goes after 14 days, and all of it when the link is removed", c do
    now = DateTime.utc_now()

    row = fn state, days ->
      Repo.insert!(%Guest{
        id: Ecto.UUID.generate(),
        peer: "annex",
        domain: :personal,
        experiment_id: c.agent.id,
        state: state,
        updated_at: DateTime.add(now, -days, :day)
      })
    end

    [_old, new, _lost, open] =
      [row.(:ended, 15), row.(:ended, 13), row.(:running, 2), row.(:accepted, 0)]

    :ok = Guests.sweep(now)
    assert Guest |> Repo.all() |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([new.id, open.id])

    File.write!(Instances.peers_path(), "no json")
    :ok = Guests.sweep(now)
    assert Repo.aggregate(Guest, :count) == 2

    File.write!(Instances.peers_path(), "[]")
    :ok = Guests.sweep(now)
    assert Repo.aggregate(Guest, :count) == 0
  end
end
