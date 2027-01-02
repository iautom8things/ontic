defmodule Ontic.Helpers.ElsewhereTest do
  # A helper on a linked machine (ontic.helpers.elsewhere). The other machine is this one: the
  # call and the answer both go through its own agent endpoint.
  use Ontic.RuntimeCase, async: true, group: :logins

  import OnticWeb.ConnCase, only: [build_conn: 0]
  import Phoenix.ConnTest, only: [dispatch: 5]
  import Plug.Conn

  @moduletag :runtime
  @moduletag spec: "ontic.helpers.elsewhere"

  alias Ontic.{Domains, FakeHarness, Family, FleetStub, Helpers, Instances, Repo, Runtime, Tools}
  alias Ontic.Fleet.Outbox
  alias Ontic.Helpers.{Away, Guest, Open}
  alias Ontic.Jobs.GuestAnswer
  alias Ontic.Sessions.Session

  setup do
    FleetStub.use_stub!()
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    FleetStub.write_key!("annex", "made-up-work", :agent_work)
    FleetStub.write_key!("annex", "made-up-personal", :agent_personal)
    link!(%{})
    Req.Test.stub(Ontic.Req, &answered/1)
    :ok
  end

  defp link!(more) do
    File.mkdir_p!(Path.dirname(Instances.peers_path()))

    entry =
      Map.merge(
        %{name: "annex", ssh_target: "me@annex", allowed_domains: [:work, :personal]},
        more
      )

    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp answered(conn) do
    answer = asked(conn)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(answer.status, answer.resp_body)
  end

  # What this machine's own agent endpoint answers.
  defp asked(conn) do
    {:ok, body, _conn} = read_body(conn)

    ~w(authorization x-ontic-agent x-ontic-session)
    |> Enum.reduce(build_conn(), fn name, new ->
      case get_req_header(conn, name) do
        [value] -> put_req_header(new, name, value)
        [] -> new
      end
    end)
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("content-type", "application/json")
    |> dispatch(OnticWeb.AgentEndpoint, conn.method, path(conn), body)
  end

  defp path(%{query_string: ""} = conn), do: conn.request_path
  defp path(conn), do: conn.request_path <> "?" <> conn.query_string

  defp call(id, tool, args),
    do: Tools.call(Ontic.ToolsHelpers.ctx(Repo.get!(Session, id)), tool, args)

  defp ask(id, args \\ %{}) do
    args = Map.merge(%{"brief" => "!reply The claims hold.", "harness" => "claude"}, args)
    call(id, "helpers.ask", Map.put_new(args, "instance", "annex"))
  end

  defp said(log, id), do: for(p <- FakeHarness.prompts(log), p["session"] == id, do: p["text"])
  defp heard(log, id, text), do: Enum.filter(said(log, id), &(&1 =~ text))

  # Hands over what waits for annex, as its link does.
  defp fetched!(id) do
    assert eventually(fn -> not Guest.owed?(id) end)
    _ = Outbox.push("annex")
  end

  # What the session `id` holds open for helpers on other machines.
  defp work(id),
    do:
      for("away:" <> _ = key <- Map.keys(:sys.get_state(Runtime.whereis(id)).core.work), do: key)

  defp jobs(worker), do: Repo.all(from j in Oban.Job, where: j.worker == ^worker)
  defp later(hours), do: DateTime.add(DateTime.utc_now(), hours, :hour)

  defp helpers, do: Repo.all(from s in Session, where: s.kind == :helper)

  test "it runs there on a login of that machine, and its answer comes back once", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)
    assert {:ok, answer} = ask(pm, %{"topic" => "The claims", "effort" => "xhigh"})
    id = answer["session_id"]

    assert %{"instance" => "annex", "profile" => "work", "helper" => "Claude Opus xhigh"} = answer
    assert answer["thread"] == "/instances/annex/sessions/#{id}"
    assert answer["message"] =~ "It runs there on the Claude login work."

    # There it has no parent, the project of that name, and says who asked.
    assert %{parent_session_id: nil, domain: :work, title: "The claims"} =
             helper = Repo.get!(Session, id)

    assert helper.project_id == s.triage.id
    assert eventually(fn -> said(log, id) != [] end)
    assert [brief] = said(log, id)
    assert brief =~ "on the machine annex"
    assert [%{label: "Claude Opus xhigh", instance: "annex"}] = Away.open([pm])

    fetched!(id)
    assert eventually(fn -> heard(log, pm, "answered:\n\nThe claims hold.") != [] end)
    assert Away.open([pm]) == []

    # A repeat of the message or of the end tells nothing twice.
    :ok = Guest.tell(id, "Again.")
    _ = Outbox.push("annex")
    assert [_once] = heard(log, pm, "The claims hold.")
    assert eventually(fn -> Repo.get!(Session, id).status == :ended end)
  end

  @tag spec: "ontic.helpers.daybreak"
  test "Daybreak goes by the login there", %{seeded: s} do
    {:ok, _} = Domains.set_profile_domain(:owner, {:codex, "work"}, :work)

    Ontic.Harness.Models.Catalog.put_for_test(:codex, "work", [
      %{id: "gpt-6-sol", daybreak: "daybreakBlue"}
    ])

    pm = start!(s.pm)
    assert {:ok, %{"daybreak" => false}} = ask(pm)
    assert {:error, why} = ask(pm, %{"daybreak" => true})
    assert why =~ "Only Codex has Daybreak"

    args = %{"harness" => "codex", "profile" => "work", "daybreak" => true}
    assert {:ok, %{"daybreak" => true, "session_id" => id}} = ask(pm, args)
    assert Repo.get!(Session, id).access_program == "daybreakBlue"
  end

  test "what is missing there is said with its name before anything starts", %{seeded: s} do
    pm = start!(s.pm)
    here = Instances.name()

    for {args, words} <- [
          {%{"model" => "nope"}, "has no model nope"},
          {%{"profile" => "elsewhere"}, "has no profile elsewhere"},
          {%{"profile" => "personal"}, "personal"},
          {%{"brief" => " "}, "brief is required."}
        ] do
      assert {:error, why} = ask(pm, args)
      assert why =~ "On #{here}: "
      assert why =~ words
    end

    put_env(Ontic.Runtime.Places, limit: 0)
    assert {:error, why} = ask(pm)
    assert why =~ "On #{here}: all 0 places for agents are taken, so nothing was started."

    link!(%{may_start_here: false})
    assert {:error, _why} = ask(pm)

    link!(%{may_write_here: false})
    assert {:error, why} = ask(pm)
    assert why =~ ~s(can switch on "Write to agents" for annex in Settings, Instances on #{here}.)

    assert helpers() == []
    assert Repo.all(Away) == []
    assert Repo.all(Guest) == []
  end

  test "one that was asked from another machine asks no further one, nor does one below it", %{
    seeded: s
  } do
    pm = start!(s.pm)
    {:ok, %{"session_id" => id}} = ask(pm, %{"brief" => "!hang"})
    {:ok, %{session_id: below}} = ask(id, %{"brief" => "!hang", "instance" => nil})
    {:ok, %{session_id: lowest}} = ask(below, %{"brief" => "!hang", "instance" => nil})

    for one <- [id, below, lowest] do
      assert {:error, "You were asked from another machine" <> _} = ask(one)
    end

    assert length(helpers()) == 3
  end

  test "a helper here waits for the one it asked there before it answers", %{seeded: s} do
    pm = start!(s.pm)
    {:ok, %{session_id: child}} = ask(pm, %{"brief" => "!hang", "instance" => nil})
    {:ok, %{"session_id" => id}} = ask(child, %{"brief" => "!hang"})
    assert ["Claude Opus" <> _ = open] = Open.list(child)
    assert open =~ "on annex"

    :ok = Away.heard("shed", Away.message_id(Repo.get!(Guest, id).request))
    assert [_open] = Open.list(child)
    :ok = Away.heard("annex", Away.message_id(Repo.get!(Guest, id).request))
    assert Open.list(child) == []
  end

  test "a helper that runs is waited for as long as it does, and one whose machine is silent is not",
       %{seeded: s, log: log} do
    put_env(Open, every: 50, tell_after: to_timeout(minute: 30))
    pm = start!(s.pm)
    brief = "!approval Bash\n!reply I asked one."
    {:ok, %{session_id: child}} = ask(pm, %{"brief" => brief, "instance" => nil})
    assert eventually(fn -> match?(%{status: :waiting}, Runtime.info(child)) end)
    {:ok, %{"session_id" => id}} = ask(child, %{"brief" => "!hang"})
    :ok = Runtime.answer_waiting(child, "req-1", :allow)

    # Its turn is over, and its parent hears nothing yet.
    [{watcher, _}] = Registry.lookup(Runtime.Registry, Helpers.Watcher.key(child))
    assert eventually(fn -> :sys.get_state(watcher).held != nil end)
    assert heard(log, pm, "Claude Opus answered:") == []
    assert [_waits] = Open.list(child)

    # Its machine says that it runs, two days after the call too.
    Repo.update_all(Away, set: [inserted_at: later(-48), updated_at: later(-48)])
    :ok = Away.look_after()
    assert [_waits] = Open.list(child)

    Req.Test.stub(Ontic.Req, &send_resp(&1, 502, ""))
    :ok = Away.look_after(later(1))
    assert [_waits] = Open.list(child)
    :ok = Away.look_after(later(3))
    :ok = Away.look_after(later(3))
    assert Open.list(child) == []
    assert eventually(fn -> heard(log, child, "said nothing of") != [] end)
    assert [notice] = heard(log, child, "said nothing of")
    assert notice =~ "annex said nothing of Claude Opus for 2 hours"
    assert notice =~ "Its thread is /instances/annex/sessions/#{id}."

    # The one that waited for it answers its own parent now.
    assert eventually(fn -> heard(log, pm, "Claude Opus answered:") != [] end)

    Req.Test.stub(Ontic.Req, &answered/1)
    Repo.update_all(Away, set: [parent_session_id: pm])
    Repo.update_all(Guest, set: [asker_session_id: pm])
    :ok = Guest.tell(id, "Late, but here.")
    _ = Outbox.push("annex")
    assert eventually(fn -> heard(log, pm, "Late, but here.") != [] end)
    assert [%{status: :over}] = Repo.all(Away)
  end

  test "an answer that cannot leave is sent again, and one that did not arrive is fetched once",
       %{
         seeded: s,
         log: log
       } do
    pm = start!(s.pm)

    {:ok, %{"session_id" => id}} =
      ask(pm, %{"brief" => "!approval Bash\n!reply The claims hold."})

    assert eventually(fn -> match?(%{status: :waiting}, Runtime.info(id)) end)

    # The link is off when it ends.
    link!(%{enabled: false})
    :ok = Runtime.answer_waiting(id, "req-1", :allow)
    assert eventually(fn -> not Guest.owed?(id) end)
    assert [%{args: %{"helper_id" => ^id} = args}] = jobs("Ontic.Jobs.GuestAnswer")
    assert Outbox.get("annex", Away.message_id(Repo.get!(Guest, id).request)) == nil

    link!(%{})
    job = %Oban.Job{args: args, attempt: 1, max_attempts: 10, inserted_at: DateTime.utc_now()}
    assert :ok = GuestAnswer.perform(job)

    assert %{status: :queued} =
             row = Outbox.get("annex", Away.message_id(Repo.get!(Guest, id).request))

    # On its way still counts as running. Then it fails: the ended helper hears nothing of it.
    :ok = Away.look_after()
    assert [_waits] = Away.open([pm])
    assert [_open] = work(pm)
    :ok = Outbox.failed!(row, "It broke.", notify: true)
    assert jobs("Ontic.Holds.Notify") == []

    :ok = Away.look_after()
    :ok = Away.look_after()
    assert eventually(fn -> heard(log, pm, "answered:\n\nThe claims hold.") != [] end)
    assert [_once] = heard(log, pm, "The claims hold.")
    assert Away.open([pm]) == []
    assert work(pm) == []
    refute Enum.any?(said(log, id), &(&1 =~ "could not be delivered"))
  end

  test "an answer goes on to the next session of a conversation that ended meanwhile", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)

    {:ok, %{"session_id" => id}} =
      ask(pm, %{"brief" => "!approval Bash\n!reply The claims hold."})

    assert eventually(fn -> match?(%{status: :waiting}, Runtime.info(id)) end)
    :ok = Runtime.end_session(pm)
    :ok = Runtime.answer_waiting(id, "req-1", :allow)
    fetched!(id)

    assert eventually(fn -> Runtime.lookup({:chat, s.pm.id}) not in [nil, pm] end)
    next = Runtime.lookup({:chat, s.pm.id})
    assert eventually(fn -> heard(log, next, "The claims hold.") != [] end)
    assert [%{status: :over}] = Repo.all(Away)
  end

  test "one that is not there holds nobody up", %{seeded: s, log: log} do
    pm = start!(s.pm)
    {:ok, %{"session_id" => id}} = ask(pm, %{"brief" => "!hang"})
    Repo.delete_all(Guest)
    :ok = Away.look_after()
    assert eventually(fn -> heard(log, pm, "is not on annex any more") != [] end)
    assert Away.open([pm]) == []
    _ = Runtime.end_session(id)

    # Ontic stopped before the call left. A call can take a while, so a new one is left alone.
    row = %Away{instance: "annex", parent_session_id: pm, domain: :work, status: :running}
    Repo.insert!(%{row | id: Ecto.UUID.generate()})
    :ok = Away.look_after()
    assert [_new] = Away.open([pm])
    :ok = Away.look_after(DateTime.add(DateTime.utc_now(), 11, :minute))
    assert Away.open([pm]) == []
    assert eventually(fn -> heard(log, pm, "was not started there") != [] end)
  end

  test "a helper there takes a place among those of the session that asks", %{seeded: s} do
    {:ok, _} = Ontic.Settings.put_limits(:owner, %{"helper_max" => 1}, 0)
    pm = start!(s.pm)
    {:ok, %{"session_id" => id}} = ask(pm, %{"brief" => "!hang"})
    assert [_open] = work(pm)

    for instance <- ["annex", nil] do
      assert {:error, "A session can run at most 1 helpers." <> _} =
               ask(pm, %{"instance" => instance})
    end

    assert [%{id: ^id}] = helpers()
  end

  test "Stop ends it there too, and its last word wakes nobody", %{seeded: s, log: log} do
    pm = start!(s.pm)
    {:ok, %{"session_id" => id}} = ask(pm, %{"brief" => "!hang"})
    since = DateTime.add(DateTime.utc_now(), -1, :minute)
    assert [%{kind: :away, name: "Claude Opus on annex"}] = Family.below(pm, only: :helper)

    # Its machine is away, so it is ended there later.
    Req.Test.stub(Ontic.Req, &send_resp(&1, 502, ""))
    assert {1, []} = Family.stop(pm)
    assert Away.open([pm]) == []
    assert work(pm) == []
    assert [%{status: :stopped, ended_at: nil}] = Away.stopped(pm, since)
    :ok = Away.look_after()
    assert Repo.get!(Session, id).status != :ended
    assert Away.any?()

    Req.Test.stub(Ontic.Req, &answered/1)
    :ok = Away.look_after()
    assert Repo.get!(Session, id).status == :ended
    fetched!(id)
    refute Away.any?()

    assert %{status: :delivered} =
             Outbox.get("annex", Away.message_id(Repo.get!(Guest, id).request))

    assert heard(log, pm, "ended without an answer") == []
    assert [%{status: :stopped, ended_at: %DateTime{}}] = Repo.all(Away)
  end

  test "only the conversation that asked it ends it there, and hears that it ended", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)
    {:ok, %{"session_id" => id}} = ask(pm, %{"brief" => "!hang"})
    {:ok, %{session_id: other}} = ask(pm, %{"brief" => "!hang", "instance" => nil})

    assert {:error, "No helper of this session has that id."} =
             call(other, "helpers.settle", %{"session_id" => id})

    assert Repo.get!(Session, id).status != :ended

    assert {:ok, _} = call(pm, "helpers.settle", %{"session_id" => id})
    assert %{status: :ended, end_reason: :finished} = Repo.get!(Session, id)
    assert Away.open([pm]) == []
    assert work(pm) == []
    fetched!(id)
    assert eventually(fn -> heard(log, pm, "ended without an answer") != [] end)
    assert Away.open([pm]) == []
  end

  test "one that cannot go on after a restart there says so", %{seeded: s, log: log} do
    pm = start!(s.pm)
    {:ok, %{"session_id" => id}} = ask(pm, %{"brief" => "!hang"})
    assert Helpers.owed?(Repo.get!(Session, id))
    :ok = Helpers.restarted(Repo.get!(Session, id))
    refute Helpers.owed?(Repo.get!(Session, id))
    fetched!(id)
    assert eventually(fn -> heard(log, pm, "ended without an answer: Ontic restarted.") != [] end)
  end

  test "a call that got no answer holds nobody up, and its helper still answers", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)
    Req.Test.stub(Ontic.Req, &(asked(&1) && send_resp(&1, 502, "")))
    assert {:error, why} = ask(pm)
    assert why =~ "It may have been done there."
    assert Away.open([pm]) == []
    assert [%{id: id}] = helpers()

    Req.Test.stub(Ontic.Req, &answered/1)
    fetched!(id)
    assert eventually(fn -> heard(log, pm, "The claims hold.") != [] end)
  end

  test "it runs free only for a caller that does", %{seeded: s} do
    pm = start!(s.pm)

    for mode <- [:run_free, :ask] do
      Repo.update_all(from(x in Session, where: x.id == ^pm), set: [mode: mode])
      {:ok, %{"session_id" => id}} = ask(pm, %{"brief" => "!hang"})
      assert Helpers.permission(Repo.get!(Session, id)) == mode
      assert Runtime.whereis(id)
    end
  end
end
