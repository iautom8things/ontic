defmodule Ontic.Projects.AddThereTest do
  # A project that a thread's next machine does not have yet.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :projects
  @moduletag spec: "ontic.runtime.session.req.thread_adds_project"

  alias Ontic.{FleetStub, Instances, Projects, Threads}
  alias Ontic.Jobs.ThreadAway
  alias Ontic.Projects.AddThere

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.seed!()
    oak = %{"slug" => "oak", "name" => "Oak", "domain" => "work", "no_repo" => true}
    odd = %{"slug" => "odd", "name" => "Odd", "domain" => "work"}

    for {name, leads} <- [{"annex", [oak, odd]}, {"barn", []}],
        do: FleetStub.peer!(name, %{status: :online, snapshot: %{"leads" => leads}})

    :ok
  end

  test "a project of a linked machine is set up here, once" do
    assert {:can, how} = AddThere.offer("annex", "oak", Instances.name())
    assert how == how |> Jason.encode!() |> Jason.decode!()
    assert AddThere.run(how, Instances.name(), "a-move") == {:ok, "oak"}
    assert %{name: "Oak", domain: :work} = Projects.get_by_slug("oak")
    assert AddThere.run(how, Instances.name(), "a-move") == {:ok, "oak"}

    # Only a project that is here too can go on to a third machine.
    assert {:cannot, words} = AddThere.offer("annex", "odd", "barn")
    assert words == "Add it from the Ontic of annex or barn."
    assert {:cannot, _unknown} = AddThere.offer("annex", "odd", Instances.name())
  end

  test "when the project cannot be added the thread stays, with the reason" do
    {:can, how} = AddThere.offer("annex", "oak", Instances.name())

    # Another project took the name in between.
    {:ok, _other} =
      Projects.create(:owner, %{name: "Oak", slug: "oak", domain: :work, repo_key: "acme/oak"})

    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, profile: "personal", model: "opus"},
        by: :owner
      )

    move = ThreadAway.id()
    leave = %{move: move, instance: "annex", project: "Oak"}
    {:ok, _thread} = Threads.Away.leave(thread, leave)
    args = %{move: move, slug: thread.id, from: nil, to: nil, project: nil, add: how}

    assert {:cancel, words} = perform_job(ThreadAway, args)
    assert words =~ "has another project with the short name oak"
    assert %{"state" => "failed", "words" => ^words} = Threads.get(thread.id).away
    assert all_enqueued(worker: ThreadAway) == []
  end

  @tag spec: "ontic.agents.project_clone"
  test "the move waits for the clone, and one that is taken back stops it" do
    test = self()

    FleetStub.online!("cabin", Map.put(FleetStub.snapshot(), "leads", []), fn conn ->
      send(test, {:asked, conn.method, conn.request_path})

      Req.Test.json(conn, %{
        "state" => if(conn.method == "GET", do: "clone", else: "cloning")
      })
    end)

    {:ok, project} =
      Projects.create(:owner, %{name: "Payroll", domain: :work, repo_key: "acme/payroll"})

    source = %{"url" => "https://github.com/acme/payroll.git", "bytes" => 1_200_000_000}
    assert {:clone, how} = AddThere.offer(Instances.name(), project.slug, "cabin", source)

    {:ok, thread} =
      Threads.create(project, %{harness: :claude, profile: "work", model: "opus"}, by: :owner)

    move = ThreadAway.id()
    leave = %{move: move, instance: "cabin", project: "Payroll", adds: "repo"}
    {:ok, left} = Threads.Away.leave(thread, leave)
    args = %{move: move, slug: thread.id, from: nil, to: "cabin", project: nil, add: how}

    assert {:snooze, _seconds} = perform_job(ThreadAway, args)
    assert_received {:asked, "POST", "/peer/v1/operator/projects"}
    assert Threads.get(thread.id).away["state"] == "waiting"

    {:ok, _thread} = Threads.Away.stay(left)
    assert {:cancel, _words} = perform_job(ThreadAway, args)
    assert_received {:asked, "DELETE", "/peer/v1/operator/projects/clones/" <> ^move}
    refute_received {:asked, "POST", _path}
  end

  test "a project that was removed after the tap leaves the thread here, with the reason" do
    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, profile: "personal", model: "opus"},
        by: :owner
      )

    move = ThreadAway.id()
    leave = %{move: move, instance: "barn", project: "Elm", adds: "project"}
    {:ok, _thread} = Threads.Away.leave(thread, leave)
    how = %{"own" => "elm", "from" => Instances.name(), "clone" => %{}}
    args = %{move: move, slug: thread.id, from: nil, to: "barn", project: nil, add: how}

    assert {:cancel, words} = perform_job(ThreadAway, args)
    assert words == "The project elm is not on #{Instances.name()} any more."
    assert %{"state" => "failed", "words" => ^words} = Threads.get(thread.id).away
  end

  test "once the project is there, the thread's page says that it moves" do
    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, profile: "personal", model: "opus"},
        by: :owner
      )

    move = ThreadAway.id()

    for {adds, words} <- [
          {"repo", "Copies the repo to barn, then adds Elm and moves there."},
          {"project", "Adds Elm on barn, then moves there."}
        ] do
      leave = %{move: move, instance: "barn", project: "Elm", adds: adds}
      {:ok, left} = Threads.Away.leave(Threads.get(thread.id), leave)
      assert {:leaves, line} = OnticWeb.PlaceMenu.line(left, nil, nil, false)
      assert line =~ words
      {:ok, _thread} = Threads.Away.stay(left)
    end

    {:ok, left} =
      Threads.Away.leave(Threads.get(thread.id), %{
        move: move,
        instance: "barn",
        project: "Elm",
        adds: "repo"
      })

    assert {:ok, %{"title" => _title}} = Threads.Away.pack(left, move)
    away = Threads.get(thread.id)
    assert {:leaving, "Moving to Elm on barn."} = OnticWeb.PlaceMenu.line(away, nil, nil, false)
  end
end
