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
    assert AddThere.run(how, Instances.name()) == {:ok, "oak"}
    assert %{name: "Oak", domain: :work} = Projects.get_by_slug("oak")
    assert AddThere.run(how, Instances.name()) == {:ok, "oak"}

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
end
