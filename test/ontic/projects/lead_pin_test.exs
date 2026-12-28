defmodule Ontic.Projects.LeadPinTest do
  # Which machine leads a project, agreed between this machine, homebox, and annex.
  use OnticWeb.ConnCase, async: true

  @moduletag :projects

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [put_env: 2, seed!: 0]

  alias Ontic.{FleetStub, Instances, Projects, Threads}
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Projects.{Lead, LeadPin}
  alias OnticWeb.Peer.ReadController

  setup do
    FleetStub.use_stub!()
    # Seeded first: under another name the seeds rewrite this machine's one row, and every
    # test that makes a project waits for it.
    s = seed!()
    put_env(Ontic.Instances.Config, name: "homebox")

    # Its own project. Tests that change the seeded one can wait for each other.
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{slug: "fir-#{u}", name: "Fir", domain: s.triage.domain})

    %{s: s, project: project}
  end

  defp pin(number, machine, fields \\ %{}),
    do:
      Map.merge(
        %{"number" => number, "machine" => machine, "at" => "2026-12-20T10:00:00Z"},
        fields
      )

  defp reload(project), do: Projects.get(project.id, as: :owner)

  # annex as its snapshot shows it: the project, with the entry's fields.
  defp entry(project, fields) do
    base = %{"slug" => project.slug, "name" => "There", "domain" => to_string(project.domain)}

    own =
      case Ontic.Projects.Repository.of(project) do
        {:ok, key} -> %{"repo" => key}
        :none -> %{"no_repo" => true}
      end

    base |> Map.merge(own) |> Map.merge(fields)
  end

  defp annex!(entries, fields \\ %{}) do
    FleetStub.peer!("annex", %{allowed_domains: [:work, :personal]})
    Store.update("annex", &Map.merge(&1, %{status: :online, snapshot: %{"leads" => entries}}))
    Store.update("annex", &Map.merge(&1, fields))
  end

  @tag spec: "ontic.agents.lead_pin"
  test "the owner's tap writes the first number, once, and nothing else writes one", %{project: p} do
    {:ok, _agent} = Lead.ensure(:owner, p)
    assert LeadPin.read(reload(p)) == nil

    {:ok, p} = LeadPin.take(p)
    chat = Lead.chat(p)
    assert %{number: 1, machine: "homebox", here?: true, tied: nil} = first = LeadPin.read(p)
    assert {first.lead, first.name} == {chat.slug, chat.name}
    {:ok, again} = LeadPin.take(p)
    assert again.lead_pin == p.lead_pin

    # Another conversation leads: the number stays, and the pin names it.
    {:ok, thread} = Threads.create(p, %{title: "Plan"})
    :ok = Lead.lead_with(thread)
    assert %{number: 1, name: "Plan"} = pin = LeadPin.read(reload(p))
    assert pin.lead == thread.id

    # An agent cannot set it, nor can the owner by a field.
    refute :lead_pin in Projects.Project.__ledger__(:agent_writable)
    {:ok, same} = Projects.update(:owner, p, %{lead_pin: pin(9, "annex")})
    assert LeadPin.read(same).number == 1
  end

  @tag spec: "ontic.agents.lead_pin"
  test "a higher number is copied, a lower and a broken one change nothing", %{project: p} do
    {:ok, p} = LeadPin.take(p)
    {:ok, p} = LeadPin.learn(p, pin(3, "annex", %{"lead" => "x-pm", "name" => "X"}), "annex")
    assert %{number: 3, machine: "annex", here?: false, lead: "x-pm", name: "X"} = LeadPin.read(p)

    for sent <- [
          nil,
          %{},
          pin(2, "homebox"),
          pin("4", "annex"),
          pin(4, "An Nex"),
          pin(-1, "a"),
          "x"
        ] do
      assert {:ok, same} = LeadPin.learn(p, sent, "annex")
      assert same.lead_pin == p.lead_pin
    end

    # The next tap here goes over the highest number that is known.
    {:ok, p} = LeadPin.take(p)
    assert %{number: 4, machine: "homebox"} = LeadPin.read(p)
  end

  @tag spec: "ontic.agents.lead_pin"
  test "only the machine that the pin names renews its conversation", %{project: p} do
    {:ok, p} = LeadPin.learn(p, pin(3, "annex", %{"lead" => "new", "name" => "New"}), "annex")
    old = pin(3, "annex", %{"lead" => "old", "name" => "Old"})

    # cedar passes on an old copy.
    {:ok, p} = LeadPin.learn(p, old, "cedar")
    assert %{lead: "new", name: "New", number: 3} = LeadPin.read(p)

    {:ok, p} = LeadPin.learn(p, old, "annex")
    assert %{lead: "old", name: "Old", number: 3} = LeadPin.read(p)
  end

  @tag spec: "ontic.agents.lead_pin"
  test "a tie moves nothing, and the owner's next tap ends it on either machine", %{project: p} do
    {:ok, p} = LeadPin.take(p)

    # annex was made the lead while apart, and tells it. This machine has no snapshot of it.
    {:ok, p} = LeadPin.learn(p, pin(1, "annex"), "annex")
    assert %{number: 1, machine: "homebox", tied: "annex"} = LeadPin.read(p)
    {:ok, p} = LeadPin.take(p)
    assert %{number: 2, machine: "homebox", tied: nil} = LeadPin.read(p)

    # The same from a snapshot alone, before anything was learned from it.
    annex!([entry(p, %{"lead_pin" => pin(2, "annex")})])
    {:ok, p} = LeadPin.take(p)
    assert %{number: 3, machine: "homebox"} = LeadPin.read(p)

    # And when the machine that asks brings its own pin with the same number.
    {:ok, p} = LeadPin.take(p, :owner, pin(3, "cedar"))
    assert %{number: 4, machine: "homebox"} = LeadPin.read(p)
  end

  @tag spec: ["ontic.agents.lead_pin", "ontic.access.req.peer_read_api"]
  test "the snapshot sends the pin, empty when there is none, and a copy without a conversation",
       %{project: p} do
    sent = fn ->
      ReadController.build_snapshot()["leads"] |> Enum.find(&(&1["slug"] == p.slug))
    end

    assert %{"lead_pin" => nil} = sent.()
    {:ok, p} = LeadPin.take(p)
    lead = Lead.chat(p).slug
    assert %{"number" => 1, "machine" => "homebox", "lead" => ^lead} = sent.()["lead_pin"]

    {:ok, _} = LeadPin.learn(p, pin(2, "annex", %{"lead" => "x-pm", "name" => "X"}), "annex")

    assert %{"number" => 2, "machine" => "annex", "lead" => nil, "name" => nil} =
             sent.()["lead_pin"]
  end

  @tag spec: "ontic.agents.lead_pin"
  test "each linked machine's pin is found by the project, in its own domain", %{project: p} do
    other = if p.domain == :work, do: "personal", else: "work"
    annex!([entry(p, %{"lead_pin" => nil})])

    assert [%{machine: "annex", pin: nil}] = Remote.lead_pins(p)

    annex!([entry(p, %{"lead_pin" => pin(5, "annex")})])
    assert [%{machine: "annex", pin: %{"number" => 5}}] = Remote.lead_pins(p)
    annex!([entry(p, %{"lead_pin" => pin(5, "annex"), "domain" => other})])
    assert Remote.lead_pins(p) == []
    annex!([entry(p, %{})])
    assert [%{machine: "annex", pin: :older}] = Remote.lead_pins(p)
    refute LeadPin.sync?(Store.get("annex").snapshot)
  end

  @tag spec: "ontic.agents.lead_pin"
  test "a repository matches a project with another short name there", %{project: p} do
    u = System.unique_integer([:positive])
    attrs = %{slug: "oak-#{u}", name: "Oak", domain: p.domain, repo_key: "northwind/oak-#{u}"}
    {:ok, oak} = Projects.create(:owner, attrs)
    annex!([entry(oak, %{"slug" => "tree", "lead_pin" => pin(6, "annex")})])
    assert [%{machine: "annex", pin: %{"number" => 6}}] = Remote.lead_pins(oak)
  end

  describe "after a snapshot" do
    # annex answers the pin route with what it was sent.
    defp online!(entries) do
      test = self()

      FleetStub.online!("annex", FleetStub.snapshot() |> Map.put("leads", entries), fn conn ->
        if conn.request_path == "/peer/v1/operator/projects/lead" do
          conn = Plug.Parsers.call(conn, Plug.Parsers.init(parsers: [:json], json_decoder: Jason))
          send(test, {:sent, conn.body_params})
          Req.Test.json(conn, %{"pin" => conn.body_params["pin"]})
        else
          Plug.Conn.send_resp(conn, 404, "")
        end
      end)
    end

    @tag spec: "ontic.agents.lead_pin"
    test "a newer pin is learned", %{project: p} do
      online!([entry(p, %{"lead_pin" => pin(4, "annex", %{"lead" => "x-pm"})})])
      assert eventually(fn -> match?(%{number: 4, lead: "x-pm"}, LeadPin.read(reload(p))) end)
      refute_received {:sent, _}
    end

    @tag spec: "ontic.agents.lead_pin"
    test "an older one is sent ours, once in ten minutes", %{project: p} do
      {:ok, p} = LeadPin.take(p)
      online!([entry(p, %{"lead_pin" => nil})])
      assert_receive {:sent, %{"pin" => %{"number" => 1, "machine" => "homebox"}} = body}, 5_000
      assert body["slug"] == p.slug
      refute body["take"]

      pid = Ontic.Fleet.Peer.whereis("annex")
      assert eventually(fn -> :sys.get_state(pid).pins == nil end)
      %{gen: gen, pins_sent: sent} = :sys.get_state(pid)
      assert map_size(sent) == 1
      assert LeadPin.sync("annex", sent) == sent
      send(pid, {:fleet_stream, gen, "event: invalidate\ndata: {}\n\n"})
      refute_receive {:sent, _}, 200
    end

    @tag spec: "ontic.agents.lead_pin"
    test "an older Ontic and one without the project are sent nothing", %{project: p} do
      {:ok, p} = LeadPin.take(p)
      online!([entry(p, %{})])
      assert LeadPin.sync("annex", %{}) == %{}
      refute_received {:sent, _}
    end

    @tag spec: "ontic.agents.lead_pin"
    test "making annex the lead copies its answer here", %{project: p} do
      {:ok, p} = LeadPin.take(p)
      test = self()

      FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
        conn = Plug.Parsers.call(conn, Plug.Parsers.init(parsers: [:json], json_decoder: Jason))
        send(test, {:sent, conn.body_params})
        Req.Test.json(conn, %{"pin" => pin(2, "annex", %{"lead" => "x-pm"})})
      end)

      assert {:ok, p} = Remote.take_lead("annex", p)
      assert %{number: 2, machine: "annex", lead: "x-pm"} = LeadPin.read(p)
      assert_received {:sent, %{"take" => true, "pin" => %{"number" => 1}}}
    end
  end

  describe "POST /peer/v1/operator/projects/lead" do
    setup do
      FleetStub.write_key!("annex", "operator-key-for-tests")
      serves!(["work", "personal"])
    end

    defp serves!(domains) do
      entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
      File.write!(Instances.peers_path(), Jason.encode!([entry]))
      File.chmod!(Instances.peers_path(), 0o600)
    end

    defp ask(project, fields, status) do
      repo =
        case Ontic.Projects.Repository.of(project) do
          {:ok, key} -> key
          _none -> nil
        end

      body =
        Map.merge(
          %{
            "slug" => project.slug,
            "name" => project.name,
            "domain" => project.domain,
            "repo" => repo
          },
          fields
        )

      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", "Bearer operator-key-for-tests")
      |> put_req_header("content-type", "application/json")
      |> dispatch(
        OnticWeb.AgentEndpoint,
        :post,
        "/peer/v1/operator/projects/lead",
        Jason.encode!(body)
      )
      |> json_response(status)
    end

    @tag spec: "ontic.agents.lead_pin"
    test "takes the lead or learns a pin, and answers the one it has", %{s: s} do
      {:ok, p} =
        Projects.create(:owner, %{
          slug: "elm-#{System.unique_integer([:positive])}",
          name: "Elm",
          domain: s.triage.domain
        })

      # It has no lead yet and gets one.
      assert %{"pin" => %{"number" => 8, "machine" => "homebox", "lead" => lead}} =
               ask(p, %{"take" => true, "pin" => pin(7, "annex")}, 200)

      assert lead == Lead.chat(reload(p)).slug

      assert %{"pin" => %{"number" => 9, "machine" => "annex"}} =
               ask(p, %{"pin" => pin(9, "annex")}, 200)

      assert %{"pin" => %{"number" => 9}} = ask(p, %{"pin" => pin(2, "annex")}, 200)
      assert ask(p, %{}, 422)["error"] =~ "Send the pin"
    end

    @tag spec: "ontic.agents.lead_pin"
    test "a link that does not serve the domain changes nothing", %{project: p} do
      serves!([if(p.domain == :work, do: "personal", else: "work")])
      assert ask(p, %{"take" => true}, 422)["error"] =~ "is not linked for"
      serves!(["work", "personal"])
      absent = %{p | slug: "no-such-one", name: "None", repo_key: nil, workdir: nil}
      assert ask(absent, %{"take" => true}, 422)["error"] =~ "does not have that project"
      assert LeadPin.read(reload(p)) == nil
    end
  end

  @tag spec: ["ontic.agents.lead_pin", "ontic.agents.project_setup"]
  test "setting a project up elsewhere makes this machine the lead, unless one is", %{project: p} do
    {:ok, _agent} = Lead.ensure(:owner, p)
    {:ok, pinned} = LeadPin.first(p)
    assert %{number: 1, machine: "homebox"} = LeadPin.read(pinned)

    {:ok, other} =
      Projects.create(:owner, %{
        slug: "ash-#{System.unique_integer([:positive])}",
        name: "Ash",
        domain: p.domain
      })

    assert {:ok, %{lead_pin: nil} = other} = LeadPin.first(other)
    {:ok, _} = Lead.ensure(:owner, other)
    annex!([entry(other, %{"lead_pin" => pin(3, "annex")})])
    assert {:ok, %{lead_pin: nil}} = LeadPin.first(reload(other))
  end
end
