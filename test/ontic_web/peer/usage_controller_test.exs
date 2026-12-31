defmodule OnticWeb.Peer.UsageControllerTest do
  # What a linked machine learns of the sums here: only of the domains the link serves.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.linked_usage"

  alias Ontic.{Domains, FleetStub, Instances, Projects, Repo, ToolsHelpers}
  alias Ontic.Sessions.Turn

  setup do
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)
    seeded
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp call(params, status \\ 200, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/operator/usage", params)
    |> json_response(status)
  end

  defp spent!(agent, project, profile, domain, input, usage \\ %{}, tools \\ %{}) do
    session =
      ToolsHelpers.session!(agent, %{
        turn: 0,
        harness: :claude,
        profile: profile,
        domain: domain,
        project_id: project.id
      })

    Repo.insert!(%Turn{
      session_id: session.id,
      seq: 1,
      by: :owner,
      started_at: DateTime.add(DateTime.utc_now(), -3600),
      project_id: project.id,
      usage: Map.merge(%{"input" => input, "output" => 0}, usage),
      ended_at: DateTime.add(DateTime.utc_now(), -3540),
      tools: tools
    })
  end

  defp inputs(answer), do: answer["by_profile"] |> Enum.map(& &1["input"]) |> Enum.sort()

  test "a link for one domain counts only what is of that domain by project and by login",
       %{pm: pm, triage: triage} do
    {:ok, home} = Projects.create(:owner, %{slug: "shed", name: "Shed", domain: :personal})
    spent!(pm, triage, "work", :work, 100, %{"cost_usd" => 1.5})
    spent!(pm, home, "home", :personal, 20)
    # A work login in a personal project, and a login that is personal by now.
    spent!(pm, home, "work", :work, 3)
    spent!(pm, triage, "home", :work, 4)

    link!(["work"])
    answer = call(%{"range" => "week"})
    assert inputs(answer) == [100]
    assert [%{"slug" => "triage", "cost_usd" => 1.5, "reported" => true}] = answer["by_project"]
    refute inspect(answer) =~ "Shed"
    assert inputs(call(%{"range" => "week", "domain" => "work"})) == [100]
    assert inputs(call(%{"range" => "week", "domain" => "personal"})) == []

    link!(["work", "personal"])
    assert Enum.sum(inputs(call(%{"range" => "week"}))) == 127
    personal = call(%{"range" => "week", "domain" => "personal"})
    assert [%{"cost_usd" => nil, "input" => 20, "profile" => "home"}] = personal["by_profile"]
  end

  @tag spec: "ontic.web.shell.req.usage_tools"
  test "tools count for the same sessions as the tokens", %{pm: pm, triage: triage} do
    {:ok, home} = Projects.create(:owner, %{slug: "shed", name: "Shed", domain: :personal})
    spent!(pm, triage, "work", :work, 1, %{}, %{"Bash" => %{"calls" => 5, "asked" => 1}})
    spent!(pm, home, "home", :personal, 1, %{}, %{"mcp__diary__read" => %{"calls" => 7}})

    link!(["work"])
    answer = call(%{"range" => "week"})
    assert %{"rows" => [%{"tool" => "Bash", "calls" => 5, "asked" => 1}]} = answer["tools"]
    refute inspect(answer) =~ "diary"
    assert_in_delta answer["ran_ms"], 60_000, 5_000

    link!(["work", "personal"])
    assert length(call(%{"range" => "week"})["tools"]["rows"]) == 2
  end

  test "the domain of more sessions than one statement can bind is read" do
    sessions =
      for _n <- 1..33_000 do
        %Ontic.Sessions.Session{
          id: Ecto.UUID.generate(),
          thread_id: Ecto.UUID.generate(),
          domain: :work
        }
      end

    assert length(OnticWeb.Peer.Scope.of_domain(sessions, :work)) == 33_000
  end

  test "it needs a range and the owner's key" do
    link!(["work"])
    assert %{"error" => "Name a range: day, week or month."} = call(%{"range" => "year"}, 422)
    assert %{"error" => _why} = call(%{"range" => "week"}, 403, "agent_work")
  end
end
