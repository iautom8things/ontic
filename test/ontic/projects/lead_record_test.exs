defmodule Ontic.Projects.LeadRecordTest do
  # Two machines and one bare git repository. Each machine has its own state folder and
  # instance id, and both share this test's database.
  use Ontic.DataCase, async: true

  @moduletag :projects

  import Ecto.Query, only: [from: 2]

  alias Ontic.{CommandRoutines, Instances, Paths, Projects, Schedules, ToolsHelpers}
  alias Ontic.CommandRoutines.{Routine, Slots}
  alias Ontic.Jobs.{ScheduleTick, WatchTick}
  alias Ontic.Projects.{Instance, Lead, LeadRecord}
  alias Ontic.Runtime.Inbox
  alias Ontic.Watches.Watch

  setup do
    root = Ontic.TestTmp.dir!("lead-record")
    hub = Path.join(root, "hub.git")
    {_, 0} = System.cmd("git", ["init", "--quiet", "--bare", hub])
    Ontic.TestEnv.put(:host_defaults, Ontic.Compat.HostDefaults)
    Ontic.TestEnv.put(:host_file, %{lead_records: hub})

    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Elm #{u}",
        slug: "elm-#{u}",
        domain: :personal,
        repo_key: "owner/elm-#{u}"
      })

    {:ok, lead} = Lead.ensure(:owner, project)
    session = ToolsHelpers.session!(lead)

    %{
      root: root,
      hub: hub,
      project: Projects.get(project.id, as: :owner),
      lead: lead,
      session: session
    }
  end

  # From here on this test is the machine called name.
  defp on(name, root) do
    roots =
      for key <- ~w(lib state config logs downloads vault)a,
          do: {key, Path.join([root, name, "#{key}"])}

    Ontic.TestEnv.put(Paths, roots)
    Ontic.TestEnv.put(Instances.Config, name: name)

    id = :md5 |> :crypto.hash(name) |> Ecto.UUID.load!()
    Repo.update_all(from(i in Instance, where: i.self), set: [self: false])
    row = %Instance{id: id, name: name, host: name, domains: [:work, :personal], self: true}
    Repo.insert!(row, on_conflict: [set: [self: true]], conflict_target: :id)
  end

  @tag spec: "ontic.agents.lead_record"
  test "the machine that presses first leads, and the one that read before that is told", ctx do
    on("birch", ctx.root)
    assert LeadRecord.place(ctx.project) == :none
    assert :ok = LeadRecord.move(ctx.project, nil, "http://localhost:4858")
    assert {:here, %{move: move}} = LeadRecord.place(ctx.project)

    on("cedar", ctx.root)
    assert LeadRecord.place(ctx.project) == :none
    assert {:error, :changed} = LeadRecord.move(ctx.project, nil, nil)

    assert {:elsewhere, record} = LeadRecord.place(ctx.project)
    assert %{machine: "birch", move: ^move} = record
    assert record.url == "http://localhost:4858/chat/#{ctx.lead.slug}"

    # Now that it saw who leads, the owner's press moves the lead.
    assert :ok = LeadRecord.move(ctx.project, move, nil)
    assert {:here, %{from: "birch"}} = LeadRecord.place(ctx.project)

    on("birch", ctx.root)
    assert :ok = LeadRecord.refresh()
    assert {:elsewhere, %{machine: "cedar"}} = LeadRecord.place(ctx.project)
  end

  @tag spec: "ontic.agents.lead_record"
  test "without the repository nothing moves and the last record counts", ctx do
    on("birch", ctx.root)
    :ok = LeadRecord.move(ctx.project, nil, nil)
    {:here, %{move: move}} = LeadRecord.place(ctx.project)

    File.rename!(ctx.hub, ctx.hub <> ".away")
    assert {:error, :offline} = LeadRecord.refresh()
    assert {:error, :offline} = LeadRecord.move(ctx.project, move, nil)
    assert {:here, %{move: ^move}} = LeadRecord.place(ctx.project)
  end

  @tag spec: "ontic.agents.lead_record"
  test "a host without the setting, and a project without a shared repository, have no record",
       ctx do
    on("birch", ctx.root)
    assert LeadRecord.place(%{ctx.project | repo_key: nil}) == :off
    assert LeadRecord.place(%{ctx.project | repo_key: "/srv/elm"}) == :off

    Ontic.TestEnv.put(:host_file, %{})
    assert LeadRecord.place(ctx.project) == :off
    assert LeadRecord.sync() == :ok
  end

  @tag spec: "ontic.agents.lead_record"
  test "what was set before the move pauses on the other machines, and what came later runs",
       ctx do
    on("birch", ctx.root)
    before = DateTime.add(DateTime.utc_now(), -60)
    :ok = LeadRecord.move(ctx.project, nil, nil)
    assert LeadRecord.paused_by(ctx.project.id, before) == nil

    on("cedar", ctx.root)
    LeadRecord.refresh()
    assert LeadRecord.paused_by(ctx.project.id, before) == "birch"
    assert LeadRecord.paused_by(ctx.project.id, DateTime.add(DateTime.utc_now(), 60)) == nil
    assert LeadRecord.paused_by(nil, before) == nil
  end

  @tag spec: "ontic.agents.lead_record"
  test "the old lead is asked once for a handover, and the new lead gets it once", ctx do
    on("birch", ctx.root)
    :ok = LeadRecord.move(ctx.project, nil, nil)
    {:here, %{move: first}} = LeadRecord.place(ctx.project)

    on("cedar", ctx.root)
    LeadRecord.refresh()
    :ok = LeadRecord.move(ctx.project, first, nil)
    assert List.last(texts(ctx)) =~ "birch led it before. Its handover is missing so far."

    on("birch", ctx.root)
    LeadRecord.sync()
    asked = List.last(texts(ctx))
    assert asked =~ "is led on cedar from now on. Stop planning"
    [file] = Regex.run(~r{\S+/handover-\w+\.md}, asked)
    count = length(texts(ctx))
    LeadRecord.sync()
    assert length(texts(ctx)) == count

    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "Ticket 7 is half done.")
    LeadRecord.sync()

    on("cedar", ctx.root)
    LeadRecord.sync()
    LeadRecord.sync()
    assert [last] = Enum.drop(texts(ctx), count)
    assert last =~ "from birch:\n\nTicket 7 is half done."
    assert {:here, %{handovers: %{"birch" => _}}} = LeadRecord.place(ctx.project)
  end

  @tag spec: "ontic.agents.lead_record"
  test "a routine and a watch of the old lead wait while another machine leads", ctx do
    ToolsHelpers.clean_secrets(ctx)
    on("birch", ctx.root)

    {:ok, routine} =
      Schedules.create(%{
        "name" => "Morning brief",
        "prompt" => "Summarize what changed.",
        "agent_id" => ctx.lead.id,
        "cron" => "30 8 * * *",
        "delivery" => "main_chat"
      })

    now = DateTime.utc_now()

    watch =
      Repo.insert!(%Watch{
        domain: :personal,
        kind: :interval,
        target_type: :agent,
        target_id: ctx.lead.id,
        project_id: ctx.project.id,
        interval_seconds: 60,
        next_run_at: now,
        label: "Checks"
      })

    command =
      Repo.insert!(%Routine{
        name: "Fetch",
        script: "true",
        folder: "/tmp",
        cron: "0 * * * *",
        agent_id: ctx.lead.id,
        project_id: ctx.project.id,
        domain: :personal,
        next_run_at: now
      })

    command = Repo.reload!(command)

    on("cedar", ctx.root)
    :ok = LeadRecord.move(ctx.project, nil, nil)
    on("birch", ctx.root)
    LeadRecord.refresh()

    slot = Schedules.slot(routine.next_run_at)
    assert ScheduleTick.run(routine.id, slot, "scheduled", routine.next_run_at) == :skipped
    assert [%{error: "Paused. The project is led on cedar."}] = Schedules.runs(routine.id)
    assert ScheduleTick.run(routine.id, "manual-" <> Ecto.UUID.generate(), "manual", now) == :sent

    assert Slots.claim(command.id, command.next_run_at, now) == :not_due
    assert DateTime.after?(Repo.reload!(command).next_run_at, now)
    assert CommandRoutines.runs(command.id) == []

    assert Ontic.Context.block(ctx.lead, ctx.project, now) =~ "Led on cedar, not here."

    assert WatchTick.run(watch.id, now) == :deferred
    assert %{status: :active, runs_count: 0} = Repo.reload!(watch)
  end

  # As a project is that was set up by hand: its lead agent is the plain chat agent, and the
  # owner leads it from one thread.
  defp led_by_hand(ctx) do
    plain = Ontic.Agents.get("plain")
    {:ok, _} = Projects.update(:owner, ctx.project, %{lead_agent_id: plain.id})
    project = Projects.get(ctx.project.id, as: :owner)
    {:ok, thread} = Ontic.Threads.create(project, %{title: "Elm lead"})
    {:ok, other} = Ontic.Threads.create(project, %{title: "A job"})
    fields = %{thread_id: thread.id, project_id: project.id}

    %{
      project: project,
      thread: thread,
      other: other,
      session: ToolsHelpers.session!(plain, fields)
    }
  end

  defp sessions, do: Repo.aggregate(Ontic.Sessions.Session, :count)

  @tag spec: "ontic.agents.lead_chat"
  test "the thread the owner leads from takes the lead with its conversation, and nothing starts",
       ctx do
    here = led_by_hand(ctx)
    on("birch", ctx.root)
    count = sessions()

    # The plain agent has no chat of its own, so a move has nowhere to go yet.
    assert Lead.chat(here.project) == nil
    assert {:error, :no_lead_thread} = LeadRecord.move(here.project, nil, nil)
    assert LeadRecord.place(here.project) == :none

    assert :ok = LeadRecord.lead_with(here.thread, "http://localhost:4858")
    assert {:here, record} = LeadRecord.place(here.project)
    assert record.url == "http://localhost:4858/chat/#{here.thread.id}"
    project = Projects.get(here.project.id, as: :owner)
    assert %{name: "Elm lead", target: {:thread, id}} = Lead.chat(project)
    assert id == here.thread.id
    assert [told] = texts(here)
    assert told =~ "You lead #{project.name} on birch from now on, in this conversation"

    # Another machine takes it. The same conversation is told to stop and hands over.
    on("cedar", ctx.root)
    LeadRecord.refresh()
    :ok = LeadRecord.move(project, record.move, nil)
    on("birch", ctx.root)
    LeadRecord.sync()
    assert List.last(texts(here)) =~ "is led on cedar from now on. Stop planning"
    assert sessions() == count

    rows = Ontic.Agents.Presence.threads([Ontic.Agents.get("plain")])
    assert %{lead?: true, leader: "cedar"} = Enum.find(rows, &(&1.slug == here.thread.id))
    assert %{lead?: false} = Enum.find(rows, &(&1.slug == here.other.id))

    # An archived thread leads nothing, and another lead agent starts over.
    {:ok, _} = Ontic.Threads.archive(here.thread)
    assert Lead.chat(project) == nil
    {:ok, _} = Projects.update(:owner, project, %{lead_agent_id: ctx.lead.id})
    assert Projects.get(project.id, as: :owner).lead_thread_id == nil
  end

  @tag spec: "ontic.agents.lead_chat"
  test "a PM's own chat steps aside for a thread, and an unreachable record changes nothing",
       ctx do
    on("birch", ctx.root)
    :ok = LeadRecord.move(ctx.project, nil, nil)
    {:ok, thread} = Ontic.Threads.create(ctx.project, %{title: "Planning"})

    ToolsHelpers.session!(ctx.lead, %{thread_id: thread.id, project_id: ctx.project.id})
    File.rename!(ctx.hub, ctx.hub <> ".away")
    assert {:error, :offline} = LeadRecord.lead_with(thread, nil)
    assert Projects.get(ctx.project.id, as: :owner).lead_thread_id == nil
    File.rename!(ctx.hub <> ".away", ctx.hub)

    assert :ok = LeadRecord.lead_with(thread, nil)
    assert List.last(texts(ctx)) =~ ~s(is led in the thread "Planning" from now on)

    rows = Ontic.Agents.Presence.threads([ctx.lead])
    assert [%{thread_id: id}] = Enum.filter(rows, & &1[:lead?])
    assert id == thread.id
  end

  defp texts(ctx), do: Enum.map(Inbox.waiting(ctx.session.id), & &1.text)
end
