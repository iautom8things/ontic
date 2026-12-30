defmodule Ontic.OperatorMachineTest do
  # What the Operator reads and ends on its machine, and how agents elsewhere find it. This
  # machine is "homebox", the linked one "annex".
  use Ontic.RuntimeCase, async: true

  @moduletag :agents

  alias Ontic.{Agents, Domains, FakeHarness, FleetStub, HostCatalog, Instances}
  alias Ontic.{Messages, Repo, Schedules, Threads, Tools, ToolsHelpers, UpdaterStub, Watches}
  alias Ontic.Tools.Context
  alias Ontic.Watches.Watch
  alias OnticWeb.Peer.ReadController

  @nobody "No agent or session goes by operator."

  setup do
    FleetStub.use_stub!()
    put_env(Instances.Config, name: "homebox")
    :ok
  end

  defp operator!(attrs \\ %{}), do: ToolsHelpers.session!(Agents.get("operator"), attrs)

  # The machine serves work alone, and its Operator runs on the work login.
  defp work_only! do
    put_env(Instances.Config, name: "homebox", domains: [:work], seed_set: :work)
    agent = Agents.get("operator")
    {:ok, _} = Agents.update(:owner, agent, %{profile: "work"}, agent.version)
    :ok
  end

  defp call(session, tool, args \\ %{}),
    do: session |> Context.for_session() |> Tools.call(tool, args)

  defp link!(domains) do
    FleetStub.write_key!("annex", "work-key", :agent_work)
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp from_annex(text) do
    Messages.receive_remote(%{
      instance: "annex",
      domain: :work,
      message_id: "msg-" <> Ecto.UUID.generate(version: 7),
      to: "operator",
      text: text,
      via: "messages.send",
      sender_session_id: Ecto.UUID.generate(version: 7),
      sender_name: "Bridge PM"
    })
  end

  defp told(focus) do
    snapshot = ReadController.build_snapshot(DateTime.utc_now(), :all, focus)
    snapshot["capabilities"]["operator"]
  end

  defp mounts! do
    for {login, domain} <- [{{:claude, "oak"}, :work}, {{:claude, "fern"}, :personal}],
        do: {:ok, _} = Domains.set_profile_domain(:owner, login, domain)

    HostCatalog.put_for_test(%{
      mounts: [
        %{name: "calendar", profiles: ["claude-fern"]},
        %{name: "search", profiles: nil},
        %{name: "tracker", profiles: ["claude-oak", "claude-fern"]}
      ]
    })
  end

  defp watch!(session, label) do
    {:ok, watch} = Watches.create(session, %{"label" => label, "delay_seconds" => 600})
    watch
  end

  describe "status.machine" do
    @describetag spec: "ontic.tools.status_machine"

    test "names the build, the update that waits, the health and the mounts", %{seeded: s} do
      dir = UpdaterStub.install!(UpdaterStub.approval())
      mounts!()
      assert eventually(fn -> Ontic.Updates.Machine.status() != nil end)

      assert {:ok, read} = call(operator!(), "status.machine")
      assert read.machine == "homebox"
      assert read.runs.version == "0.2.50"
      assert %{why: :approval, version: "0.2.51", files: [_, _]} = read.updates.waiting
      assert %{status: _, failing: _, database: "ok", mcpd: _} = read.health
      refute Map.has_key?(read.health, :readiness)
      assert %{switched_off: false, read: true} = read.mcpd
      assert Enum.map(read.mcpd.mounts, & &1.name) == ~w(calendar search tracker)

      # A read asks the updater for nothing.
      assert UpdaterStub.asked(dir) == []

      assert {:ok, read} = call(ToolsHelpers.session!(s.pm), "status.machine")

      assert read.mcpd.mounts == [
               %{name: "search", profiles: nil},
               %{name: "tracker", profiles: ["claude-oak"]}
             ]
    end

    test "counts no session of the other domain for a work session", %{seeded: s} do
      UpdaterStub.install!(UpdaterStub.quiet())
      assert eventually(fn -> Ontic.Updates.Machine.status() != nil end)

      assert {:ok, %{updates: %{waiting: %{why: :quiet, text: "0.2.52" <> _}}}} =
               call(operator!(), "status.machine")

      pm = ToolsHelpers.session!(s.pm)
      assert {:ok, %{updates: %{waiting: waiting}} = read} = call(pm, "status.machine")
      assert %{why: :quiet, text: nil} = waiting
      refute inspect(read.updates) =~ "agents"
    end

    test "says the build on a machine without an updater" do
      assert {:ok, %{runs: %{version: "" <> _}, updates: %{phase: _, waiting: nil}}} =
               call(operator!(), "status.machine")
    end
  end

  describe "the Operator's address" do
    @describetag spec: "ontic.tools.operator_address"

    test "stands with each machine that a message of the session gets to", %{seeded: s} do
      there = %{"capabilities" => %{"operator" => "operator"}}

      for {name, domains, snapshot} <- [
            {"annex", [:work], there},
            {"minibox", [:work, :personal], there},
            {"oldbox", [:work], %{"capabilities" => %{}}},
            {"oddbox", [:work], %{"capabilities" => %{"operator" => "some/other agent"}}}
          ],
          do:
            FleetStub.peer!(name, %{
              status: :online,
              allowed_domains: domains,
              snapshot: snapshot
            })

      listed = fn session ->
        {:ok, %{instances: rows}} = call(session, "status.instances")
        Map.new(rows, &{&1.name, &1[:operator]})
      end

      all = %{
        "homebox" => "operator",
        "annex" => "annex/operator",
        "minibox" => "minibox/operator",
        "oldbox" => nil,
        "oddbox" => nil
      }

      assert listed.(ToolsHelpers.session!(s.pm)) == all
      # The chief of staff alone writes there as a personal agent.
      assert listed.(ToolsHelpers.session!(s.chief)) == all
      assert listed.(operator!()) == %{all | "annex" => nil}
    end

    test "is told over a link that gets to it, and to no other" do
      assert {told(:all), told(:work), told(:none)} == {"operator", nil, nil}
      work_only!()
      assert {told(:all), told(:work), told(:personal)} == {"operator", "operator", nil}

      agent = Agents.get("operator")
      {:ok, _} = Agents.archive(:owner, agent)
      assert {told(:all), told(:work)} == {nil, nil}
    end
  end

  describe "a watch of another agent" do
    @describetag spec: "ontic.tools.watches"

    test "ends when the Operator cancels it, and the agent that set it hears so", %{
      seeded: s,
      log: log
    } do
      pm = start!(s.pm)
      watch = watch!(Repo.get!(Ontic.Sessions.Session, pm), "Queue check")

      # The chief of staff lists it too and cannot end it.
      assert {:error, _} =
               call(ToolsHelpers.session!(s.chief), "watches.cancel", %{"id" => watch.id})

      assert {:ok, %{status: "cancelled", message: message}} =
               call(operator!(), "watches.cancel", %{"id" => watch.id})

      assert message == "Cancelled the watch Queue check. The agent that set it was told."
      assert %{status: :cancelled, end_reason: :cancelled} = Repo.get!(Watch, watch.id)

      assert eventually(fn ->
               Enum.any?(FakeHarness.prompts(log), fn %{"text" => text} ->
                 text =~ "Ontic Operator" and
                   text =~ "I cancelled your watch \"Queue check\" (#{watch.id})."
               end)
             end)

      # One that has ended is no longer there to cancel.
      assert {:error, _} = call(operator!(), "watches.cancel", %{"id" => watch.id})
    end

    test "ends also when nobody is there to tell, and one the owner set is not called the agent's",
         %{seeded: s} do
      watch = watch!(ToolsHelpers.session!(s.pm), "Queue check")

      for {fields, told} <- [
            {[created_by_agent_id: nil, created_by_session_id: nil],
             "The agent it wakes was told."},
            {[target_id: Ecto.UUID.generate()], "Nobody was there to tell."}
          ] do
        watch =
          watch
          |> Map.merge(%{id: Ecto.UUID.generate(version: 7), dedupe_key: nil})
          |> Ecto.put_meta(state: :built)
          |> struct!(fields)
          |> Repo.insert!()

        assert {:ok, %{message: message}} =
                 call(operator!(), "watches.cancel", %{"id" => watch.id})

        assert message == "Cancelled the watch Queue check. " <> told
        assert Repo.get!(Watch, watch.id).status == :cancelled
      end
    end

    test "stays when a helper of the Operator asks, and its own needs no message", %{seeded: s} do
      theirs = watch!(ToolsHelpers.session!(s.pm), "Queue check")
      operator = operator!()
      helper = operator!(%{kind: :helper, parent_session_id: operator.id})
      assert {:error, _} = call(helper, "watches.cancel", %{"id" => theirs.id})
      assert Repo.get!(Watch, theirs.id).status == :active

      mine = watch!(operator, "Disk")

      assert {:ok, %{message: "Cancelled the watch Disk."}} =
               call(operator, "watches.cancel", %{"id" => mine.id})
    end
  end

  describe "the Operator of a machine for work only" do
    @describetag spec: "ontic.agents.operator_domain"

    setup %{seeded: s} do
      chief = ToolsHelpers.session!(s.chief)
      watch = watch!(chief, "Garden")
      assert watch.domain == :personal

      project = ToolsHelpers.env_project!()
      {:ok, thread} = Threads.create(project, %{title: "Garden plan"}, by: :owner)

      {:ok, schedule} =
        Schedules.create(%{
          "name" => "Garden news",
          "prompt" => "Say what grows.",
          "agent_id" => s.chief.id,
          "project_id" => project.id,
          "cron" => "0 9 * * *"
        })

      mounts!()
      {:ok, watch: watch, thread: thread, schedule: schedule}
    end

    defp seen(session) do
      {:ok, threads} = call(session, "status.threads", %{"status" => "all", "limit" => 50})
      {:ok, watches} = call(session, "watches.list")
      {:ok, routines} = call(session, "routines.list")
      {:ok, machine} = call(session, "status.machine")

      %{
        threads: for(row <- threads.threads, do: row.title),
        watches: for(row <- watches.watches, do: row.label),
        routines: for(row <- routines.routines, do: row.name),
        mounts: for(row <- machine.mcpd.mounts, do: row.name)
      }
    end

    test "reads no personal thread, watch, routine or mount, and ends no personal watch", %{
      watch: watch
    } do
      # The Operator of a machine for both reads them all, so each is there to be seen.
      home = seen(operator!())
      assert "Garden plan" in home.threads
      assert "Garden" in home.watches
      assert "Garden news" in home.routines
      assert "calendar" in home.mounts

      work_only!()
      operator = operator!()
      work = seen(operator)
      refute "Garden plan" in work.threads
      refute "Garden" in work.watches
      refute "Garden news" in work.routines
      refute "calendar" in work.mounts
      assert "tracker" in work.mounts

      assert {:error, _} = call(operator, "watches.cancel", %{"id" => watch.id})
      assert Repo.get!(Watch, watch.id).status == :active
    end

    test "takes a work message over a link for work, and a personal Operator sounds like nobody",
         %{log: log} do
      link!([:work])
      assert {:error, @nobody} = from_annex("Is the update in?")
      assert FakeHarness.starts(log) == []

      work_only!()
      assert {:ok, %{session_id: "" <> _}} = from_annex("Is the update in?")

      assert eventually(fn ->
               Enum.any?(FakeHarness.prompts(log), &(&1["text"] =~ "Is the update in?"))
             end)
    end
  end
end
