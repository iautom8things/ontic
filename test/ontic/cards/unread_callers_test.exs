defmodule Ontic.Cards.UnreadCallersTest do
  # Cards for a machine that only connects here with "May connect here" off for this one. Its event
  # stream is open, no snapshot of it is read, and the fleet store holds it as offline. Both ends
  # are here: the stream of annex answers with what this machine says of itself.
  use Ontic.DataCase, async: true

  @moduletag :holds
  @moduletag spec: [
               "ontic.platform.open_line",
               "ontic.web.shell.req.update_from_card",
               "ontic.runtime.session.req.thread_fetched"
             ]

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]

  alias Ontic.{FleetStub, Holds, Instances, Projects, Threads, Tools, UpdaterStub}
  alias Ontic.Fleet.{Line, Store}

  @annex {:owner, "peer:annex"}

  # Update in the sidebar there and here: it shows the machines and says which ones it covers.
  defmodule Updater do
    use GenServer

    def start_link(shows), do: GenServer.start_link(__MODULE__, shows)
    def init(shows), do: {:ok, shows}
    def handle_call(:state, _from, shows), do: {:reply, shows, shows}
    def handle_call(:here, _from, shows), do: {:reply, %{"reaches" => shows.reaches}, shows}
  end

  setup do
    FleetStub.use_stub!()
    UpdaterStub.install!(%{"runs" => %{"version" => "0.2.50", "commit" => "b"}})
    assert eventually(fn -> Ontic.Updates.Machine.status() != nil end)

    updater =
      start_supervised!(
        {Updater,
         %{version: "0.2.51", machines: [], changes: [], reaches: [Instances.local!().id]}}
      )

    Ontic.TestEnv.put(:updates_everywhere, updater)

    seed = seed!()
    lead = session!(seed.pm, %{status: :ended})

    {:ok, project} =
      Projects.create(:owner, %{name: "Payroll", domain: :work, repo_key: "acme/payroll"})

    pick = %{title: "Count the ropes", harness: :claude, profile: "work", model: "opus"}
    {:ok, led} = Threads.create(Projects.get(lead.project_id, as: :owner), pick, by: :owner)
    {:ok, thread} = Threads.create(project, pick, by: :owner)
    link!(%{})

    {:ok,
     lead: session!(seed.pm, %{status: :waiting, thread_id: led.id}),
     session: session!(seed.pm, %{status: :waiting, thread_id: thread.id, project_id: project.id}),
     project: project}
  end

  # The entry that annex has for this machine is in the file, which the end that answers reads. The
  # one here is in the fleet store.
  defp link!(fields) do
    entry = %{
      name: "annex",
      ssh_target: "me@annex",
      ssh_key_path: "/k",
      allowed_domains: [:work],
      enabled: true,
      may_call_here: false,
      may_ask_here: true
    }

    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!([Map.merge(entry, fields)]))
    File.chmod!(path, 0o600)
    FleetStub.peer!("annex", %{they_connect: true, enabled: false, status: :offline})
  end

  # The stream that annex holds open here. It names no group of the owner's pages.
  defp stream!(kinds \\ Line.kinds()) do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         Process.put(:"$callers", [test])
         :ok = Line.open("annex", kinds, id: Instances.local!().id)
         send(test, :open)
         serve()
       end}
    )

    assert_receive :open
    refute Map.has_key?(Store.get("annex"), :snapshot)
  end

  defp serve do
    receive do
      {:line_question, text} ->
        question = Jason.decode!(text)
        {status, body} = Line.answer("annex", question)
        Line.take("annex", question["id"], status, Jason.decode!(body))
        serve()
    end
  end

  defp ask(session, does, machines \\ ["annex"]) do
    Tools.Decisions.call(
      "decisions.ask",
      %{
        "topic" => "Annex",
        "question" => "Now?",
        "options" => [
          %{"label" => "Do it", "does" => does, "machines" => machines},
          %{"label" => "Later"}
        ]
      },
      Tools.Context.for_session(session, DateTime.utc_now())
    )
  end

  defp line(id), do: hd(Holds.get(id).payload["options"])["act"]["line"]
  defp tapped(id, run), do: Holds.answer_decision(id, "Do it", nil, actor: @annex, runs: run)

  test "an update is offered, and the tap there counts", c do
    stream!()
    assert {:ok, %{hold_id: id}} = ask(c.lead, "update_machines")
    assert line(id) =~ "Ontic updates annex to 0.2.51 or newer."
    assert line(id) =~ "Tap this on annex, which can update it."
    assert {:ok, _kept} = tapped(id, "r-1")
  end

  test "a move is offered into the project there, and the tap there counts", c do
    stream!()
    assert {:ok, %{hold_id: id}} = ask(c.session, "move_thread")
    assert line(id) =~ "to annex, into Payroll there."
    assert line(id) =~ "Tap this on annex, which fetches the thread."
    assert {:ok, _kept} = tapped(id, "r-1")
  end

  test "without its stream it cannot be reached, and the card says so at the tap too", c do
    for {session, does} <- [{c.lead, "update_machines"}, {c.session, "move_thread"}] do
      stream!()
      assert {:ok, %{hold_id: id}} = ask(session, does)
      stop_supervised!(Task)
      assert eventually(fn -> not Line.open?("annex") end)

      assert {:error, {:refused, why}} = tapped(id, "r-1")
      assert why =~ ~r/annex.* be reached now/i
      assert {:error, "Opened no card. " <> why} = ask(session, does)
      assert why =~ ~r/annex.* be reached now/i
    end
  end

  test "an older Ontic there, and one that lets this machine ask nothing, are named as such", c do
    stream!(Line.kinds() -- ["machine"])

    for {session, does} <- [{c.lead, "update_machines"}, {c.session, "move_thread"}] do
      assert {:error, "Opened no card. annex needs a newer Ontic for that." <> _} =
               ask(session, does)
    end

    stop_supervised!(Task)
    link!(%{may_ask_here: false})
    stream!()

    for {session, does} <- [{c.lead, "update_machines"}, {c.session, "move_thread"}] do
      assert {:error, "Opened no card. " <> why} = ask(session, does)
      assert why =~ "does not let annex read threads and memory there."
    end
  end
end
