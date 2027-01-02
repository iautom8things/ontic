defmodule Ontic.Threads.AwayTest do
  # A thread that moves to another machine with its conversation
  # (ontic.runtime.session.req.thread_away), each end on its own.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  alias Ontic.{ClaudeTranscript, FakeHarness, FleetStub, Projects, Repo, Runtime, Threads}
  alias Ontic.Jobs.ThreadAway
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Swarms.{Member, Swarm}
  alias Ontic.Threads.{Away, Place}
  alias Ontic.Usage.Entry

  @at "2026-12-09T09:00:00Z"

  defp thread!(attrs \\ %{}) do
    attrs = Map.merge(%{harness: :claude, profile: "personal", model: "opus"}, attrs)
    {:ok, thread} = Threads.create_standalone(attrs, by: :owner)
    {:ok, thread} = Threads.name_from_message(thread, "Fix the invoice")
    thread
  end

  defp talk!(thread, text \\ "hello") do
    id = start!(thread.agent_id, thread_id: thread.id)
    await_event(id, {:session_started, _})
    say!(id, "m-#{System.unique_integer([:positive])}", text)
    id
  end

  defp file!(records), do: records |> lines() |> write!()
  defp lines(records), do: Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n"))

  defp write!(text) do
    path = Path.join(Ontic.TestTmp.dir!("conversation"), "file")
    File.write!(path, text)
    path
  end

  defp pack(id, fields \\ %{}) do
    Map.merge(
      %{
        "title" => "Fix the invoice",
        "harness" => "claude",
        "model" => "a-model-only-there",
        "effort" => "high",
        "permission" => "ask",
        "leads" => false,
        "session" => %{
          "harness" => "claude",
          "model" => "opus",
          "id" => id,
          "cwd" => "/there/invoices",
          "started_at" => @at,
          "file" => id <> ".jsonl"
        }
      },
      fields
    )
  end

  defp leave!(thread) do
    {:ok, thread} = Away.leave(thread, %{move: ThreadAway.id(), instance: "annex", project: nil})
    thread
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "it arrives once, with its name, its file and the whole conversation", %{log: log} do
    {id, move} = {Ecto.UUID.generate(), ThreadAway.id()}
    file = file!([ClaudeTranscript.prompt("The word is zebra", @at)])
    {:ok, project} = Projects.create(:owner, %{name: "Invoices", domain: :personal})
    pack = pack(id, %{"leads" => true})

    assert {:ok, thread} = Away.arrive(move, pack, project, file, "studio")
    assert {thread.id, thread.title, thread.harness} == {move, "Fix the invoice", :claude}
    assert thread.project_id == project.id
    assert Projects.get(project.id, as: :owner).lead_thread_id == thread.id

    was = Place.last(thread)
    assert %{status: :ended, harness_session_id: ^id, cwd: "/there/invoices"} = was
    assert File.read!(was.pointer["store"]) == File.read!(file)
    assert was.pointer["store"] =~ "/projects/-there-invoices/#{id}.jsonl"
    assert Place.comes(thread) == :all

    assert {:ok, %{id: ^move}} = Away.arrive(move, pack, project, file, "studio")
    assert Repo.aggregate(Session, :count) == 1

    # What was used before the move counts on studio alone: the session here is a new one, and
    # no turn and no use came along.
    refute was.id == id
    assert {Repo.aggregate(Turn, :count), Repo.aggregate(Entry, :count)} == {0, 0}

    new = talk!(thread)
    await_status(new, :idle)
    new = Repo.get!(Session, new)
    assert {new.parent_session_id, new.cwd} == {was.id, thread.folder}
    assert %{"resume" => ^id} = List.last(FakeHarness.starts(log))
    assert %{"text" => text} = List.last(FakeHarness.prompts(log))
    assert text =~ "You now run on the machine #{Ontic.Instances.name()}, no longer on studio."
    assert text =~ "You work in #{thread.folder}."
    assert text =~ "are on studio and did not come along"
    assert [%{came: :all, from: "studio"}] = Threads.moves([was, new])
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "a conversation that comes back grows, and one that went on here stays as it is" do
    id = Ecto.UUID.generate()
    one = [ClaudeTranscript.prompt("one", @at)]
    two = one ++ [ClaudeTranscript.prompt("two", @at)]
    other = one ++ [ClaudeTranscript.prompt("something else", @at)]

    arrive = fn records ->
      {:ok, thread} = Away.arrive(ThreadAway.id(), pack(id), nil, file!(records), "studio")
      Place.last(thread)
    end

    first = arrive.(one)
    assert arrive.(two).pointer["store"] == first.pointer["store"]
    assert File.read!(first.pointer["store"]) == lines(two)

    # The older part of what is here changes nothing.
    assert arrive.(one).harness_session_id == id
    assert File.read!(first.pointer["store"]) == lines(two)

    apart = arrive.(other)
    assert apart.harness_session_id == nil
    assert File.read!(apart.pointer["external_path"]) == lines(other)
    assert File.read!(first.pointer["store"]) == lines(two)
    assert Place.comes(Threads.get(apart.thread_id)) == :summary
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "a Codex conversation with sealed reasoning goes on whole only on its own account" do
    id = Ecto.UUID.generate()
    name = "rollout-2026-12-09T09-00-00-#{id}.jsonl"
    session = %{"harness" => "codex", "id" => id, "cwd" => "/there", "file" => name}
    pack = pack(id, %{"harness" => "codex", "model" => nil, "session" => session})

    sealed = file!([%{type: "reasoning", encrypted_content: "gAAA"}])
    {:ok, thread} = Away.arrive(ThreadAway.id(), pack, nil, sealed, "studio")
    assert Place.last(thread).harness_session_id == nil

    {:ok, thread} = Away.arrive(ThreadAway.id(), pack, nil, file!([%{type: "message"}]), "studio")
    was = Place.last(thread)
    assert was.harness_session_id == id
    assert was.pointer["store"] =~ "/sessions/2026/12/09/" <> name
  end

  @tag spec: ["ontic.runtime.session.req.thread_away", "ontic.harness.codex.req.daybreak"]
  test "Daybreak comes along only where the login here has it for the model" do
    fields = %{"harness" => "codex", "model" => "gpt-6-sol", "access_program" => "daybreakBlue"}
    pack = pack("abc", Map.put(fields, "session", nil))

    {:ok, thread} = Away.arrive(ThreadAway.id(), pack, nil, nil, "studio")
    assert thread.access_program == nil

    models = [%{id: "gpt-6-sol", efforts: ["high"], daybreak: "daybreakBlue"}]
    :ok = Ontic.Harness.Models.Catalog.put_for_test(:codex, thread.profile, models)
    {:ok, thread} = Away.arrive(ThreadAway.id(), pack, nil, nil, "studio")
    assert thread.access_program == "daybreakBlue"
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "names from another machine never leave the store" do
    file = file!([ClaudeTranscript.prompt("one", @at)])

    for {id, name} <- [
          {"../../x", "../../x.jsonl"},
          {"abc", "other.jsonl"},
          {"abc", "../abc.jsonl"}
        ] do
      session = Map.merge(pack("abc")["session"], %{"id" => id, "file" => name})
      pack = pack("abc", %{"session" => session})
      move = ThreadAway.id()

      assert {:error, "The conversation has no plain name."} =
               Away.arrive(move, pack, nil, file, "studio")

      assert Threads.get(move) == nil
    end
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "a program with no file of its own gives a summary for the next session", %{log: log} do
    session = %{
      "harness" => "grok",
      "id" => "g-1",
      "cwd" => "/there",
      "summary" => "The word is zebra"
    }

    pack = pack("x", %{"session" => session})
    assert {:ok, thread} = Away.arrive(ThreadAway.id(), pack, nil, nil, "studio")
    was = Place.last(thread)
    assert was.harness_session_id == nil
    assert Enum.join(Ontic.Context.Handoff.carry(was, was.domain, false), "\n") =~ "zebra"

    # The summary speaks of the old machine, so the first turn names the new one.
    thread |> talk!() |> await_status(:idle)
    assert %{"text" => text} = List.last(FakeHarness.prompts(log))
    assert text =~ "The word is zebra"
    assert text =~ "You now run on the machine #{Ontic.Instances.name()}, no longer on studio."
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "it waits for the turn, ends the session, and links the old thread to the new one" do
    {:ok, project} = Projects.create(:owner, %{name: "Invoices", domain: :personal})
    {:ok, thread} = Threads.attach_project(thread!(), project)
    {:ok, _} = Projects.update(:owner, project, %{lead_thread_id: thread.id})
    id = talk!(thread, "!hang")
    await_status(id, :running)

    thread = leave!(thread)
    move = thread.away["move"]

    assert {:error, "This thread is moving to annex already."} =
             Away.leave(thread, %{move: "x", instance: "attic", project: nil})

    assert {:error, "This thread is moving to annex."} = Place.go(thread, nil, :own)
    assert {:ok, %{"busy" => true}} = Away.pack(thread, move)
    assert %{status: :running} = Runtime.info(id)

    :ok = Runtime.stop_turn(id)
    await_status(id, :idle)

    assert {:ok, %{"title" => "Fix the invoice", "leads" => true} = pack} =
             Away.pack(thread, move)

    assert pack["session"]["cwd"] == Repo.get!(Session, id).cwd
    await_status(id, :ended)

    thread = Threads.get(thread.id)
    assert {:error, "It is on its way to annex already."} = Away.stay(thread)
    assert {:ok, gone} = Away.gone(thread, move, move)
    assert %{"state" => "gone", "slug" => ^move, "instance" => "annex"} = gone.away
    assert Projects.get(project.id, as: :owner).lead_thread_id == nil
    # A message here goes on here, and it can leave again.
    refute Away.moving?(gone)
    assert Place.comes(gone) == :all
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "Stay here takes a waiting move back, and its job ends" do
    thread = leave!(thread!())
    args = %{move: thread.away["move"], slug: thread.id, from: nil, to: "annex", project: nil}
    assert {:ok, %{away: nil}} = Away.stay(thread)
    assert {:cancel, "This move was taken back."} = perform_job(ThreadAway, args)
  end

  @tag spec: "ontic.runtime.session.req.thread_starter"
  test "who started it goes along, with its parent as a conversation of the other machine" do
    {:ok, parent} = Threads.create_standalone(%{harness: :claude, title: "Top"}, by: :owner)
    bind = Ontic.Threads.Starter.agent("Triage", "thread:" <> parent.id)
    attrs = %{harness: :claude, profile: "personal"}
    {:ok, thread} = Threads.create_standalone(attrs, by: :owner, bind: bind)
    wrote = ~U[2026-12-09 09:00:00.000000Z]
    thread = thread |> Ecto.Changeset.change(owner_last_wrote_at: wrote) |> Repo.update!()
    thread = leave!(thread)
    {:ok, pack} = Away.pack(thread, thread.away["move"])
    pack = pack |> Jason.encode!() |> Jason.decode!()

    assert {:ok, there} = Away.arrive(ThreadAway.id(), pack, nil, nil, "studio")

    assert {there.started_by, there.starter_name, there.parent_thread_id} ==
             {:agent, "Triage", nil}

    assert there.opener == "studio:thread:" <> parent.id
    assert there.owner_last_wrote_at == wrote

    # Back on the machine it came from, the parent is a thread of its own again.
    back = Map.put(pack, "opener", Ontic.Instances.name() <> ":thread:" <> parent.id)
    assert {:ok, back} = Away.arrive(ThreadAway.id(), back, nil, nil, "annex")
    assert {back.parent_thread_id, back.opener} == {parent.id, nil}

    # An older Ontic says nothing of it.
    old = Map.drop(pack, ~w(started_by starter_name opener owner_last_wrote_at))
    assert {:ok, old} = Away.arrive(ThreadAway.id(), old, nil, nil, "studio")
    assert old.started_by == :owner and old.owner_last_wrote_at != nil
  end

  @tag spec: "ontic.swarms.follows"
  test "the running swarms it leads go along, each with the machine of its board" do
    thread = thread!()
    await_status(talk!(thread), :idle)

    [here, there, _over] =
      for {home, status} <- [{nil, :running}, {"attic", :running}, {nil, :stopped}] do
        swarm = Repo.insert!(%Swarm{goal: "Ship", domain: :personal, home: home, status: status})
        member = %Member{swarm_id: swarm.id, handle: "coordinator", role: :coordinator}
        Repo.insert!(%{member | target_type: :thread, target_id: thread.id})
        swarm
      end

    thread = leave!(thread)
    {:ok, pack} = Away.pack(thread, thread.away["move"])
    pack = pack |> Jason.encode!() |> Jason.decode!()
    {:ok, came} = Away.arrive(ThreadAway.id(), pack, nil, nil, "studio")

    assert Away.brought_swarm?(came, here.id, "studio")
    assert Away.brought_swarm?(came, there.id, "attic")
    refute Away.brought_swarm?(came, there.id, "studio")
    assert length(Place.last(came).pointer["swarms"]) == 2

    # A machine is known by its id, whatever the one it left calls it.
    Ontic.FleetStub.use_stub!()
    {attic, other} = {Ecto.UUID.generate(), Ecto.UUID.generate()}
    Ontic.FleetStub.peer!("loft", %{snapshot: %{"instance_id" => attic}})
    Ontic.FleetStub.peer!("attic", %{snapshot: %{"instance_id" => other}})
    [home, _there] = Enum.sort_by(pack["swarms"], &(&1["id"] != here.id))
    assert home["home_id"] == Ontic.Instances.local!().id
    named = [home, %{"id" => there.id, "home" => "attic", "home_id" => attic}]
    pack = Map.put(pack, "swarms", named)
    {:ok, came} = Away.arrive(ThreadAway.id(), pack, nil, nil, "studio")
    assert Away.brought_swarm?(came, there.id, "loft")
    refute Away.brought_swarm?(came, there.id, "attic")

    # One that leads none says so, and what is no swarm is left out.
    for swarms <- [[], nil, "x", [%{"id" => "x"}, 1]] do
      pack = Map.put(pack, "swarms", swarms)
      {:ok, came} = Away.arrive(ThreadAway.id(), pack, nil, nil, "studio")
      assert Place.last(came).pointer["swarms"] == []
      refute Away.brought_swarm?(came, here.id, "studio")
    end

    # An older Ontic says nothing of swarms, so the board has to be where the thread came from.
    {:ok, came} = Away.arrive(ThreadAway.id(), Map.delete(pack, "swarms"), nil, nil, "studio")
    assert Away.brought_swarm?(came, here.id, "studio")
    refute Away.brought_swarm?(came, there.id, "attic")
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "a move that no job carries any more is taken back, and still links if it arrives" do
    thread = leave!(thread!())
    move = thread.away["move"]
    assert {:ok, %{"title" => _}} = Away.pack(thread, move)
    moving = Threads.get(thread.id)
    refute Away.stuck?(moving.away)
    assert {:error, "It is on its way" <> _} = Away.stay(moving)

    long_ago = DateTime.add(DateTime.utc_now(), -21, :minute)
    away = Map.put(moving.away, "at", DateTime.to_iso8601(long_ago))
    stuck = moving |> Ecto.Changeset.change(away: away) |> Repo.update!()

    assert {:stuck, "The move to no project on annex stopped. The thread is still here."} =
             OnticWeb.PlaceMenu.line(stuck, nil, nil, false)

    assert {:ok, back} = Away.stay(stuck)
    refute Away.moving?(back)
    assert OnticWeb.PlaceMenu.line(back, nil, nil, false) == nil

    # Its job comes back: it neither hands the thread over nor calls it failed.
    assert {:error, "This move was taken back."} = Away.pack(back, move)
    assert {:error, "This move was taken back."} = Away.failed(back, move, "x")
    assert {:ok, again} = Away.leave(back, %{move: "m", instance: "attic", project: nil})
    assert again.away["instance"] == "attic"

    # Its thread was made before the job ended.
    assert {:ok, gone} = Away.gone(back, move, move)
    assert %{"state" => "gone", "slug" => ^move} = gone.away
  end

  describe "the job" do
    setup do
      FleetStub.use_stub!()
      thread = thread!()
      id = talk!(thread)
      await_status(id, :idle)
      thread = leave!(thread)

      args = %{
        move: thread.away["move"],
        slug: thread.id,
        from: nil,
        to: "annex",
        project: "invoices"
      }

      %{thread: thread, args: args}
    end

    @tag spec: "ontic.runtime.session.req.thread_away"
    test "hands the thread over and links it", %{thread: thread, args: args} do
      test = self()
      move = args.move

      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {conn.method, conn.request_path, Jason.decode!(body)})
        Req.Test.json(conn, %{"slug" => move})
      end)

      assert :ok = perform_job(ThreadAway, args)
      path = "/peer/v1/operator/moves/" <> move
      assert_received {"POST", ^path, %{"project" => "invoices", "pack" => pack, "file" => false}}
      assert pack["harness"] == "claude"
      assert %{"state" => "gone", "slug" => ^move} = Threads.get(thread.id).away
    end

    @tag spec: "ontic.runtime.session.req.thread_away"
    test "leaves the thread here with the reason when that machine refuses", %{
      thread: thread,
      args: args
    } do
      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => "No room here."})
      end)

      assert {:cancel, "No room here."} = perform_job(ThreadAway, args)
      stays = Threads.get(thread.id)
      assert %{"state" => "failed", "words" => "No room here."} = stays.away
      id = talk!(stays)
      await_status(id, :idle)
      assert Repo.get!(Session, id).parent_session_id != nil
    end

    @tag spec: "ontic.runtime.session.req.thread_away"
    test "tries again when that machine does not answer, and says so at last", %{
      thread: thread,
      args: args
    } do
      assert {:error, :offline} = perform_job(ThreadAway, args, attempt: 1)
      assert %{"state" => "moving"} = Threads.get(thread.id).away
      assert {:cancel, "annex did not answer." <> _} = perform_job(ThreadAway, args, attempt: 5)
      assert %{"state" => "failed"} = Threads.get(thread.id).away
    end
  end
end
