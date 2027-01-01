defmodule Ontic.Fleet.FactSync.ExchangeTest do
  # A run between two machines, each with a database of its own. The other one answers with
  # its real routes.
  # The sync has one process and one name, so no two of its files run at once.
  use Ontic.DataCase, async: true, group: :fact_sync

  # On Postgres two tests of one database are no two machines: they wait for each other's rows.
  @moduletag skip: only(:sqlite)
  @moduletag :web_platform
  @moduletag spec: "ontic.platform.fact_sync"

  import ExUnit.CaptureLog
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FleetStub, Instances, Ledger, Memory, Projects, TestEnv}
  alias Ontic.Fleet.{FactSync, Store}
  alias Ontic.Fleet.FactSync.Exchange
  alias Ontic.Ontology
  alias Ontic.Ontology.{Fact, Node, Sync}
  alias OnticWeb.Peer.FactsController

  @capable %{"capabilities" => %{"fact_sync" => true}}

  setup ctx do
    FleetStub.use_stub!()
    sync!(pause_ms: 0)
    TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Clean)
    link!()
    here = project!("birch")
    annex = annex!()
    there = on(annex, fn -> project!("birch-annex") end)
    # Both took in facts before, so neither writes its first backup.
    if !ctx[:first] do
      took_in!(here)
      on(annex, fn -> took_in!(there) end)
    end

    {:ok, here: here, annex: annex, there: there}
  end

  defp link!(entry \\ %{}) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = Map.merge(%{name: "annex", ssh_target: "me@annex", allowed_domains: [:work]}, entry)
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp project!(slug) do
    {:ok, project} =
      Projects.create(:owner, %{
        name: "Birch",
        slug: slug,
        domain: :work,
        repo_key: "northwind/birch"
      })

    project
  end

  defp sync!(opts) do
    file = Path.join(Ontic.TestTmp.dir!("fact-sync"), "standing.json")
    TestEnv.put(FactSync, Keyword.merge([on: true, file: file], opts))
  end

  defp took_in!(project) do
    {:ok, _} =
      Ledger.transact(:owner, "Took in facts", fn change ->
        Repo.insert(%Sync.Receipt{
          project_id: project.id,
          machine: "attic",
          change_id: change.id,
          fact_ids: [],
          changed: 0
        })
      end)
  end

  # A process that keeps the other machine's database open for the test.
  defp annex! do
    test = self()
    task = Task.async(fn -> isolated(fn -> send(test, :ready) && serve() end) end)
    assert_receive :ready, to_timeout(second: 30)
    on_exit(fn -> end_isolated(task.pid) end)
    task.pid
  end

  defp serve do
    receive do
      {:run, from, ref, fun} ->
        send(from, {ref, fun.()})
        serve()
    end
  end

  defp on(annex, fun) do
    ref = Process.monitor(annex)
    send(annex, {:run, self(), ref, fun})
    assert_receive {^ref, result}, to_timeout(second: 30)
    Process.demonitor(ref, [:flush])
    result
  end

  # The machine is online and answers through its controller. `seen` hears each route.
  defp online!(annex, answer \\ fn _act, run -> run.() end) do
    test = self()

    FleetStub.online!("annex", @capable, fn conn ->
      "/peer/v1/operator/facts/" <> act = conn.request_path
      send(test, {:asked, act})
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:sent, body})
      params = Jason.decode!(body)

      {status, text} =
        answer.(act, fn ->
          on(annex, fn ->
            answered =
              Plug.Test.conn(:post, conn.request_path)
              |> Map.merge(%{params: params, body_params: params})
              |> Plug.Conn.assign(:peer_name, "annex")
              |> Plug.Conn.assign(:peer_domains, [:work])
              |> FactsController.call(FactsController.init(String.to_existing_atom(act)))

            {answered.status, answered.resp_body}
          end)
        end)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, text)
    end)
  end

  defp asked(acts \\ []) do
    receive do
      {:asked, act} -> asked([act | acts])
    after
      0 -> Enum.reverse(acts)
    end
  end

  defp sent(bodies \\ []) do
    receive do
      {:sent, body} -> sent([body | bodies])
    after
      0 -> Enum.reverse(bodies)
    end
  end

  defp keep!(project, text) do
    {:ok, %{fact: fact}} = Memory.remember(:owner, %{text: text, type: "rule", project: project})
    Sync.Digests.changed(project.id)
    fact
  end

  defp end!(project, id, reason) do
    {:ok, _} =
      Ledger.transact(:owner, "Ended", fn _change ->
        now = DateTime.utc_now()

        {:ok,
         Repo.update_all(from(f in Fact, where: f.id == ^id),
           set: [retired_at: now, end_reason: reason]
         )}
      end)

    Sync.Digests.changed(project.id)
  end

  defp texts(project) do
    Repo.all(
      from f in Fact,
        where: f.project_id == ^project.id and is_nil(f.retired_at),
        select: f.value_text
    )
    |> Enum.sort()
  end

  defp marks(project), do: Sync.ids(project, Enum.to_list(0..255))

  test "facts go both ways, and a run with nothing new only compares", ctx do
    keep!(ctx.here, "Tarballs go to the north bucket.")
    on(ctx.annex, fn -> keep!(ctx.there, "The crane is checked on Mondays.") end)
    online!(ctx.annex)

    assert {:ok, outcomes, settled} = Exchange.run("annex")
    assert %{state: :same, taken: 1, sent: 1, held: held} = outcomes[ctx.here.id]
    assert held == %{}
    assert settled == %{}

    assert length(texts(ctx.here)) == 2
    assert texts(ctx.here) == on(ctx.annex, fn -> texts(ctx.there) end)
    assert marks(ctx.here) == on(ctx.annex, fn -> marks(ctx.there) end)

    asked()
    assert {:ok, outcomes, _settled} = Exchange.run("annex", settled)
    assert %{state: :same, taken: 0, sent: 0} = outcomes[ctx.here.id]
    assert asked() == ["compare", "compare"]
  end

  test "what both sides changed ends the same on both", ctx do
    fact = keep!(ctx.here, "Tarballs go to the north bucket.")
    online!(ctx.annex)
    {:ok, _, _} = Exchange.run("annex")

    # One counter up on each side, to different ends.
    end!(ctx.here, fact.id, :retracted)
    on(ctx.annex, fn -> end!(ctx.there, fact.id, :put_away) end)
    assert marks(ctx.here) != on(ctx.annex, fn -> marks(ctx.there) end)

    assert {:ok, %{} = outcomes, _} = Exchange.run("annex")
    assert outcomes[ctx.here.id].state == :same
    assert marks(ctx.here) == on(ctx.annex, fn -> marks(ctx.there) end)
  end

  defp about!(project, name, text) do
    {:ok, node} = Ontology.create_node(:owner, %{kind: "person", name: name, domain: :work})

    {:ok, _} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: text,
        project_id: project.id
      })

    Sync.Digests.changed(project.id)
    node
  end

  defp merged(name) do
    Repo.one(
      from n in Node,
        join: s in Node,
        on: s.id == n.merged_into_id,
        where: n.name == ^name,
        select: s.name
    )
  end

  test "a merge of two things travels, and its take back, and then a run only compares", ctx do
    stays = about!(ctx.here, "Robin Vale", "likes wind")
    goes = about!(ctx.here, "robin", "sells boats")
    online!(ctx.annex)
    {:ok, _, settled} = Exchange.run("annex")
    refute "things" in asked()

    {:ok, _} = Ontology.merge_nodes(:owner, stays.id, goes.id)
    Sync.Digests.changed(ctx.here.id)
    {:ok, outcomes, settled} = Exchange.run("annex", settled)
    assert outcomes[ctx.here.id].state == :same
    assert Enum.count(asked(), &(&1 == "things")) == 1
    # The answering side does its part when it hears that both hold the same facts.
    {:ok, _, settled} = Exchange.run("annex", settled)
    assert on(ctx.annex, fn -> merged("robin") end) == "Robin Vale"
    assert asked() == ["compare", "compare"]

    {:ok, _} = Ontology.unmerge(:owner, goes.id)
    Sync.Digests.changed(ctx.here.id)
    {:ok, _, settled} = Exchange.run("annex", settled)
    assert on(ctx.annex, fn -> merged("robin") end) == nil
    assert marks(ctx.here) == on(ctx.annex, fn -> marks(ctx.there) end)

    {:ok, _, _} = Exchange.run("annex", settled)
    asked()
    {:ok, _, _} = Exchange.run("annex", settled)
    assert asked() == ["compare", "compare"]
  end

  test "a machine on an older Ontic hears of no merge, and the facts go on", ctx do
    stays = about!(ctx.here, "Robin Vale", "likes wind")
    goes = about!(ctx.here, "robin", "sells boats")
    {:ok, _} = Ontology.merge_nodes(:owner, stays.id, goes.id)
    Sync.Digests.changed(ctx.here.id)

    online!(ctx.annex, fn
      "compare", run ->
        {status, body} = run.()
        body = Jason.decode!(body)
        older = fn projects -> Enum.map(projects, &Map.delete(&1, "things")) end
        {status, Jason.encode!(Map.update(body, "projects", [], older))}

      act, run when act != "things" ->
        run.()
    end)

    {:ok, outcomes, _} = Exchange.run("annex")
    assert outcomes[ctx.here.id].state == :same
    refute "things" in asked()
    assert on(ctx.annex, fn -> texts(ctx.there) end) == texts(ctx.here)
  end

  test "a run that breaks off keeps what came, and the next one brings the rest", ctx do
    for n <- 1..5, do: on(ctx.annex, fn -> keep!(ctx.there, "Crane number #{n} is checked.") end)
    keep!(ctx.here, "Tarballs go to the north bucket.")

    broken = :counters.new(1, [])

    online!(ctx.annex, fn
      "push", run -> if :counters.get(broken, 1) == 0, do: {503, "{}"}, else: run.()
      _act, run -> run.()
    end)

    assert {:error, "annex is restarting or away."} = Exchange.run("annex")
    assert length(texts(ctx.here)) == 6

    :counters.add(broken, 1, 1)
    assert {:ok, outcomes, _} = Exchange.run("annex")
    assert %{state: :same, taken: 0, sent: 1} = outcomes[ctx.here.id]
  end

  test "what stays home is counted, and not worked through again until something changes", ctx do
    keep!(ctx.here, "Tarballs go to the north bucket.")

    # That machine refuses the row each time.
    online!(ctx.annex, fn
      "push", _run -> {200, Jason.encode!(%{new: 0, changed: 0, refused: %{"unknown_kind" => 1}})}
      _act, run -> run.()
    end)

    assert {:ok, outcomes, settled} = Exchange.run("annex")
    assert %{state: :held, sent: 0, held: %{"unknown_kind" => 1}} = outcomes[ctx.here.id]

    asked()
    assert {:ok, outcomes, ^settled} = Exchange.run("annex", settled)
    assert %{state: :held, held: %{"unknown_kind" => 1}} = outcomes[ctx.here.id]
    assert asked() == ["compare", "compare"]

    keep!(ctx.here, "The crane is checked on Mondays.")
    {:ok, _, _} = Exchange.run("annex", settled)
    assert "push" in asked()
  end

  test "a project the other machine does not have says why, and nothing travels", ctx do
    {:ok, fern} = Projects.create(:owner, %{name: "Fern", slug: "fern", domain: :work})
    {:ok, home} = Projects.create(:owner, %{name: "Home", slug: "home", domain: :personal})
    keep!(fern, "Water it on Sundays.")
    online!(ctx.annex)

    assert {:ok, outcomes, _} = Exchange.run("annex")
    assert %{state: :apart, reason: :none} = outcomes[fern.id]
    refute is_map_key(outcomes, home.id)
    refute "push" in asked()
  end

  test "a machine that may not call here still gets a run", ctx do
    link!(%{may_call_here: false, may_ask_here: true})
    on(ctx.annex, fn -> keep!(ctx.there, "The crane is checked on Mondays.") end)
    keep!(ctx.here, "Tarballs go to the north bucket.")
    online!(ctx.annex)

    assert {:ok, outcomes, _} = Exchange.run("annex")
    assert %{state: :same, taken: 1, sent: 1} = outcomes[ctx.here.id]
  end

  test "a project of a domain that only this side shares is never named there", ctx do
    link!(%{allowed_domains: [:work, :personal]})
    {:ok, home} = Projects.create(:owner, %{name: "Home", slug: "quiet-home", domain: :personal})
    keep!(home, "Water it on Sundays.")
    keep!(ctx.here, "Tarballs go to the north bucket.")
    online!(ctx.annex)

    assert {:ok, outcomes, _} = Exchange.run("annex")
    assert %{state: :same, sent: 1} = outcomes[ctx.here.id]
    refute is_map_key(outcomes, home.id)

    bodies = sent()
    assert length(bodies) > 2
    refute Enum.any?(bodies, &(&1 =~ "quiet-home" or &1 =~ "personal"))
  end

  test "a machine that says no domains is older and hears of no project", ctx do
    keep!(ctx.here, "Tarballs go to the north bucket.")
    online!(ctx.annex, fn "compare", _run -> {200, Jason.encode!(%{projects: []})} end)

    assert Exchange.run("annex") == {:error, :skipped}
    assert sent() == [~s({"projects":[]})]
  end

  test "a machine that lets nothing be read there says so on the project", ctx do
    keep!(ctx.here, "Tarballs go to the north bucket.")
    online!(ctx.annex, fn _act, _run -> {403, "{}"} end)

    assert {:ok, outcomes, _} = Exchange.run("annex")
    assert %{state: :apart, reason: :closed_there} = outcomes[ctx.here.id]
    assert asked() == ["compare"]
  end

  test "a link that closes for the domain in the middle stops the run", ctx do
    on(ctx.annex, fn -> keep!(ctx.there, "The crane is checked on Mondays.") end)

    online!(ctx.annex, fn act, run ->
      answer = run.()
      if act == "ids", do: link!(%{may_ask_here: false})
      answer
    end)

    assert {:error, why} = Exchange.run("annex")
    assert why =~ "no longer shares work facts with annex"
    assert texts(ctx.here) == []
  end

  test "a machine that is older, busy or away gets no run", ctx do
    assert Exchange.run("annex") == {:error, :skipped}
    online!(ctx.annex, fn _act, _run -> {409, "{}"} end)
    assert Exchange.run("annex") == {:error, :busy}
  end

  test "rows go in parts of a size, and one that is larger goes alone" do
    rows = for n <- [10, 10, 50, 10], do: %{"id" => String.duplicate("x", n)}
    assert rows |> Exchange.by_bytes(45) |> Enum.map(&length/1) == [2, 1, 1]
    assert Exchange.by_bytes([], 45) == []
  end

  @tag :first
  test "before its first facts a machine writes a backup, and takes in none while that fails",
       ctx do
    on(ctx.annex, fn -> keep!(ctx.there, "The crane is checked on Mondays.") end)
    keep!(ctx.here, "Tarballs go to the north bucket.")
    test = self()
    tries = :counters.new(1, [])

    backup = fn ->
      :counters.add(tries, 1, 1)
      n = :counters.get(tries, 1)
      send(test, {:backup, n})
      if n == 1, do: {:error, "the disk is full"}, else: {:ok, "copy"}
    end

    sync!(
      pause_ms: 0,
      settle_ms: 0,
      again_ms: 200,
      busy_ms: 10,
      backup: backup
    )

    online!(ctx.annex)
    Phoenix.PubSub.subscribe(Ontic.PubSub, FactSync.topic())

    log =
      capture_log(fn ->
        start_supervised!({Task.Supervisor, name: Ontic.Fleet.FactSync.Tasks})
        start_supervised!({FactSync, callers: [self()]})
        assert_receive {:backup, 1}, to_timeout(second: 10)
        assert texts(ctx.here) == ["Tarballs go to the north bucket."]
        assert_receive {:backup, 2}, to_timeout(second: 10)
        until(fn -> length(texts(ctx.here)) == 2 end)
        until(fn -> on(ctx.annex, fn -> length(texts(ctx.there)) == 2 end) end)
      end)

    assert log =~ "as the backup before failed: the disk is full"
    refute log =~ "Could not bring facts up to date"
  end

  @tag :first
  test "facts pushed to a machine wait for its backup too", ctx do
    keep!(ctx.here, "Tarballs go to the north bucket.")
    # Tests of other files ask this process for runs too. One can begin the backup, or hear first
    # that it failed, which is said once. So the backup fails only when told to, and the run below
    # is asked for until it is the one that hears.
    disk = start_supervised!({Agent, fn -> :slow end})

    full = fn ->
      ref = Process.monitor(disk)
      receive do: ({:DOWN, ^ref, _, _, _} -> {:error, "the disk is full"})
    end

    sync!(pause_ms: 0, settle_ms: 60_000, quiet_ms: 60_000, backup: full)
    online!(ctx.annex)

    log =
      capture_log(fn ->
        start_supervised!({Task.Supervisor, name: Ontic.Fleet.FactSync.Tasks})
        start_supervised!({FactSync, callers: [self()]})
        assert Exchange.run("annex") == {:error, :busy}
        stop_supervised!(Agent)

        until(fn ->
          {:error, why} = Exchange.run("annex")
          why != :busy and why =~ "could not write a backup"
        end)
      end)

    assert log =~ "the disk is full"
    assert on(ctx.annex, fn -> texts(ctx.there) end) == []
  end

  defp until(done), do: assert(eventually(done, 15_000))

  test "a run that fails is tried again by itself", ctx do
    keep!(ctx.here, "Tarballs go to the north bucket.")
    sync!(pause_ms: 0, settle_ms: 0, again_ms: 10)
    tries = :counters.new(1, [])

    online!(ctx.annex, fn _act, run ->
      :counters.add(tries, 1, 1)
      if :counters.get(tries, 1) < 3, do: {503, "{}"}, else: run.()
    end)

    Phoenix.PubSub.subscribe(Ontic.PubSub, FactSync.topic())

    log =
      capture_log(fn ->
        start_supervised!({Task.Supervisor, name: Ontic.Fleet.FactSync.Tasks})
        start_supervised!({FactSync, callers: [self()]})
        until(fn -> match?([%{state: :same}], FactSync.standing(ctx.here.id)) end)
      end)

    assert log =~ "Could not bring facts up to date with annex: annex is restarting or away."
    assert length(on(ctx.annex, fn -> texts(ctx.there) end)) == 1
  end

  test "the process runs when a link opens and says how a project stands", ctx do
    keep!(ctx.here, "Tarballs go to the north bucket.")
    sync!(pause_ms: 0, settle_ms: 0)
    online!(ctx.annex)
    Phoenix.PubSub.subscribe(Ontic.PubSub, FactSync.topic())

    log =
      capture_log(fn ->
        start_supervised!({Task.Supervisor, name: Ontic.Fleet.FactSync.Tasks})
        start_supervised!({FactSync, callers: [self()]})
        assert_receive {:fact_sync, "annex"}, to_timeout(second: 10)
        until(fn -> match?([%{state: :same}], FactSync.standing(ctx.here.id)) end)
        until(fn -> FactSync.running() == [] end)
      end)

    refute log =~ "Could not bring facts"

    assert [%{machine: "annex", state: :same, at: %DateTime{}, held: %{}}] =
             FactSync.standing(ctx.here.id)

    # The other side of the run knows it too.
    assert [%{machine: "annex", state: :same, at: %DateTime{}}] =
             FactSync.standing(ctx.there.id)

    assert length(on(ctx.annex, fn -> texts(ctx.there) end)) == 1

    # The other machine can be away for days, so a restart keeps what was known. The process has
    # one name, so a machine of another test can start a run here at any time. With annex away
    # that run changes nothing.
    stop_supervised!({Ontic.Fleet.Peer, "annex"})
    Store.update("annex", &%{&1 | status: :offline})
    until(fn -> FactSync.running() == [] end)
    before = known(ctx.here)
    stop_supervised!(FactSync)
    assert FactSync.standing(ctx.here.id) == []
    sync!(pause_ms: 0, settle_ms: 60_000, file: Ontic.Env.get(FactSync)[:file])
    start_supervised!({FactSync, callers: [self()]})
    assert [%{machine: "annex", state: :same, at: %DateTime{}}] = before
    assert known(ctx.here) == before
  end

  defp known(project),
    do: for(one <- FactSync.standing(project.id), do: Map.delete(one, :running?))

  test "a statement that stands in another project there stays here, and both machines count it",
       ctx do
    says!(ctx.here)
    {:ok, fern} = on(ctx.annex, fn -> Projects.create(:owner, %{name: "Fern", domain: :work}) end)
    on(ctx.annex, fn -> says!(fern) end)
    sync!(pause_ms: 0, settle_ms: 0)
    online!(ctx.annex)
    start_supervised!({Task.Supervisor, name: Ontic.Fleet.FactSync.Tasks})
    start_supervised!({FactSync, callers: [self()]})

    for project <- [ctx.here, ctx.there] do
      until(fn ->
        match?([%{state: :same, held: %{"elsewhere" => 1}}], FactSync.standing(project.id))
      end)
    end

    assert texts(ctx.here) == ["Checks the crane."]
    assert on(ctx.annex, fn -> {texts(ctx.there), texts(fern)} end) == {[], ["Checks the crane."]}
  end

  defp says!(project) do
    {:ok, node} =
      Ontic.Ontology.create_node(:owner, %{
        kind: "person",
        name: "Mara Thorne",
        project_id: project.id
      })

    {:ok, _} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "Checks the crane.",
        project_id: project.id
      })

    Sync.Digests.changed(project.id)
  end
end
