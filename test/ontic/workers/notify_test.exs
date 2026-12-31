Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.NotifyTest do
  # async: false -- drives the global Workers.Server singleton
  use Ontic.RuntimeCase, async: false

  @moduletag :workers

  import Ontic.WorkersHelpers
  import OnticWeb.ConnCase, only: [build_conn: 0]
  import Phoenix.ConnTest, only: [dispatch: 5, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias Ontic.{Repo, Runtime, Tools, ToolsHelpers, Workers}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Watches.Watch

  setup %{seeded: s} do
    t = boards!(%{"triage" => [project: "triage", tickets: ~w(bw-9k1 bw-7q2 bw-3m8)]})
    %{bearer: bearer, session: pm} = caller!(s.pm)
    workers_supervisor!()
    {:ok, t: t, bearer: bearer, pm: pm}
  end

  defp launched!(bearer, ref, args \\ %{}) do
    answer = start_worker!(bearer, ref, args)
    id = follow_idle!(answer["session_id"])
    id
  end

  defp close!(id) do
    :ok = Runtime.close(id)
    await_status(id, :ended)
    _ = :sys.get_state(Ontic.Workers.Server)
  end

  defp notices(pm), do: Enum.filter(Inbox.waiting(pm.id), &(&1.text =~ "Worker notice:"))

  defp drain_notices do
    _ = :sys.get_state(Workers.Server)
    assert eventually(fn -> Task.Supervisor.children(Workers.Tasks) == [] end)
  end

  @tag spec: "ontic.workers.notify_starter"
  test "each idle turn sends one notice and idle expiry adds none", %{bearer: bearer, pm: pm} do
    id = launched!(bearer, "bw-9k1", %{"notify" => true})
    assert eventually(fn -> length(notices(pm)) == 1 end)
    assert [%{sender_session_id: ^id, via: "workers.notify", text: text}] = notices(pm)
    assert text =~ "Worker notice: The bw-9k1 worker finished its turn and is idle."
    assert %{status: :idle, turn_seq: 1} = Runtime.info(id)

    send(Workers.Server, {:session, id, {:worker_idle, 1}})
    send(Workers.Server, {:session, id, {:status, :idle}})
    drain_notices()
    assert length(notices(pm)) == 1

    assert {:ok, _} =
             call!(bearer, "workers.message", %{"ticket_ref" => "bw-9k1", "text" => "Follow up"})

    await_status(id, :running)
    await_status(id, :idle)
    assert eventually(fn -> length(notices(pm)) == 2 end)
    assert %{status: :idle, turn_seq: 2} = Runtime.info(id)

    :ok = Runtime.end_session(id, :idle)
    await_status(id, :ended)
    drain_notices()
    assert length(notices(pm)) == 2
  end

  @tag spec: "ontic.workers.stopped_answering"
  test "a turn that Ontic stops as hung sends its one notice as that", %{bearer: bearer, pm: pm} do
    id = launched!(bearer, "bw-9k1", %{"notify" => true})
    assert eventually(fn -> length(notices(pm)) == 1 end)

    :ok = Runtime.send_message(id, "m-2", "!hang")
    await_status(id, :running)
    pid = Runtime.whereis(id)

    # The timer rings now, not in 20 minutes. The start of the turn can set a new one in the
    # meantime, and then the old one does nothing.
    assert eventually(fn ->
             with %{hang: timer} <- :sys.get_state(pid).core.timers,
                  do: send(pid, {:timer, :hang, timer})

             Runtime.info(id).status == :idle
           end)

    assert eventually(fn -> length(notices(pm)) == 2 end)
    text = List.last(notices(pm)).text
    assert text =~ "The bw-9k1 worker stopped answering, so Ontic stopped its turn."
    refute text =~ "finished its turn"
    drain_notices()
    assert length(notices(pm)) == 2
  end

  @tag spec: "ontic.workers.no_answer"
  test "a turn that ends with no text and no call sends its one notice as that", %{
    bearer: bearer,
    pm: pm
  } do
    id = launched!(bearer, "bw-9k1", %{"notify" => true})
    assert eventually(fn -> length(notices(pm)) == 1 end)

    :ok = Runtime.send_message(id, "m-2", "!usage 1 0")
    assert eventually(fn -> length(notices(pm)) == 2 end)
    text = List.last(notices(pm)).text

    assert text =~
             "The bw-9k1 worker ended its turn without an answer, and Ontic does not know why."

    refute text =~ "finished its turn"
    drain_notices()
    assert length(notices(pm)) == 2
  end

  @tag spec: "ontic.workers.notify_starter"
  test "workers.start defaults notify to true and tells its starter once when it ends; notify false says nothing",
       %{bearer: bearer, pm: pm} do
    told = launched!(bearer, "bw-9k1")
    quiet = launched!(bearer, "bw-7q2", %{"notify" => false})
    busy = launched!(bearer, "bw-3m8", %{"notify" => false})
    :ok = Runtime.send_message(busy, "m-busy", "!hang")
    await_status(busy, :running)
    assert worker!("bw-9k1").notify_starter and not worker!("bw-7q2").notify_starter

    assert eventually(fn -> length(notices(pm)) == 1 end)
    close!(told)
    assert eventually(fn -> length(notices(pm)) == 2 end)
    [_, %{text: text, sender_session_id: sender, via: via}] = notices(pm)
    assert {sender, via} == {told, "workers.notify"}

    assert text =~
             "Worker notice: The bw-9k1 worker ended, its work finished. Still working from you: bw-3m8. Idle: bw-7q2."

    assert Workers.notify_starter("bw-9k1", {:ended, told, :finished}) == :ok
    assert length(notices(pm)) == 2

    close!(quiet)
    assert Workers.notify_starter("bw-7q2", {:ended, quiet, :finished}) == :skipped
    assert length(notices(pm)) == 2
  end

  @tag spec: "ontic.helpers.final_answer"
  @tag spec: "ontic.workers.notify_starter"
  test "a worker that waits for the agent it asked is not idle yet", %{bearer: bearer, pm: pm} do
    put_env(Ontic.Helpers.Open, tell_after: to_timeout(minute: 30))
    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.write_key!("annex", "operator-key")
    Ontic.FleetStub.write_key!("annex", "work-key", :agent_work)
    Ontic.FleetStub.link!("annex")
    id = launched!(bearer, "bw-3m8", %{"notify" => true})
    assert eventually(fn -> length(notices(pm)) == 1 end)

    {:ok, %{session_id: asked}} =
      Ontic.Helpers.ask(Repo.get!(Session, id), %{
        brief: "!approval Bash\n!reply Checked.",
        harness: "claude"
      })

    :ok = Runtime.send_message(id, "m-2", "!reply I asked another agent.")
    assert eventually(fn -> match?(%{status: :idle, turn_seq: 2}, Runtime.info(id)) end)
    drain_notices()
    assert Workers.notify_starter("bw-3m8", {:idle, id, 2}) == :skipped
    assert length(notices(pm)) == 1

    # A linked machine takes idle as the end, so it reads that this one still runs.
    assert [%{state: "idle"}] = Workers.status("bw-3m8")
    assert remote_states("bw-3m8") == {"running", "running"}

    # Past the set time the starter reads what the worker waits for.
    put_env(Ontic.Helpers.Open, tell_after: 0)
    :ok = Workers.notify_waiting()
    :ok = Workers.notify_waiting()
    assert eventually(fn -> length(notices(pm)) == 2 end)
    assert List.last(notices(pm)).text =~ "finished its turn and waits. Still open: "

    :ok = Runtime.answer_waiting(asked, "req-1", :allow)
    assert eventually(fn -> length(notices(pm)) == 3 end)
    assert List.last(notices(pm)).text =~ "finished its turn and is idle."
    assert eventually(fn -> remote_states("bw-3m8") == {"idle", "idle"} end)
  end

  # What a linked machine reads of a worker: in the snapshot and when it asks.
  defp remote_states(ref) do
    read = fn key, path ->
      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", "Bearer #{key}")
      |> dispatch(OnticWeb.AgentEndpoint, :get, path, %{})
      |> json_response(200)
      |> Map.fetch!("workers")
    end

    listed = read.("operator-key", "/peer/v1/snapshot")

    [asked] =
      read.("work-key", "/peer/v1/agent/workers/status?ticket_ref=#{ref}")

    {Enum.find(listed, &(&1["ref"] == ref))["state"], asked["state"]}
  end

  @tag spec: "ontic.workers.notify_starter"
  @tag spec: "ontic.workers.stop"
  test "the starter stops a worker and its watches without another notice", %{
    bearer: bearer,
    pm: pm
  } do
    id = launched!(bearer, "bw-3m8", %{"notify" => true})
    assert eventually(fn -> length(notices(pm)) == 1 end)
    ctx = ToolsHelpers.ctx(Repo.get!(Session, id))

    assert {:ok, %{watch: %{id: watch_id}}} =
             Tools.call(ctx, "watches.create", %{"label" => "CI", "interval_seconds" => 120})

    assert {:ok, %{"status" => "ended"}} =
             call!(bearer, "workers.stop", %{"ticket_ref" => "bw-3m8"})

    drain_notices()
    assert Workers.notify_starter("bw-3m8", {:idle, id, 1}) == :skipped
    assert length(notices(pm)) == 1
    assert %Watch{status: :cancelled, end_reason: :worker_stopped} = Repo.get!(Watch, watch_id)
  end
end
