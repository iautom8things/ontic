defmodule Ontic.Tools.MachineSwitchesTest do
  # The switches of a machine's card, set by an agent (ontic.tools.machine_switches). The other
  # machine is this one: each request goes to its own agent endpoint.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :tools
  @moduletag spec: "ontic.tools.machine_switches"

  import Ontic.ToolsHelpers, only: [session!: 2, ctx: 1]

  alias Ontic.{Domains, FleetStub, Instances, Projects, Repo, Settings, Terminals, Tools}
  alias Ontic.Ledger.Change

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.clean_secrets(%{})
    s = Ontic.ToolsHelpers.seed!()
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    Ontic.TestEnv.put(Terminals, backends: [])
    link!(%{})
    {:ok, s: s, chief: caller(s.chief)}
  end

  defp caller(agent, more \\ %{}),
    do: agent |> session!(Map.merge(%{profile: "personal", harness: :claude}, more)) |> ctx()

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

  defp set(ctx, args), do: Tools.call(ctx, "machine.switches", args)
  defp entry, do: Instances.peers_path() |> File.read!() |> Jason.decode!() |> hd()
  defp listed?(ctx), do: Enum.any?(Tools.list(ctx), &(&1["name"] == "machine_switches"))

  # The last change that an agent made, here or from the other machine.
  defp last_change do
    Change
    |> Repo.all()
    |> Enum.filter(&(to_string(&1.actor_kind) =~ "agent"))
    |> Enum.max_by(& &1.at, DateTime)
  end

  test "without a switch it reads how all stand and changes nothing", c do
    before = Repo.aggregate(Change, :count)

    assert {:ok, %{terminals: true, changed: [], links: [link]}} = set(c.chief, %{})
    assert link == %{link: "annex", allow_terminals: true}
    assert Repo.aggregate(Change, :count) == before
  end

  test "it sets the machine's own, says what changed, and the history has the agent", c do
    assert {:ok, %{terminals: false, changed: [_off]}} = set(c.chief, %{"terminals" => false})
    refute Terminals.on?()
    assert %{actor_kind: kind, actor_id: id} = last_change()
    assert {to_string(kind), id} == {"agent", c.chief.agent.id}

    # What stands so already is no change.
    assert {:ok, %{changed: []}} = set(c.chief, %{"terminals" => false})
    assert {:ok, %{changed: [on]}} = set(c.chief, %{"terminals" => true})
    assert on =~ "on."
    assert Settings.Resolve.committed()["terminals"].value
  end

  test "on a link it turns terminals off and on again", c do
    assert {:ok, %{links: [%{allow_terminals: false}]}} =
             set(c.chief, %{"link" => "annex", "allow_terminals" => false})

    assert %{"may_terminal_here" => false, "terminals_off" => true} = entry()
    assert last_change().reason =~ "from annex: off"

    assert {:ok, %{links: [%{allow_terminals: true}]}} =
             set(c.chief, %{"link" => "annex", "allow_terminals" => true})

    refute is_map_key(entry(), "may_terminal_here")
    refute is_map_key(entry(), "terminals_off")
  end

  @tag spec: ["ontic.tools.machine_switches", "ontic.workers.keeps_ask"]
  test "while an agent that asks starts no free one, no agent turns either on, and off stays",
       c do
    on = &%{"link" => "annex", "allow_terminals" => &1}
    :ok = Ontic.Safety.Switches.switch(:owner, :ask_first, false)
    # What stands so already is no change.
    assert {:ok, %{changed: []}} = set(c.chief, %{"terminals" => true})
    assert {:ok, %{changed: [_off]}} = set(c.chief, on.(false))
    assert {:ok, %{changed: [_off]}} = set(c.chief, %{"terminals" => false})

    for args <- [%{"terminals" => true}, on.(true)] do
      assert {:error, "No agent turns terminals on" <> _} = set(c.chief, args)
    end

    actor = {:remote_agent, "annex", "chief-of-staff", Ecto.UUID.generate(), :personal}
    link!(%{whole_machine: true, may_terminal_here: false, terminals_off: true})

    assert {:error, "No agent turns terminals on" <> _} =
             Ontic.Tools.Machine.for_link(%{"terminals" => true}, actor, nil)

    refute Terminals.on?()
    refute Instances.may_terminal_here?("annex")
  end

  test "it gives a link no right that the link does not have", c do
    link!(%{may_start_here: false, whole_machine: false})

    # Nothing is changed when one of them cannot be.
    assert {:error, why} =
             set(c.chief, %{"terminals" => false, "link" => "annex", "allow_terminals" => true})

    assert why =~ "Only the owner gives it"
    assert why =~ "Change this link"
    assert Terminals.on?()
    refute Instances.may_terminal_here?("annex")
  end

  test "a wrong name, a missing one and a wrong value change nothing", c do
    for args <- [
          %{"link" => "attic", "allow_terminals" => false},
          %{"allow_terminals" => false},
          %{"link" => "annex", "allow_terminals" => "no"}
        ] do
      assert {:error, why} = set(c.chief, args)
      assert why =~ "Nothing was changed."
    end

    assert Instances.may_terminal_here?("annex")
  end

  test "only the lead of a project, the chief of staff and the Operator have it", c do
    lead = caller(c.s.pm, %{project_id: c.s.triage.id})
    {:ok, _} = Projects.update(:owner, c.s.triage, %{lead_agent_id: c.s.pm.id})
    assert listed?(c.chief)
    assert listed?(lead)
    assert listed?(caller(Ontic.Operator.agent()))

    worker = caller(c.s.worker, %{kind: :worker, project_id: c.s.triage.id})
    refute listed?(worker)
    assert {:error, _} = set(worker, %{"terminals" => false})
    assert Terminals.on?()
  end

  test "another machine does it for the one that manages it, and for no other", c do
    FleetStub.write_key!("annex", "made-up-work", :agent_work)
    FleetStub.write_key!("annex", "made-up-personal", :agent_personal)
    Req.Test.stub(Ontic.Req, &there/1)

    assert {:ok, %{"instance" => "annex", "changed" => [_], "terminals" => false}} =
             set(c.chief, %{"instance" => "annex", "terminals" => false})

    refute Terminals.on?()
    assert to_string(last_change().actor_kind) =~ "remote"

    link!(%{whole_machine: false})
    assert {:error, why} = set(c.chief, %{"instance" => "annex", "terminals" => true})
    assert why =~ "does not let annex manage it"
    refute Terminals.on?()
  end

  defp there(conn) do
    [key] = get_req_header(conn, "authorization")
    {:ok, body, _conn} = Plug.Conn.read_body(conn)

    answer =
      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", key)
      |> put_req_header("x-ontic-agent", "chief-of-staff")
      |> put_req_header("x-ontic-session", Ecto.UUID.generate())
      |> put_req_header("content-type", "application/json")
      |> dispatch(OnticWeb.AgentEndpoint, :post, conn.request_path, body)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(answer.status, answer.resp_body)
  end
end
