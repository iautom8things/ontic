defmodule Ontic.Updates.EverywhereTest do
  use Ontic.DataCase, async: true

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{FleetStub, Instances, Repo, UpdaterStub}
  alias Ontic.Fleet.{Peer, Store}
  alias Ontic.Updates.{Everywhere, Machine, Wish}

  @moduletag :ops
  @moduletag spec: "ontic.web.shell.req.update_everywhere"

  @files UpdaterStub.approval().waiting.files

  setup do
    FleetStub.use_stub!()
    Phoenix.PubSub.subscribe(Ontic.PubSub, Everywhere.topic())
    dir = UpdaterStub.install!(UpdaterStub.approval())
    assert eventually(fn -> Machine.status() != nil end)
    {:ok, dir: dir}
  end

  # A linked machine. It sends each request to the test and answers with what it said last.
  defp link!(name, updates) do
    test = self()

    FleetStub.online!(name, %{"updates" => json(updates)}, fn conn ->
      name = asked(conn)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:asked, name, Jason.decode!(body)})
      Req.Test.json(conn, Store.get(name).snapshot["updates"])
    end)
  end

  # Every machine here has its own key, so the key says which one a request is for.
  defp asked(conn) do
    [sent] = Plug.Conn.get_req_header(conn, "authorization")
    names = for peer <- Store.list(), do: peer.name
    Enum.find(names, &String.ends_with?(sent, File.read!(Peer.key_path(&1))))
  end

  # The answer to a request takes the place of what the machine said, so that comes first.
  defp says!(name, updates) do
    server = Ontic.Env.get(:updates_everywhere)
    assert eventually(fn -> :sys.get_state(server).tasks == %{} end)
    Store.update(name, &put_in(&1.snapshot["updates"], json(updates)))
    changed(name)
  end

  defp is!(name, status) do
    Store.update(name, &%{&1 | status: status})
    changed(name)
  end

  defp changed(name),
    do: Phoenix.PubSub.broadcast(Ontic.PubSub, Peer.topic(), {:fleet_changed, name, :snapshot})

  defp json(updates), do: updates |> Jason.encode!() |> Jason.decode!()

  defp there(version, more \\ %{}) do
    build = %{runs: %{version: version, commit: "b"}, automatic: "on"}
    Map.merge(Map.merge(build, %{everywhere: %{}}), more)
  end

  defp ran, do: put_in(UpdaterStub.installed().runs.version, "0.2.51")

  defp older(status), do: "0.2.50" |> there(status) |> Map.delete(:everywhere)

  defp stage(state, name), do: Enum.find(state.machines, &(&1.name == name)).stage
  defp me, do: Instances.name()

  defp shows!(fun) do
    assert eventually(fn -> fun.(Everywhere.state()) end), inspect(Everywhere.state())
    Everywhere.state()
  end

  defp tap! do
    seen = shows!(&(&1.show == :offer))
    assert {:ok, state} = Everywhere.update_all(seen)
    state
  end

  test "one tap updates three machines, and this one goes last", %{dir: dir} do
    link!("annex", there("0.2.50"))
    link!("shed", there("0.2.50"))
    link!("loft", there("0.2.51"))
    UpdaterStub.everywhere!()

    seen = shows!(&(&1.show == :offer and length(&1.machines) == 4))
    assert %{version: "0.2.51", total: 3, changes: [%{files: @files}]} = seen
    assert stage(seen, "loft") == :current

    UpdaterStub.says!(dir, "approve", UpdaterStub.quiet())
    UpdaterStub.says!(dir, "restart", ran())
    assert %{show: :going, done: 0, total: 3} = tap!()

    for name <- ["annex", "shed"] do
      assert_receive {:asked, ^name, %{"ask" => "update", "version" => "0.2.51"} = asked}, 2_000
      assert asked["changes"] == [%{"commit" => UpdaterStub.commit(), "files" => @files}]
    end

    says!("annex", there("0.2.51"))
    state = shows!(&(&1.done == 1))
    assert stage(state, me()) == :next
    assert UpdaterStub.asked(dir) == []

    says!("shed", there("0.2.51"))
    # It waits for its agents until the owner taps Now.
    state = shows!(fn state -> Enum.any?(state.machines, & &1.quiet?) end)

    assert %{stage: :updating, why: "Waits for " <> _} =
             Enum.find(state.machines, &(&1.peer == nil))

    assert UpdaterStub.asked(dir) == ["approve " <> UpdaterStub.commit()]

    assert {:ok, %{show: :going}} = Everywhere.now()
    assert %{done: 3, total: 3, version: "0.2.51"} = shows!(&(&1.show == :done))
    assert UpdaterStub.asked(dir) == ["approve " <> UpdaterStub.commit(), "restart"]
    refute_received {:asked, _name, _again}
  end

  test "Now reaches a linked machine that waits, which keeps nobody else waiting", %{dir: dir} do
    link!("annex", there("0.2.50"))
    UpdaterStub.everywhere!()
    UpdaterStub.says!(dir, "approve", ran())
    tap!()
    assert_receive {:asked, "annex", %{"ask" => "update", "now" => false}}, 2_000

    waits = %{version: "0.2.51", stage: "updating", why: nil}

    says!(
      "annex",
      there("0.2.50", Map.merge(UpdaterStub.quiet(), %{everywhere: waits, agents: 2}))
    )

    state = shows!(&(stage(&1, me()) == :done))
    assert %{show: :going, machines: machines} = state

    assert %{quiet?: true, why: "Waits for 2 agents to pause, at most 30 minutes from the tap."} =
             Enum.find(machines, & &1.peer)

    assert {:ok, _state} = Everywhere.now()
    assert_receive {:asked, "annex", %{"ask" => "update", "now" => true}}, 2_000
    assert %{show: :going} = shows!(fn state -> not Enum.any?(state.machines, & &1.quiet?) end)
  end

  test "a machine that is off takes the build when it is back, also after a restart here", c do
    link!("annex", there("0.2.50"))
    is!("annex", :offline)
    first = UpdaterStub.everywhere!(:first)
    UpdaterStub.says!(c.dir, "approve", ran())
    tap!()

    state = shows!(&(&1.show == :stopped))
    assert %{stage: :offline, asked?: true} = Enum.find(state.machines, & &1.peer)
    refute_received {:asked, _name, _body}

    ref = Process.monitor(first)
    stop_supervised!(:first)
    assert_receive {:DOWN, ^ref, _, _, _}
    UpdaterStub.everywhere!()
    is!("annex", :online)

    assert_receive {:asked, "annex", %{"ask" => "update", "version" => "0.2.51"}}, 2_000
    says!("annex", there("0.2.51"))
    shows!(&(&1.show == :done))
  end

  test "a machine that is off keeps its update when a card updates another one to a newer build",
       c do
    link!("annex", there("0.2.50"))
    is!("annex", :offline)
    UpdaterStub.everywhere!()
    UpdaterStub.says!(c.dir, "approve", ran())
    tap!()
    shows!(&(&1.show == :stopped))

    ready = %{waiting: %{why: "ready", text: "0.2.52 is ready to install."}}
    link!("shed", there("0.2.51", ready))
    changed("shed")
    seen = shows!(&(&1.show == :offer and &1.version == "0.2.52"))

    # A card hands over only the machines it names (`Ontic.Cards.Act.UpdateMachines`).
    card = %{seen | machines: Enum.filter(seen.machines, &(&1.name == "shed"))}
    assert {:ok, _state} = Everywhere.update_all(card)
    assert_receive {:asked, "shed", %{"ask" => "update", "version" => "0.2.52"}}, 2_000

    is!("annex", :online)
    assert_receive {:asked, "annex", %{"ask" => "update", "version" => "0.2.52"} = asked}, 2_000
    assert [%{"files" => @files}] = asked["changes"]
  end

  test "a machine that looks online and does not answer is asked again after a pause", c do
    test = self()

    FleetStub.online!("annex", %{"updates" => json(there("0.2.50"))}, fn conn ->
      if conn.request_path == "/peer/v1/operator/updates", do: send(test, :asked)
      conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{})
    end)

    server = UpdaterStub.everywhere!()
    UpdaterStub.says!(c.dir, "approve", ran())
    tap!()
    assert_receive :asked, 2_000

    # News of it does not bring the next ask forward.
    changed("annex")
    refute_receive :asked, 400
    assert [%{ended_at: nil}] = Repo.all(Wish)

    # The next one comes by itself, and the pause after it is longer.
    paused = fn -> :sys.get_state(server).paused["annex"] end
    assert {1, first} = paused.()
    now = System.monotonic_time(:millisecond)
    :sys.replace_state(server, &put_in(&1.paused["annex"], {1, now}))
    changed("annex")
    assert_receive :asked, 2_000
    assert eventually(fn -> match?({2, _until}, paused.()) end)
    assert elem(paused.(), 1) > first

    # Once it was away, it is asked as soon as it is back.
    is!("annex", :offline)
    assert eventually(fn -> paused.() == nil end)
    is!("annex", :online)
    assert_receive :asked, 2_000

    # A tap waits for no pause either.
    assert eventually(fn -> paused.() != nil end)
    assert {:ok, _state} = Everywhere.retry("annex")
    assert_receive :asked, 2_000
  end

  test "with only machines that are off there is no button until one is back", %{dir: dir} do
    UpdaterStub.says!(dir, "status", ran())
    Machine.ask()
    assert eventually(fn -> Machine.status().runs.version == "0.2.51" end)
    link!("annex", there("0.2.50"))
    is!("annex", :offline)
    UpdaterStub.everywhere!()
    assert %{show: nil} = shows!(&(length(&1.machines) == 2))
    is!("annex", :online)
    assert %{show: :offer, total: 1} = shows!(&(&1.show == :offer))
  end

  test "a machine that fails is named with its reason, and Retry asks it alone", %{dir: dir} do
    UpdaterStub.says!(dir, "approve", ran())
    link!("annex", there("0.2.50"))
    UpdaterStub.everywhere!()
    tap!()
    assert_receive {:asked, "annex", _body}, 2_000

    here = %{version: "0.2.51", stage: "failed", why: "0.2.51 did not answer."}
    says!("annex", there("0.2.50", %{everywhere: here}))
    state = shows!(&(&1.show == :stopped and stage(&1, me()) == :done))
    assert %{stage: :failed, why: "0.2.51 did not answer."} = Enum.find(state.machines, & &1.peer)

    assert {:ok, %{show: :going}} = Everywhere.retry("annex")
    assert_receive {:asked, "annex", %{"ask" => "update"}}, 2_000
    assert {:error, _words} = Everywhere.retry("nobody")
  end

  test "a machine without a build for its system hides no newer one from the others", %{dir: dir} do
    link!("annex", there("0.2.50"))
    UpdaterStub.everywhere!()
    UpdaterStub.says!(dir, "approve", ran())
    tap!()
    assert_receive {:asked, "annex", %{"version" => "0.2.51"}}, 2_000

    why = "0.2.51 is not out for Intel Macs yet."
    waits = %{version: "0.2.51", stage: "updating", why: why}
    says!("annex", there("0.2.50", %{everywhere: waits}))
    state = shows!(&(stage(&1, me()) == :done))
    assert %{show: :going, done: 1, total: 2} = state
    assert %{stage: :updating, why: ^why} = Enum.find(state.machines, & &1.peer)

    newer = %{waiting: %{why: "ready", text: "0.2.52 is ready to install."}}
    link!("shed", there("0.2.51", newer))
    changed("shed")
    assert %{version: "0.2.52"} = shows!(&(&1.show == :offer))
    tap!()
    assert_receive {:asked, "annex", %{"version" => "0.2.52"}}, 2_000
  end

  test "an update that failed without a tap shows until Retry", %{dir: dir} do
    skipped = %{waiting: %{why: "skipped", text: "0.2.51 is skipped: it did not start."}}
    UpdaterStub.says!(dir, "status", Map.merge(UpdaterStub.failure(), skipped))
    Machine.ask()
    assert eventually(fn -> match?(%{ok: false}, Machine.status().last) end)
    UpdaterStub.everywhere!()

    assert %{version: "0.2.51", machines: [%{stage: :failed, why: "0.2.51 did not" <> _}]} =
             shows!(&(&1.show == :stopped))

    UpdaterStub.says!(dir, "now", ran())
    assert {:ok, %{show: :going}} = Everywhere.retry(me())
    shows!(&(&1.show == :done))
  end

  test "a build that failed here is not tried again for a plain ask, only for Retry here", %{
    dir: dir
  } do
    link!("annex", there("0.2.50"))
    UpdaterStub.says!(dir, "approve", UpdaterStub.failure())
    UpdaterStub.says!(dir, "now", ran())
    Machine.ask()
    UpdaterStub.everywhere!()
    shows!(&(&1.show == :offer))
    changes = [%{"commit" => UpdaterStub.commit(), "files" => @files}]

    take =
      &Everywhere.take("annex", %{version: &1, changes: changes, now: false, retry: nil}, :owner)

    once = ["approve " <> UpdaterStub.commit()]

    assert take.("0.2.51") == :ok
    assert eventually(fn -> Everywhere.here()["stage"] == "failed" end)
    assert {:error, {:refused, why}} = take.("0.2.51")
    assert why == "0.2.51 did not answer, so 0.2.50 runs again. It waits for a newer build."

    # Some minutes later its updater says that it skips the build.
    skipped = %{waiting: %{why: "skipped", text: "0.2.51 is skipped: it did not start."}}
    UpdaterStub.says!(dir, "status", Map.merge(UpdaterStub.failure(), skipped))
    Machine.ask()
    assert eventually(fn -> match?(%{why: :skipped}, Machine.status().waiting) end)
    assert {:error, {:refused, ^why}} = take.("0.2.51")
    shows!(&Enum.any?(&1.machines, fn machine -> machine.peer == nil and machine.why == why end))
    assert UpdaterStub.asked(dir) == once

    # This machine goes after the others, so annex is through first.
    says!("annex", there("0.2.51"))
    assert {:ok, _state} = Everywhere.retry(me())
    assert eventually(fn -> UpdaterStub.asked(dir) == once ++ ["now"] end)
  end

  test "after a build that failed here a linked machine can ask for a newer one", %{dir: dir} do
    link!("annex", there("0.2.50"))
    skipped = %{waiting: %{why: "skipped", text: "0.2.51 is skipped: it did not start."}}
    UpdaterStub.says!(dir, "status", Map.merge(UpdaterStub.failure(), skipped))
    Machine.ask()
    assert eventually(fn -> match?(%{why: :skipped}, Machine.status().waiting) end)
    UpdaterStub.everywhere!()

    assert Everywhere.take(
             "annex",
             %{version: "0.2.52", changes: [], now: false, retry: nil},
             :owner
           ) == :ok

    assert eventually(fn -> UpdaterStub.asked(dir) == ["now"] end)
  end

  test "Retry on a linked machine tries the failed build once, also when its ask comes again", %{
    dir: dir
  } do
    link!("annex", there("0.2.50"))
    failed = Map.merge(UpdaterStub.failure(), skipped())
    UpdaterStub.says!(dir, "status", failed)
    # Each try fails, at a time of its own.
    UpdaterStub.says!(dir, "now", put_in(failed.last.at, "2026-12-20T10:00:00Z"))
    Machine.ask()
    assert eventually(fn -> match?(%{why: :skipped}, Machine.status().waiting) end)
    UpdaterStub.everywhere!()

    ask = %{version: "0.2.51", changes: [], now: false, retry: nil}
    take = &Everywhere.take("annex", %{ask | retry: &1}, :owner)
    {tap, next} = {Ecto.UUID.generate(), Ecto.UUID.generate()}
    assert {:error, {:refused, _why}} = take.(nil)
    assert UpdaterStub.asked(dir) == []

    assert take.(tap) == :ok
    assert eventually(fn -> Everywhere.here()["stage"] == "failed" end)
    assert UpdaterStub.asked(dir) == ["now"]

    # Its answer was lost, so the same ask comes again.
    assert {:error, {:refused, "0.2.51 did not answer" <> _}} = take.(tap)
    assert {:error, {:refused, _why}} = take.(nil)
    assert UpdaterStub.asked(dir) == ["now"]

    # Another tap is another try, and the first one stays known.
    UpdaterStub.says!(dir, "now", put_in(failed.last.at, "2026-12-20T11:00:00Z"))
    assert take.(next) == :ok
    assert eventually(fn -> UpdaterStub.asked(dir) == ["now", "now"] end)
    assert eventually(fn -> Everywhere.here()["stage"] == "failed" end)
    assert {:error, {:refused, _why}} = take.(tap)
    assert UpdaterStub.asked(dir) == ["now", "now"]
  end

  test "only Retry marks its ask, and the ask that Ontic repeats has the same mark", c do
    test = self()

    FleetStub.online!("annex", %{"updates" => json(there("0.2.50"))}, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      if conn.request_path =~ "operator/updates", do: send(test, {:body, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{})
    end)

    server = UpdaterStub.everywhere!()
    UpdaterStub.says!(c.dir, "approve", ran())
    tap!()
    assert_receive {:body, %{"ask" => "update"} = plain}, 2_000
    refute is_map_key(plain, "retry")
    assert eventually(fn -> :sys.get_state(server).paused["annex"] != nil end)

    assert {:ok, _state} = Everywhere.retry("annex")
    assert_receive {:body, %{"retry" => "" <> _ = tap}}, 2_000
    assert eventually(fn -> :sys.get_state(server).paused["annex"] != nil end)
    now = System.monotonic_time(:millisecond)
    :sys.replace_state(server, &put_in(&1.paused["annex"], {1, now}))
    changed("annex")
    assert_receive {:body, %{"retry" => ^tap}}, 2_000
  end

  defp skipped,
    do: %{waiting: %{why: "skipped", text: "0.2.51 is skipped: it did not start."}}

  test "what was dismissed stays away, also after a restart, until a newer version or a tap", c do
    skipped = &%{waiting: %{why: "skipped", version: &1}}
    failed = &UpdaterStub.says!(c.dir, "status", Map.merge(UpdaterStub.failure(), skipped.(&1)))
    failed.("0.2.51")
    Machine.ask()
    UpdaterStub.everywhere!(:first)
    shows!(&(&1.show == :stopped and &1.version == "0.2.51"))

    Everywhere.dismiss("0.2.51")
    assert_receive {:update_everywhere, %{show: nil}}
    assert Everywhere.state().show == nil

    ref = Process.monitor(Ontic.Env.get(:updates_everywhere))
    stop_supervised!(:first)
    assert_receive {:DOWN, ^ref, _, _, _}
    UpdaterStub.everywhere!()
    shows!(&(&1.version == "0.2.51" and &1.show == nil))

    failed.("0.2.52")
    Machine.ask()
    shows!(&(&1.show == :stopped and &1.version == "0.2.52"))

    # Another tap is another answer.
    Everywhere.dismiss("0.2.52")
    assert Everywhere.state().show == nil
    UpdaterStub.says!(c.dir, "now", %{work: "installing"})
    assert {:ok, %{show: :going}} = Everywhere.retry(me())
    server = Ontic.Env.get(:updates_everywhere)
    assert eventually(fn -> :sys.get_state(server).tasks == %{} end)
  end

  test "an update that was taken goes on when its status cannot be read", %{dir: dir} do
    UpdaterStub.everywhere!()
    UpdaterStub.says!(dir, "approve", ran())
    UpdaterStub.breaks!(dir)
    tap!()
    assert eventually(fn -> UpdaterStub.asked(dir) == ["approve " <> UpdaterStub.commit()] end)
    server = Ontic.Env.get(:updates_everywhere)
    assert eventually(fn -> :sys.get_state(server).tasks == %{} end)
    assert %{show: :going} = Everywhere.state()

    UpdaterStub.mends!(dir)
    Machine.ask()
    shows!(&(&1.show == :done))
  end

  test "two pages tap at once and every machine is asked once", %{dir: dir} do
    link!("annex", there("0.2.50"))
    UpdaterStub.everywhere!()
    seen = shows!(&(&1.show == :offer))
    taps = for _page <- 1..2, do: Task.async(fn -> Everywhere.update_all(seen) end)
    assert [{:ok, %{show: :going}}, {:ok, %{show: :going}}] = Task.await_many(taps)

    assert_receive {:asked, "annex", _body}, 2_000
    refute_receive {:asked, "annex", _body}, 300
    assert [%{version: "0.2.51", ended_at: nil}] = Repo.all(Wish)
    assert UpdaterStub.asked(dir) == []
  end

  test "a machine on an older Ontic is asked step by step, and one that takes none is named", c do
    UpdaterStub.says!(c.dir, "approve", ran())
    link!("annex", older(UpdaterStub.approval()))
    link!("shed", older(%{}))
    Store.update("shed", &put_in(&1.snapshot["capabilities"], %{"updates" => false}))
    UpdaterStub.everywhere!()
    tap!()

    commit = UpdaterStub.commit()
    assert_receive {:asked, "annex", %{"ask" => "approve", "commit" => ^commit}}, 2_000
    says!("annex", older(UpdaterStub.quiet()))
    shows!(fn state -> Enum.any?(state.machines, &(&1.peer && &1.quiet?)) end)
    assert {:ok, _state} = Everywhere.now()
    assert_receive {:asked, "annex", %{"ask" => "restart"}}, 2_000
    says!("annex", older(ran()))

    state = shows!(&(&1.show == :stopped))
    assert stage(state, "annex") == :done
    assert %{stage: :by_hand, why: "Approve updates on shed."} = List.last(state.machines)
    refute_received {:asked, "shed", _body}
  end

  test "a machine that another one asked goes at once", %{dir: dir} do
    link!("annex", there("0.2.50"))
    UpdaterStub.everywhere!()
    shows!(&(&1.show == :offer))
    UpdaterStub.says!(dir, "approve", UpdaterStub.failure())
    changes = [%{"commit" => UpdaterStub.commit(), "files" => @files}]

    seen = %{version: "0.2.51", changes: changes, now: false, retry: nil}
    assert Everywhere.take("annex", seen, :owner) == :ok

    assert eventually(fn -> Everywhere.here()["stage"] == "failed" end)
    assert UpdaterStub.asked(dir) == ["approve " <> UpdaterStub.commit()]
    assert %{"version" => "0.2.51", "why" => "0.2.51 did not" <> _} = Everywhere.here()
    # The machine that asked goes last, by itself.
    refute_received {:asked, "annex", _body}
  end

  test "a machine looks when nobody did for ten minutes, or when another one knows more", c do
    UpdaterStub.says!(c.dir, "status", %{})
    Machine.ask()
    assert eventually(fn -> Machine.status().waiting == nil end)
    server = UpdaterStub.everywhere!()
    send(server, :tick)
    # A start is no look.
    assert %{"looked" => nil} = Everywhere.here()
    assert UpdaterStub.asked(c.dir) == []

    before = DateTime.add(DateTime.utc_now(), -10, :minute)
    :sys.replace_state(server, &%{&1 | looked: before})
    now = DateTime.to_iso8601(DateTime.utc_now())
    link!("annex", there("0.2.50", %{everywhere: %{looked: now}}))
    send(server, :tick)
    Everywhere.state()
    assert UpdaterStub.asked(c.dir) == []

    says!("annex", there("0.2.51", %{everywhere: %{looked: now}}))
    send(server, :tick)
    assert eventually(fn -> UpdaterStub.asked(c.dir) == ["check"] end)
    send(server, :tick)
    Everywhere.state()
    assert UpdaterStub.asked(c.dir) == ["check"]
  end

  test "news of another machine does not put off the next look" do
    link!("annex", there("0.2.50"))
    server = UpdaterStub.everywhere!()
    shows!(&(&1.show == :offer))
    timer = :sys.get_state(server).timer
    changed("annex")
    assert eventually(fn -> :sys.get_state(server).soon == nil end)
    assert :sys.get_state(server).timer == timer
  end

  defp publishes!(dir) do
    builds =
      for n <- 53..49//-1 do
        change = %{group: "New", text: "Change #{n}", url: "https://github.com/a"}
        %{version: "0.2.#{n}", at: nil, changes: [change]}
      end

    File.write!(Path.join(dir, "nightlies.json"), Jason.encode!(builds))
  end

  test "what is new goes from the build here to the one on offer, not from a machine further behind",
       %{dir: dir} do
    publishes!(dir)
    link!("annex", there("0.2.48"))
    UpdaterStub.everywhere!()

    assert %{version: "0.2.51", news: ["Change 51"]} =
             shows!(&(&1.show == :offer and length(&1.machines) == 2))

    link!("shed", there("0.2.53"))
    changed("shed")
    assert %{news: ["Change 53", "Change 52", "Change 51"]} = shows!(&(&1.version == "0.2.53"))
  end

  test "a newer build on offer shows its own news while the update before it is still open", c do
    publishes!(c.dir)
    link!("annex", there("0.2.50"))
    UpdaterStub.everywhere!()
    UpdaterStub.says!(c.dir, "approve", ran())
    tap!()
    here = %{version: "0.2.51", stage: "failed", why: "0.2.51 did not answer."}
    says!("annex", there("0.2.50", %{everywhere: here}))

    assert %{version: "0.2.51", news: ["Change 51"]} =
             shows!(&(&1.show == :stopped and stage(&1, me()) == :done))

    link!(
      "shed",
      there("0.2.51", %{waiting: %{why: "ready", text: "0.2.52 is ready to install."}})
    )

    changed("shed")
    assert %{version: "0.2.52", news: ["Change 52"]} = shows!(&(&1.show == :offer))
    assert [%{version: "0.2.51", ended_at: nil}] = Repo.all(Wish)
  end

  @tag spec: "ontic.web.shell.req.update_from_card"
  test "it says which machines its Update covers, and none that only connects here" do
    UpdaterStub.everywhere!()
    link!("pine", there("0.2.50"))
    Store.update("pine", &put_in(&1.snapshot["instance_id"], "the-id-of-pine"))

    FleetStub.peer!("cedar", %{
      they_connect: true,
      line: true,
      status: :online,
      snapshot: %{"instance_id" => "the-id-of-cedar", "updates" => json(there("0.2.50"))}
    })

    changed("pine")
    covers = Enum.sort([Instances.local!().id, "the-id-of-pine"])
    assert eventually(fn -> Enum.sort(Everywhere.here()["reaches"] || []) == covers end)
  end
end
