Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.Peer.UnevenLinkTest do
  # A link whose two entries differ: this machine lets annex see work and personal, and annex
  # lets this one see work alone. Agents have what both entries have, in both directions, and
  # the owner's pages what the machine that answers allows.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.domains.req.uneven_link"

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, FakeHarness, FleetStub, Instances, Messages, Projects, Repo, Threads}
  alias Ontic.Events.Linked, as: Events

  alias Ontic.Fleet.{
    AgentRpc,
    FactSync,
    Line,
    Outbox,
    Peer,
    Remote,
    Served,
    Shown,
    Store,
    Tickets
  }

  alias Ontic.Projects.{Lead, LeadPin}
  alias Ontic.Tools.{Context, Conversations, Status}
  alias Ontic.Workers.Machines

  @both [:work, :personal]
  @asker "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11"

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    FleetStub.use_stub!()
    link!(@both, [:work])
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)

    opened = project!("Larkspur")
    {:ok, opened} = Projects.update_autonomy(:owner, opened, %{"linked_messages" => true})
    closed = project!("Quillfeather")

    {:ok,
     opened: opened,
     closed: closed,
     pm: agent!("larkspur-pm", opened),
     clerk: agent!("quillfeather-pm", closed)}
  end

  test "while Ontic starts there is no table yet, and then no machine has said anything" do
    assert Served.theirs("annex") == [:work]
    assert Served.theirs("annex", :no_such_table) == nil
  end

  # The entry here, and what annex said of its own.
  defp link!(own, theirs, fields \\ %{}) do
    FleetStub.link!("annex", own)
    FleetStub.peer!("annex", Map.merge(%{allowed_domains: own, status: :online}, fields))
    if theirs, do: Served.learn("annex", [Enum.join(theirs, ",")])
  end

  defp project!(name) do
    {:ok, project} =
      Projects.create(:owner, %{name: name, slug: String.downcase(name), domain: :personal})

    project
  end

  defp agent!(slug, project) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug,
        name: slug <> " agent",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    agent
  end

  defp thread!(project, agent) do
    {:ok, thread} = Threads.create(project, %{title: "A plan"}, by: :owner)
    thread |> Ecto.Changeset.change(agent_id: agent.id) |> Repo.update!()
  end

  defp caller(agent, project),
    do:
      agent
      |> session!(%{project_id: project.id, domain: :personal, profile: "personal"})
      |> Context.for_session()

  # annex asks this machine with the key of `domain`, and says of its own entry what `says` has.
  # Both ends keep their keys in one folder here, so the request of the one is that of the other.
  defp call(domain, method, path, params \\ %{}, opts \\ []) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      answer = conn |> as_annex(opts) |> endpoint()
      send(test, {:answer, answer})
      said_by_annex(answer)
    end)

    peer = %{name: "annex", ssh_target: "me@annex", enabled: true, allowed_domains: @both}
    from = %{agent: "coordinator", session_id: @asker}
    AgentRpc.request(peer, domain, method, path, params, from)
    assert_received {:answer, answer}
    answer
  end

  defp as_annex(conn, opts) do
    conn = put_req_header(conn, "x-ontic-peer", "annex")
    conn = if opts[:no_key], do: delete_req_header(conn, "authorization"), else: conn

    case Keyword.get(opts, :says, "work") do
      nil -> delete_req_header(conn, "x-ontic-serves")
      says -> put_req_header(conn, "x-ontic-serves", says)
    end
  end

  defp endpoint(conn), do: OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))

  # What comes back is this machine's answer, which annex alone reads.
  defp said_by_annex(answer) do
    headers = List.keydelete(answer.resp_headers, "x-ontic-serves", 0)
    %{answer | resp_headers: headers}
  end

  # Every question that leaves reaches the test with the domain whose key it carries.
  defp serve(body) do
    test = self()

    keys =
      for domain <- @both, into: %{}, do: {File.read!(AgentRpc.key_path("annex", domain)), domain}

    Req.Test.stub(Ontic.Req, fn conn ->
      [sent] = get_req_header(conn, "authorization")

      domain =
        Enum.find_value(keys, fn {key, domain} -> String.ends_with?(sent, key) && domain end)

      send(test, {:asked, conn.request_path, domain})
      Req.Test.json(conn, body)
    end)
  end

  describe "the two machines tell each other what their entries allow" do
    test "a request and its answer both say it, and it counts at once" do
      link!(@both, nil)
      answer = call(:work, :get, "/threads", %{}, says: "work")
      assert json_response(answer, 200)
      assert get_resp_header(answer, "x-ontic-serves") == ["work,personal"]
      assert Served.theirs("annex") == [:work]

      assert call(:personal, :get, "/threads").status == 422
      assert call(:personal, :get, "/threads", %{}, says: "work,personal").status == 200
      assert Served.theirs("annex") == @both
    end

    test "a request without its key and words that are no domains teach nothing" do
      assert call(:work, :get, "/threads", %{}, says: "personal", no_key: true).status == 401

      assert call(:work, :get, "/threads", %{}, says: "all").status ==
               200

      assert Served.theirs("annex") == [:work]
    end

    test "an answer to an agent's question teaches it too" do
      link!(@both, nil)
      test = self()

      Req.Test.stub(Ontic.Req, fn conn ->
        send(test, {:said, get_req_header(conn, "x-ontic-serves")})
        conn |> put_resp_header("x-ontic-serves", "work") |> Req.Test.json(%{"threads" => []})
      end)

      {:ok, peer} = AgentRpc.peer("annex")
      assert peer.allowed_domains == @both
      from = %{agent: "larkspur-pm", session_id: @asker}
      assert {:ok, _} = AgentRpc.request(peer, :work, :get, "/threads", %{}, from)
      assert_received {:said, ["work,personal"]}
      assert {:ok, %{allowed_domains: [:work]}} = AgentRpc.peer("annex")
    end

    test "a machine that never said it counts by the entry here, and a reload keeps what it said" do
      Store.replace(Store.list())
      assert Shown.agents("annex") == [:work]
      link!(@both, nil)
      assert Shown.agents("annex") == @both
    end
  end

  describe "agents there" do
    test "list, read and reach as over a link for work alone", c do
      plan = thread!(c.opened, c.pm)
      hidden = thread!(c.closed, c.clerk)
      answer = call(:work, :get, "/threads")
      rows = for row <- json_response(answer, 200)["threads"], do: row["to"]
      assert plan.id in rows and c.pm.slug in rows
      refute hidden.id in rows
      refute answer.resp_body =~ ~r/quillfeather/i

      for path <- ["/threads", "/recall", "/workers/status"] do
        why = json_response(call(:personal, :get, path), 422)["error"]
        assert why =~ "annex does not let"
      end
    end

    test "write to the shared project and to no other personal one" do
      deliver = fn to ->
        call(:work, :post, "/messages/deliver", %{
          "message_id" => "msg-" <> Ecto.UUID.generate(version: 7),
          "to" => to,
          "text" => "It is ready.",
          "via" => "messages.send",
          "sender_session_id" => @asker,
          "sender_name" => "Coordinator"
        })
      end

      assert json_response(deliver.("larkspur-pm"), 200)["session_id"]
      closed = json_response(deliver.("quillfeather-pm"), 422)["error"]
      none = json_response(deliver.("no-such"), 422)["error"]
      assert closed == String.replace(none, "no-such", "quillfeather-pm")
    end

    test "ask over an open stream by the same rule, and the owner's tickets go by the entry here" do
      ask = &Line.answer("annex", %{"kind" => &1, "domain" => "personal", "params" => %{}})
      assert {422, why} = ask.("threads")
      assert why =~ "personal"
      assert {200, _boards} = ask.("tickets")
    end
  end

  describe "agents here" do
    test "a message of the shared project goes as work, and another personal one stays", c do
      send = &Messages.send(&1, "annex/coordinator", "Is it ready?", "messages.send")
      sender = caller(c.pm, c.opened)
      assert {:ok, _} = send.(sender)
      query = from o in Outbox, where: o.sender_session_id == ^sender.session.id
      assert Repo.one!(query).sender_domain == :work

      assert {:error, why} = send.(caller(c.clerk, c.closed))
      assert why =~ "for work only"
    end

    test "lists and conversations there are asked for with the work key", c do
      ctx = caller(c.pm, c.opened)
      serve(%{"threads" => [], "sessions" => []})

      assert ctx.scope == {:agent, :personal}

      for {module, tool, args} <- [
            {Status, "status.threads", %{}},
            {Conversations, "conversations.read", %{"session" => @asker}}
          ] do
        module.call(tool, Map.put(args, "instance", "annex"), ctx)
        assert_received {:asked, _path, :work}
        refute_received {:asked, _path, :personal}
      end
    end

    test "the list of machines names the domains that agents have", c do
      {:ok, %{instances: rows}} = Status.call("status.instances", %{}, caller(c.pm, c.opened))
      assert Enum.find(rows, &(&1.name == "annex")).allowed_domains == ["work"]
    end

    test "facts, starts, swarms and events cross for work alone" do
      assert FactSync.domains("annex") == [:work]
      refute FactSync.allowed?("annex", :personal)

      link!(@both, [:work], %{
        snapshot: %{"at" => nil, "capabilities" => %{"start_places" => true}}
      })

      assert Machines.linked(:personal) == []

      assert {:error, why} = Ontic.Swarms.Linked.check("annex", :personal)
      assert why =~ "serves nothing personal"

      assert {:ok, _} = Events.peer("annex", :work)
      assert {:error, _} = Events.peer("annex", :personal)
      refute Events.serves_both?("annex")
    end
  end

  describe "the owner's pages" do
    test "there read what the entry here allows", c do
      hidden = thread!(c.closed, c.clerk)

      FleetStub.serve(
        &send_resp(&1, 404, ""),
        &(&1 |> as_annex([]) |> endpoint() |> said_by_annex())
      )

      start_supervised!({Peer, name: "annex", callers: [self()]})
      assert_receive {:events_opened, _}, 5_000
      {:ok, req} = Peer.rpc("annex")
      {:ok, answer} = Req.get(req, url: "/peer/v1/operator/threads/#{hidden.id}")
      assert answer.status == 200
      assert Served.theirs("annex") == [:work]
    end

    test "here show what the other machine allows, and agents here hear nothing of it", c do
      leads = [
        %{
          "slug" => "quillfeather",
          "domain" => "personal",
          "no_repo" => true,
          "lead" => %{"slug" => "quillfeather-pm", "name" => "Quill PM"},
          "lead_pin" => %{"number" => 1, "machine" => "annex", "at" => "2026-12-20T10:00:00Z"}
        }
      ]

      link!([:work], @both, %{snapshot: %{"leads" => leads, "capabilities" => %{}}})

      assert [%{domains: @both}] = Tickets.machines()
      assert Remote.thread_machines(:personal) == ["annex"]
      assert Remote.domain(Store.get("annex")) == nil
      assert [_] = Remote.of_project(c.closed).leads
      assert Shown.agents("annex") == [:work]
      assert Lead.linked(c.closed) == []
      LeadPin.sync("annex", %{})
      assert LeadPin.elsewhere(Repo.reload!(c.closed)) == nil

      # The same list counts once agents have the domain on both sides.
      link!(@both, @both, %{snapshot: %{"leads" => leads, "capabilities" => %{}}})
      assert [%{machine: "annex", to: "annex/quillfeather-pm"}] = Lead.linked(c.closed)
      LeadPin.sync("annex", %{})
      assert %{machine: "annex"} = LeadPin.elsewhere(Repo.reload!(c.closed))
    end
  end

  describe "a shared personal project has one lead" do
    # What annex says of its own project of the same name.
    defp said_there(project, number, machine) do
      %{
        "slug" => project.slug,
        "domain" => "personal",
        "no_repo" => true,
        "opened" => true,
        "lead" => %{"slug" => "there-pm", "name" => "PM there"},
        "lead_pin" => %{
          "number" => number,
          "machine" => machine,
          "lead" => "there-pm",
          "at" => "2026-12-20T10:00:00Z"
        }
      }
    end

    defp annex_says!(entries),
      do: link!([:work], @both, %{snapshot: %{"leads" => entries, "capabilities" => %{}}})

    test "where the entry here is for work alone: the newer pin wins, in both directions", c do
      {:ok, ours} = LeadPin.take(c.opened)
      {:ok, _} = LeadPin.take(c.closed)
      assert LeadPin.elsewhere(ours) == nil

      annex_says!([
        said_there(c.opened, 2, "annex"),
        %{said_there(c.closed, 2, "annex") | "opened" => false}
      ])

      LeadPin.sync("annex", %{})
      assert %{machine: "annex", to: "annex/there-pm"} = LeadPin.elsewhere(Repo.reload!(c.opened))
      assert [%{machine: "annex"}] = Lead.linked(c.opened)

      # Agents here have no link for the closed one, so nobody stands down for it.
      assert LeadPin.elsewhere(Repo.reload!(c.closed)) == nil

      # The owner takes it back here, and annex hears so.
      {:ok, ours} = LeadPin.take(Repo.reload!(c.opened))
      assert ours.lead_pin["number"] == 3
      test = self()

      leads = [
        said_there(c.opened, 2, "annex"),
        %{said_there(c.closed, 9, "annex") | "opened" => false}
      ]

      FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "leads", leads), fn conn ->
        conn = Plug.Parsers.call(conn, Plug.Parsers.init(parsers: [:json], json_decoder: Jason))
        send(test, {:sent, conn.request_path, conn.body_params})
        Req.Test.json(conn, %{"pin" => conn.body_params["pin"]})
      end)

      assert_receive {:sent, "/peer/v1/operator/projects/lead", body}, 5_000

      assert %{"slug" => "larkspur", "pin" => %{"number" => 3, "lead" => "larkspur-pm" <> _}} =
               body

      refute_received {:sent, "/peer/v1/operator/projects/lead", _closed}
      assert LeadPin.elsewhere(Repo.reload!(c.opened)) == nil
    end

    test "where the entry here is for both: the other machine reads the pin and sends its own",
         c do
      {:ok, _} = LeadPin.take(c.opened)
      ask = &(&1 |> as_annex([]) |> endpoint() |> said_by_annex())
      FleetStub.serve(ask, ask)
      start_supervised!({Peer, name: "annex", callers: [self()]})
      assert_receive {:events_opened, _}, 5_000
      {:ok, req} = Peer.rpc("annex")

      {:ok, %{body: body}} = Req.get(req, url: "/peer/v1/snapshot", params: [shared: 1])
      leads = Map.new(Jason.decode!(body)["leads"], &{&1["slug"], &1})
      assert %{"opened" => true, "lead_pin" => %{"number" => 1}} = leads["larkspur"]
      refute Map.has_key?(leads["quillfeather"], "opened")

      asked = %{
        slug: "larkspur",
        name: "Larkspur",
        domain: "personal",
        repo: nil,
        pin: said_there(c.opened, 2, "annex")["lead_pin"]
      }

      {:ok, answer} = Req.post(req, url: "/peer/v1/operator/projects/lead", json: asked)
      assert answer.status == 200
      assert %{machine: "annex"} = LeadPin.elsewhere(Repo.reload!(c.opened))
    end
  end

  test "with no domain in both entries nothing of agents crosses, in words", c do
    link!([:personal], [:work])
    assert {:error, why} = AgentRpc.peer("annex")
    assert why =~ "share no domain"

    assert {:error, why} =
             Messages.send(caller(c.pm, c.opened), "annex/coordinator", "Hi.", "messages.send")

    assert why =~ "share no domain"
    assert call(:personal, :get, "/threads").status == 422
    assert Instances.only_domain("annex") == :personal
  end
end
