defmodule Ontic.Helpers.ElsewhereTest do
  # A helper on a linked machine (ontic.helpers.elsewhere). The other machine is this one: the
  # call and the answer both go through its own agent endpoint.
  use Ontic.RuntimeCase, async: true

  import OnticWeb.ConnCase, only: [build_conn: 0]
  import Phoenix.ConnTest, only: [dispatch: 5]
  import Plug.Conn

  @moduletag :runtime
  @moduletag spec: "ontic.helpers.elsewhere"

  alias Ontic.{Domains, FakeHarness, FleetStub, Helpers, Instances, Repo, Runtime, Tools}
  alias Ontic.Fleet.Outbox
  alias Ontic.Helpers.{Away, Guest, Open}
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
    |> dispatch(OnticWeb.AgentEndpoint, :post, conn.request_path, body)
  end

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

  test "a helper here goes on after a day without the answer, and a late one still comes", %{
    seeded: s,
    log: log
  } do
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

    :ok = Away.give_up()
    assert [_waits] = Open.list(child)

    tomorrow = DateTime.add(DateTime.utc_now(), 25, :hour)
    :ok = Away.give_up(tomorrow)
    :ok = Away.give_up(tomorrow)
    assert Open.list(child) == []
    assert eventually(fn -> heard(log, child, "No answer came from") != [] end)
    assert [notice] = heard(log, child, "No answer came from")
    assert notice =~ "Claude Opus on annex within 24 hours"
    assert notice =~ "Its thread is /instances/annex/sessions/#{id}."

    # The one that waited for it answers its own parent now.
    assert eventually(fn -> heard(log, pm, "Claude Opus answered:") != [] end)

    Repo.update_all(Away, set: [parent_session_id: pm])
    Repo.update_all(Guest, set: [asker_session_id: pm])
    :ok = Guest.tell(id, "Late, but here.")
    _ = Outbox.push("annex")
    assert eventually(fn -> heard(log, pm, "Late, but here.") != [] end)
    assert [%{status: :over}] = Repo.all(Away)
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

  defp council(id, members, args \\ %{}) do
    args = Map.merge(%{"topic" => "the gate", "brief" => "!reply It holds."}, args)
    call(id, "helpers.council", Map.put(args, "members", members))
  end

  @here %{"harness" => "claude"}
  @there %{"harness" => "claude", "instance" => "annex", "role" => "skeptic"}

  @tag spec: "ontic.helpers.council_elsewhere"
  test "a council with a member there waits for all and sends one message", %{seeded: s, log: log} do
    pm = start!(s.pm)
    assert {:ok, %{members: [here, there]} = answer} = council(pm, [@here, @there])
    assert %{instance: nil, session_id: one} = here
    assert %{instance: "annex", session_id: two, profile: "work", role: "skeptic"} = there
    assert there.thread == "/instances/annex/sessions/#{two}"
    assert %{council_id: nil, title: "the gate"} = Repo.get!(Session, two)
    assert eventually(fn -> said(log, two) != [] end)
    assert hd(said(log, two)) =~ "You sit on a council of 2 on the gate. Your role: skeptic."

    # The one here is done and the parent hears nothing yet.
    assert eventually(fn -> Repo.get!(Session, one).council_outcome == :answered end)
    assert heard(log, pm, "Council on") == []
    assert [_waits] = Open.list(pm)

    fetched!(two)
    assert eventually(fn -> heard(log, pm, "Council on") != [] end)
    assert [message] = heard(log, pm, "It holds.")
    assert message =~ "Council on the gate: 2 of 2 answered."

    assert message =~
             "Claude Opus, skeptic, answered:\n\nIt holds.\n\nIt ran on annex. Its thread: "

    assert Open.list(pm) == []
    assert [%{council_id: id, status: :over}] = Repo.all(Away)
    assert id == answer.council_id
  end

  @tag spec: "ontic.helpers.council_elsewhere"
  test "a whole council there, and a member that never answers is named", %{seeded: s, log: log} do
    pm = start!(s.pm)
    members = [@here, Map.put(@here, "role", "slow")]
    args = %{"instance" => "annex", "brief" => "!approval Bash\n!reply It holds."}
    assert {:ok, %{members: both}} = council(pm, members, args)
    assert [%{instance: "annex", session_id: one}, %{instance: "annex", session_id: two}] = both

    for id <- [one, two],
        do: assert(eventually(fn -> match?(%{status: :waiting}, Runtime.info(id)) end))

    # The second one never gets its yes there.
    :ok = Runtime.answer_waiting(one, "req-1", :allow)
    fetched!(one)
    assert [:answered, :running] = Enum.sort(for row <- Repo.all(Away), do: row.council_outcome)
    assert heard(log, pm, "Council on") == []

    :ok = Away.give_up(DateTime.add(DateTime.utc_now(), 25, :hour))
    assert eventually(fn -> heard(log, pm, "Council on") != [] end)
    assert [message] = heard(log, pm, "Council on")
    assert message =~ "1 of 2 answered."
    assert message =~ "ended without an answer: no answer came from annex within 24 hours."
  end

  @tag spec: "ontic.helpers.council_elsewhere"
  test "a refusal there ends that seat, and with nobody left there is no council", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)
    bad = Map.put(@there, "model", "nope")
    assert {:ok, %{members: [_, %{error: why}]}} = council(pm, [@here, bad])
    assert why =~ "On #{Instances.name()}: "
    assert eventually(fn -> heard(log, pm, "1 of 2 answered.") != [] end)
    assert [message] = heard(log, pm, "Council on")
    assert message =~ "has no model nope"

    assert {:error, "No member of the council started: " <> _} = council(pm, [bad, bad])
    assert length(Repo.all(Away)) == 1

    before = length(helpers())
    link!(%{may_write_here: false})
    assert {:error, "Member 2: Agents on annex may not write" <> _} = council(pm, [@here, @there])
    assert length(helpers()) == before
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
