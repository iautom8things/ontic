defmodule OnticWeb.Peer.NoDomainLinkTest do
  # A machine with an operator key here that peers.json does not list, so its link has no domain.
  # Every operator route is walked, so a new one cannot forget it.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.link_without_domain"

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{FleetStreamAdapter, FleetStub, Instances, Ledger, Repo, ToolsHelpers}
  alias Ontic.Fleet.{Line, Outbox, Peer}
  alias Ontic.Workers.Worker
  alias OnticWeb.Peer.Scope

  # What stays open for such a machine. A route that joins these carries nothing of this one's.
  @open ~w(answers/:id events line/:id outbox/ack outbox/file outbox/pending
           restarting)

  setup do
    FleetStub.use_stub!(heartbeat_ms: 60_000)
    FleetStub.write_key!("annex", Ecto.UUID.generate())
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "[]")
    File.chmod!(path, 0o600)
    s = ToolsHelpers.seed!()
    %{s: s, session: ToolsHelpers.session!(s.pm)}
  end

  defp request(method, path, params) do
    key = "annex" |> Peer.key_path(:operator) |> File.read!()

    build_conn(method, path, params)
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
  end

  defp call(method, path, params \\ %{}),
    do: method |> request(path, params) |> OnticWeb.AgentEndpoint.call([])

  defp routes do
    for %{path: "/peer/v1/" <> path} = route <- Phoenix.Router.routes(OnticWeb.AgentRouter),
        not String.starts_with?(path, "agent/"),
        do: %{
          verb: route.verb,
          path: path,
          rule: Scope.rule(route.plug, route.plug_opts)
        }
  end

  # The things that are there, so a refusal is not one of a thing that is missing.
  defp filled(path, session) do
    for {part, value} <- [
          {"projects/:slug", "projects/triage"},
          {":slug", "triage-pm"},
          {"sessions/:id", "sessions/" <> session.id}
        ],
        reduce: path do
      path -> String.replace(path, part, value)
    end
    |> String.replace(~r/:[a-z_]+/, "one")
  end

  test "every route refuses it but the few that are meant for it", %{session: session} do
    {open, shut} = Enum.split_with(routes(), &(&1.rule in [:open, :snapshot]))

    assert open |> Enum.filter(&(&1.rule == :open)) |> Enum.map(& &1.path) |> Enum.sort() == @open
    assert length(shut) > 90
    changes = Repo.aggregate(Ledger.Change, :count)

    for %{verb: verb, path: path, rule: rule} <- shut do
      conn = call(verb, "/peer/v1/" <> filled(path, session))
      assert conn.status == 403, "#{rule} #{verb} #{path} answers #{conn.status}"
      assert json_response(conn, 403)["error"] =~ "shows annex nothing"
    end

    assert Repo.aggregate(Ledger.Change, :count) == changes
  end

  test "the snapshot says that this machine is there, and names nothing", %{s: s} do
    worker = %Worker{
      ticket_ref: "quarry-7",
      ticket_id: "quarry-7",
      title: "Quarry work",
      project_id: s.triage.id,
      domain: :work,
      board: "/tmp/quarry",
      repo: "/tmp/quarry",
      queued_at: DateTime.utc_now(),
      status: :started
    }

    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker", fn _change -> {:ok, Repo.insert!(worker)} end)

    for query <- ["", "?domains=work", "?domains=personal", "?shared=1"] do
      conn = call(:get, "/peer/v1/snapshot" <> query)
      snapshot = json_response(conn, 200)
      assert snapshot["instance"] == Instances.name()

      for key <- ~w(waiting snoozed answered agents leads workers flows pr_watches logins),
          do: assert(snapshot[key] == [], key)

      can = snapshot["capabilities"]
      assert %{"skills" => nil, "mounts" => nil, "operator" => nil} = can
      assert Enum.all?(can["profiles"], fn {_harness, names} -> names == [] end)
      assert %{"updates" => false, "machine_check" => false, "settings" => false} = can
      refute conn.resp_body =~ ~r/triage|quarry/i
    end
  end

  test "only the owner's update of all machines passes" do
    for ask <- ~w(now restart check back approve pause resume on),
        do: assert(call(:post, "/peer/v1/operator/updates", %{ask: ask}).status == 403)

    assert call(:post, "/peer/v1/operator/updates", %{ask: "update"}).status != 403
  end

  test "it gets the messages meant for it, holds its stream open and answers over it", %{
    session: session
  } do
    from = Ontic.Tools.Context.for_session(session)
    {:ok, %{message_id: id}} = Ontic.Messages.send(from, "annex/env-pm", "Hello", "messages.send")

    assert %{"messages" => [%{"message_id" => ^id}]} =
             :get |> call("/peer/v1/outbox/pending") |> json_response(200)

    receipt = %{"message_id" => id, "status" => "delivered"}
    assert call(:post, "/peer/v1/outbox/ack", %{"results" => [receipt]}).status == 200
    assert Repo.get_by!(Outbox, message_id: id).status != :queued

    test = self()

    start_supervised!(
      {Task,
       fn ->
         Process.put(:"$callers", [test])

         request(:get, "/peer/v1/events", %{"asks" => "messages"})
         |> FleetStreamAdapter.wrap(test, 1)
         |> OnticWeb.AgentEndpoint.call([])
       end}
    )

    eventually(fn -> Line.open?("annex") end)
    asked = Task.async(fn -> Line.ask("annex", :work, {"messages", %{"q" => "x"}}, 5_000) end)
    assert "event: ask" <> _ = question = asked_for()
    [json] = Regex.run(~r/data: (.+)/, question, capture: :all_but_first)
    answer = %{"status" => 200, "body" => %{"hits" => []}}
    assert call(:post, "/peer/v1/answers/#{Jason.decode!(json)["id"]}", answer).status == 200
    assert Task.await(asked) == {:ok, 200, %{"hits" => []}}
  end

  defp asked_for do
    assert_receive {:fleet_stream, 1, chunk}, 5_000
    if chunk =~ "\"kind\"", do: chunk, else: asked_for()
  end
end
