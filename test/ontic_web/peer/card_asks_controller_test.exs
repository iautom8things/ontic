defmodule OnticWeb.Peer.CardAsksControllerTest do
  # Questions about a card from another machine: a link hears of the cards of its own domain, and
  # an answer decides nothing.
  use OnticWeb.ConnCase, async: true

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, Attention, FleetStub, Holds, Projects, TestEnv}
  alias Ontic.Cards.Asks
  alias Ontic.Fleet.Remote
  alias OnticWeb.Peer.OperatorController

  @moduletag :web_platform
  @moduletag spec: "ontic.attention.linked_card_asks"

  setup do
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "operator-key")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    allow!(["work", "personal"])
    test = self()

    TestEnv.put(Asks,
      runner: fn _pick, _system, input ->
        send(test, {:asked, input})
        {:ok, %{text: ~s({"reply": "On Sunday."}), usage: %{}}}
      end
    )

    :ok
  end

  defp allow!(domains) do
    path = Ontic.Instances.peers_path()
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp card!(name, domain, linked? \\ false) do
    name = own(name)
    slug = name |> String.downcase() |> String.replace(" ", "-")
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})

    if linked?,
      do: {:ok, _} = Projects.update_autonomy(:owner, project, %{"linked_messages" => true})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name,
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: to_string(domain),
        permission: :ask
      })

    {:ok, thread} = Ontic.Threads.create(project, %{title: "Plan"}, by: :owner)
    thread |> Ecto.Changeset.change(agent_id: agent.id) |> Ontic.Repo.update!()
    session = session!(agent, %{thread_id: thread.id})
    row = %{agent_id: agent.id, session_id: session.id, project_id: project.id, turn: 1}

    {:ok, hold} =
      Holds.open_decision_ask(row, %{
        topic: name,
        question: "Sell #{name}?",
        options: [%{"label" => "Yes"}]
      })

    hold
  end

  defp call(method, hold, rest \\ "", body \\ %{}, key \\ "operator-key") do
    path = "/peer/v1/operator/approvals/decision_ask/decision-#{hold.ref}/asks#{rest}"

    conn =
      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", "Bearer #{key}")
      |> put_req_header("content-type", "application/json")
      |> dispatch(
        OnticWeb.AgentEndpoint,
        method,
        path,
        if(method == :post, do: Jason.encode!(body))
      )

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp digest(hold) do
    row = Attention.row(Attention.state(fleet: false), "decision-" <> hold.ref)
    Remote.digest(OperatorController.detail(row))
  end

  test "a question is answered here, once for one key, and the card waits on" do
    hold = card!("Kites", :work)
    seen = digest(hold)
    body = %{question: "When?", digest: seen, idempotency_key: "one"}

    assert {200, %{"ask" => %{"status" => "thinking", "id" => id, "n" => 1}}} =
             call(:post, hold, "", body)

    assert {200, %{"ask" => %{"id" => ^id}}} = call(:post, hold, "", body)

    eventually(fn ->
      match?({200, %{"asks" => [%{"status" => "done"}]}}, call(:get, hold))
    end)

    assert {200, %{"asks" => [%{"reply" => "On Sunday."}]}} = call(:get, hold)

    assert {200, %{"waiting" => true, "digest" => ^seen, "detail" => %{"hold" => _}}} =
             call(:get, hold)

    assert Holds.get(hold.ref).status == :pending
    assert hd(Asks.list("decision-" <> hold.ref)).asked_by == "peer:annex"
    assert {200, %{"outcome" => "stopped"}} = call(:post, hold, "/stop")
  end

  test "a machine that has the login gets what an answer is read from, and nothing is asked here" do
    hold = card!("Kites", :work)
    folder = Ontic.TestTmp.physical_dir!("kites")
    File.write!(Path.join(folder, "price.txt"), "A kite costs 12.\n")

    Ontic.Sessions.Session
    |> Ontic.Repo.get!(hold.session_id)
    |> Ecto.Changeset.change(cwd: folder, worktree: nil)
    |> Ontic.Repo.update!()

    seen = digest(hold)

    assert {200, %{"card" => card, "folders" => [^folder], "conversation" => _}} =
             call(:post, hold, "/source", %{digest: seen, read: []})

    assert card =~ "Sell"

    read = [%{read: "price.txt"}, %{read: "/etc/hosts"}]

    assert {200, %{"files" => [%{"text" => price}, %{"text" => hosts}]}} =
             call(:post, hold, "/source", %{digest: seen, read: read})

    assert price =~ "A kite costs 12."
    assert hosts == "/etc/hosts is not there, or it is not shown."

    assert {409, _} = call(:post, hold, "/source", %{digest: "old"})
    assert Asks.list("decision-" <> hold.ref) == []
    refute_received {:asked, _}
  end

  test "a card that changed or no longer waits takes none" do
    hold = card!("Kites", :work)

    assert {409, %{"error" => "The card changed" <> _}} =
             call(:post, hold, "", %{question: "When?", digest: "old"})

    seen = digest(hold)
    {:ok, _} = Holds.deny(:owner, hold.ref, nil)
    assert {410, _} = call(:post, hold, "", %{question: "When?", digest: seen})
    assert {200, %{"waiting" => false, "asks" => []}} = call(:get, hold)
    refute_received {:asked, _}
  end

  @tag spec: "ontic.access.req.one_domain_link"
  test "a link for work asks about work alone, also in a project that was opened to it" do
    work = card!("Kites", :work)
    personal = card!("Garden", :personal)
    opened = card!("Larkspur", :personal, true)
    digests = Map.new([work, personal, opened], &{&1.ref, digest(&1)})
    allow!(["work"])

    ask = fn hold -> call(:post, hold, "", %{question: "When?", digest: digests[hold.ref]}) end
    assert {200, _} = ask.(work)
    assert_receive {:asked, _}
    eventually(fn -> match?({200, %{"asks" => [%{"status" => "done"}]}}, call(:get, work)) end)

    for {hold, status} <- [{personal, 410}, {opened, 403}] do
      source = call(:post, hold, "/source", %{digest: digests[hold.ref]})

      for {got, body} <- [ask.(hold), source, call(:get, hold), call(:post, hold, "/stop")] do
        assert got == status
        refute inspect(body) =~ "Garden" or inspect(body) =~ "Larkspur"
      end

      assert Asks.list("decision-" <> hold.ref) == []
    end

    refute_received {:asked, _}
  end

  test "an agent's key asks nothing" do
    hold = card!("Kites", :work)

    assert {403, _} =
             call(:post, hold, "", %{question: "When?", digest: digest(hold)}, "work-key")

    assert {403, _} = call(:get, hold, "", %{}, "work-key")
  end
end
