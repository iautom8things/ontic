defmodule OnticWeb.Peer.SchedulesControllerTest do
  # What a linked machine reads of the routines and watches here, and what its owner may do
  # with them: only in the domains the link serves, and only what a row shows.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.linked_schedules"

  alias Ontic.{Agents, CommandRoutines, FleetStub, Instances, Projects, Repo, Schedules}
  alias Ontic.{Threads, ToolsHelpers, Watches}
  alias Ontic.CommandRoutines.Run

  setup do
    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    link!(["work"])
    seeded
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp call(method, params \\ %{}, status \\ 200, key \\ "operator"),
    do: ask(method, "", params, status, key)

  defp ask(method, path, params \\ %{}, status \\ 200, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, method, "/peer/v1/operator/schedules" <> path, params)
    |> json_response(status)
  end

  defp tap(kind, id, action, status \\ 200),
    do: call(:post, %{"kind" => kind, "id" => id, "action" => action}, status)

  defp routine!(agent) do
    {:ok, schedule} =
      Schedules.create(%{
        "name" => "Morning brief",
        "prompt" => "The words of the prompt.",
        "agent_id" => agent.id,
        "cron" => "30 8 * * 1-5"
      })

    schedule
  end

  defp command!(domain) do
    {:ok, routine} =
      CommandRoutines.create(%{
        "name" => "Nightly #{domain}",
        "script" => "make the-script",
        "cron" => "47 4 * * *",
        "domain" => domain
      })

    routine
  end

  defp watch!(agent, domain, fields \\ %{}) do
    %Watches.Watch{
      kind: :interval,
      status: :active,
      domain: domain,
      target_type: :agent,
      target_id: agent.id,
      label: "Look at the deploy",
      prompt: "The words of the prompt.",
      interval_seconds: 3600,
      next_run_at: DateTime.add(DateTime.utc_now(), 3600)
    }
    |> Map.merge(fields)
    |> Repo.insert!()
  end

  test "it answers what a row shows, of the domains the link serves", %{pm: pm} do
    schedule = routine!(pm)
    work = command!("work")
    command!("personal")
    watch = watch!(pm, :work)
    {_project, home} = lead!("Shedrow", :personal)
    watch!(home, :work)

    Repo.insert!(%Run{
      routine_id: work.id,
      trigger: "scheduled",
      name: work.name,
      script: work.script,
      folder: "~",
      time_limit_minutes: 10,
      started_at: DateTime.utc_now(),
      finished_at: DateTime.utc_now(),
      outcome: "ok",
      result: "All green\nand the rest"
    })

    answer = call(:get)
    assert [%{"schedule" => %{"id" => id}, "agent" => agent}] = answer["routines"]
    assert {id, agent} == {schedule.id, pm.name}
    assert [%{"command" => %{"name" => "Nightly work"}, "run" => run}] = answer["commands"]
    assert run["result"] == "All green"
    assert [%{"watch" => %{"id" => id}, "name" => _name}] = answer["watches"]
    assert id == watch.id

    text = Jason.encode!(answer)
    refute text =~ "The words of the prompt"
    refute text =~ "the-script"
  end

  test "the owner there turns a routine off and on, runs it and stops a watch", %{pm: pm} do
    schedule = routine!(pm)
    assert tap("routine", schedule.id, "off") == %{"done" => true}
    refute Schedules.get(schedule.id).enabled
    tap("routine", schedule.id, "on")
    assert Schedules.get(schedule.id).enabled
    tap("routine", schedule.id, "run")

    assert Enum.any?(
             Repo.all(Oban.Job),
             &match?(%{"trigger" => "manual", "schedule_id" => _}, &1.args)
           )

    command = command!("work")
    tap("command", command.id, "off")
    assert %{enabled: false, paused_by: "owner"} = CommandRoutines.get(command.id)

    watch = watch!(pm, :work)
    tap("watch", watch.id, "stop")
    assert Repo.reload!(watch).status == :cancelled
    assert %{"error" => "That is not there any more."} = tap("watch", watch.id, "stop", 422)
    assert %{"error" => _why} = tap("routine", schedule.id, "delete", 422)
  end

  # Both projects run on the work login, whose domain the rows keep.
  defp lead!(name, domain) do
    slug = String.downcase(name)
    attrs = %{name: name, slug: slug, domain: domain, repo_key: "owner/" <> slug}
    {:ok, project} = Projects.create(:owner, attrs)

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name <> " PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    {project, agent}
  end

  test "the project counts before the login, and what has no domain is not shared" do
    {project, home} = lead!("Shedrow", :personal)
    {_project, work} = lead!("Millbrook", :work)
    chief = Agents.get("chief-of-staff")

    {:ok, thread} = Threads.create(project, %{title: "Shedrow plan"}, by: :owner)
    hidden = watch!(home, :work)
    in_thread = watch!(home, :work, %{target_type: :thread, target_id: thread.id})
    own = watch!(chief, :work)
    seen = watch!(work, :work)
    routine = routine!(chief)
    stale = home |> routine!() |> Ecto.Changeset.change(domain: :work) |> Repo.update!()

    ids = fn answer -> for %{"watch" => %{"id" => id}} <- answer["watches"], do: id end
    answer = call(:get)
    assert ids.(answer) == [seen.id]
    assert answer["routines"] == []
    assert [%{"project" => %{"slug" => "millbrook", "name" => "Millbrook"}}] = answer["watches"]
    refute Jason.encode!(answer) =~ "Shedrow"

    for watch <- [hidden, in_thread, own], do: tap("watch", watch.id, "stop", 422)
    for schedule <- [routine, stale], do: tap("routine", schedule.id, "off", 422)
    assert Repo.reload!(hidden).status == :active
    assert Schedules.get(stale.id).enabled

    # A link with both domains has them all, each under the domain it is in.
    link!(["work", "personal"])
    answer = call(:get)
    assert Enum.sort(ids.(answer)) == Enum.sort([hidden.id, in_thread.id, own.id, seen.id])
    assert %{"watch" => row} = Enum.find(answer["watches"], &(&1["watch"]["id"] == hidden.id))
    assert row["domain"] == "personal"
  end

  test "a watch names its agent, but not one whose own project the link may not see", %{pm: pm} do
    {project, _work} = lead!("Millbrook", :work)
    {_project, home} = lead!("Shedrow", :personal)
    {:ok, thread} = Threads.create(project, %{title: "Fence plan"}, by: :owner)

    watch!(pm, :work)
    strange = %{target_type: :thread, target_id: thread.id}
    watch!(home, :work, strange)
    thread |> Ecto.Changeset.change(agent_id: home.id) |> Repo.update!()

    agents = fn -> for row <- call(:get)["watches"], do: row["agent"] end
    named = %{"slug" => pm.slug, "name" => pm.name}
    assert Enum.sort(agents.()) == Enum.sort([nil, named])

    link!(["work", "personal"])
    assert %{"slug" => home.slug, "name" => home.name} in agents.()
  end

  test "a command names who stopped or paused it, but not an agent the link may not see", %{
    pm: pm
  } do
    {_project, home} = lead!("Shedrow", :personal)

    commands =
      for agent <- [home, pm] do
        command = command!("work")
        command |> Ecto.Changeset.change(enabled: false, paused_by: agent.slug) |> Repo.update!()

        Repo.insert!(%Run{
          routine_id: command.id,
          trigger: "scheduled",
          name: command.name,
          script: command.script,
          folder: "~",
          time_limit_minutes: 10,
          started_at: DateTime.utc_now(),
          finished_at: DateTime.utc_now(),
          outcome: "stopped",
          stopped_by: agent.slug,
          reason: "Stopped by #{agent.name}."
        })

        command.id
      end

    said = fn ->
      answer = call(:get)
      by_id = Map.new(answer["commands"], &{&1["command"]["id"], &1})
      rows = for id <- commands, row = by_id[id], do: [row["run"]["reason"], row["paused_by"]]
      {rows, Jason.encode!(answer)}
    end

    seen = ["Stopped by #{pm.name}.", pm.name]
    {rows, text} = said.()
    assert rows == [["Stopped by an agent.", "another agent"], seen]
    for name <- [home.name, home.slug], do: refute(text =~ name)

    link!(["work", "personal"])
    assert {rows, _text} = said.()
    assert rows == [["Stopped by #{home.name}.", home.name], seen]
  end

  test "a row of a domain the link does not serve is not there, and no agent may ask" do
    command = command!("personal")
    {_project, home} = lead!("Shedrow", :personal)
    watch = watch!(home, :work)
    assert %{"error" => "That is not there any more."} = tap("command", command.id, "off", 422)
    assert CommandRoutines.get(command.id).enabled
    tap("watch", watch.id, "stop", 422)
    assert Repo.reload!(watch).status == :active
    call(:get, %{}, 403, "agent_work")
  end

  describe "one thing the owner there opens" do
    test "a routine answers its prompt and its runs", %{pm: pm} do
      schedule = routine!(pm)

      Repo.insert!(%Schedules.Run{
        schedule_id: schedule.id,
        trigger: :manual,
        status: :sent,
        message_id: "routine-1",
        started_at: DateTime.utc_now()
      })

      assert %{"prompt" => "The words of the prompt.", "runs" => [run]} =
               ask(:get, "/routines/" <> schedule.id)

      assert %{"status" => "sent", "trigger" => "manual"} = run

      gone = ask(:get, "/routines/" <> Ecto.UUID.generate(), %{}, 422)
      {_project, home} = lead!("Shedrow", :personal)
      assert ask(:get, "/routines/" <> routine!(home).id, %{}, 422) == gone
      ask(:get, "/routines/" <> schedule.id, %{}, 403, "agent_work")
    end

    test "a command answers its page and its log, with no value of its environment" do
      command = command!("work")
      set = [folder: "/home/me/garden", environment: "COLOR=teal-green\nCI=1"]
      command = command |> Ecto.Changeset.change(set) |> Repo.update!()

      run =
        Repo.insert!(%Run{
          routine_id: command.id,
          trigger: "scheduled",
          name: command.name,
          script: command.script,
          folder: command.folder,
          environment: command.environment,
          time_limit_minutes: 10,
          started_at: DateTime.utc_now()
        })

      dir = CommandRoutines.Exec.dir(run.id, run.attempt)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "output.log"), "one\ntwo\n")

      answer = ask(:get, "/commands/" <> command.id)
      refute inspect(answer) =~ "teal-green"
      refute inspect(answer) =~ "/home/me"
      assert %{"script" => "make the-script", "folder" => "garden"} = answer["routine"]
      assert answer["routine"]["environment"] == "COLOR\nCI"
      assert answer["run"]["environment"] == "COLOR\nCI"
      assert %{"text" => "one\ntwo", "more" => false} = answer["log"]
      assert [%{"id" => id}] = answer["runs"]
      assert id == run.id

      assert %{"gone" => true} =
               ask(:get, "/commands/" <> command.id, %{"run" => Ecto.UUID.generate()})

      gone = ask(:get, "/commands/" <> Ecto.UUID.generate(), %{}, 422)
      private = command!("personal")
      assert ask(:get, "/commands/" <> private.id, %{}, 422) == gone
      ask(:get, "/commands/" <> command.id, %{}, 403, "agent_work")

      link!(["work", "personal"])

      assert %{"routine" => %{"folder" => "/home/me/garden", "environment" => "COLOR\nCI"}} =
               ask(:get, "/commands/" <> command.id)
    end

    test "an agent of a project the link may not see has no name on it" do
      {_project, home} = lead!("Shedrow", :personal)
      command = command!("work")

      Repo.insert!(%Run{
        routine_id: command.id,
        trigger: "agent",
        asked_by_agent_id: home.id,
        name: command.name,
        script: command.script,
        folder: "~",
        time_limit_minutes: 10,
        started_at: DateTime.utc_now(),
        finished_at: DateTime.utc_now(),
        outcome: "stopped",
        stopped_by: home.slug,
        reason: "Stopped by #{home.name}.",
        tell: "failed",
        tell_error: "#{home.name} is away.",
        tell_thread_id: Ecto.UUID.generate()
      })

      answer = ask(:get, "/commands/" <> command.id)
      refute inspect(answer) =~ home.name
      refute inspect(answer) =~ home.slug
      assert %{"tell_thread_id" => nil, "stopped_by" => "agent"} = answer["run"]
      assert [%{"name" => "Another agent"}] = answer["people"]

      link!(["work", "personal"])
      assert inspect(ask(:get, "/commands/" <> command.id)) =~ home.name
    end
  end
end
