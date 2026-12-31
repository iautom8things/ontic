defmodule OnticWeb.Peer.SearchControllerTest do
  # What a linked machine finds here: each kind by the rule of its own page.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.palette_linked_names"

  alias Ontic.{Agents, Bw, Domains, FleetStub, Instances, Ontology, Projects, ToolsHelpers}

  @kinds ~w(agents facts sessions tickets)

  setup do
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    # A word that nothing else here has.
    word = "larch#{System.unique_integer([:positive])}"

    for domain <- [:work, :personal] do
      attrs = %{name: "#{word} #{domain} yard", domain: domain}
      {:ok, project} = Projects.create(:owner, attrs)

      {:ok, %{agent: agent}} =
        Agents.create(:owner, %{
          name: "#{word} #{domain} lead",
          slug: "#{word}-#{domain}-lead",
          kind: :chat,
          project_id: project.id,
          instructions: "Look after the yard.",
          harness: :claude,
          model: "opus",
          profile: "#{word}-#{domain}",
          permission: :run_free
        })

      Domains.set_profile_domain(:owner, {:claude, "#{word}-#{domain}"}, domain)
      login = %{domain: domain, profile: "#{word}-#{domain}", project_id: project.id}
      ToolsHelpers.session!(agent, login)

      {:ok, node} =
        Ontology.create_node(:owner, %{
          kind: :person,
          name: "#{word} #{domain} keeper",
          domain: domain,
          project_id: project.id
        })

      {:ok, _fact} =
        Ontology.assert(:owner, %{
          subject_id: node.id,
          predicate: "note",
          value: "waters at noon",
          project_id: project.id
        })

      Bw.Store.put_for_test(%{path: "/#{word}-#{domain}", domain: domain}, [
        %{"id" => "#{domain}-1", "title" => "#{word} #{domain} gate", "status" => "open"}
      ])
    end

    link!(["work", "personal"])
    %{word: word}
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!(if domains, do: [entry], else: []))
    File.chmod!(path, 0o600)
  end

  defp ask(params, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/operator/search", params)
  end

  defp domains(found), do: Map.new(found, fn {kind, rows} -> {kind, texts(rows)} end)

  defp texts(rows) do
    json = Jason.encode!(rows)
    for domain <- ~w(personal work), json =~ domain, do: domain
  end

  test "a link for both domains finds every kind, and a focus narrows it", %{word: word} do
    found = %{q: word} |> ask() |> json_response(200)
    assert domains(found) == Map.new(@kinds, &{&1, ~w(personal work)})
    assert [%{"board" => _, "title" => _, "name" => _} | _] = found["tickets"]
    assert [%{"ref" => "f-" <> _, "project" => _, "statement" => _} | _] = found["facts"]
    assert [%{"slug" => _, "name" => _} | _] = found["agents"]

    found = %{q: word, focus: "work"} |> ask() |> json_response(200)
    assert domains(found) == Map.new(@kinds, &{&1, ["work"]})
  end

  test "a link for one domain finds nothing of the other, and no hint of it", %{word: word} do
    link!(["work"])
    found = %{q: word} |> ask() |> json_response(200)
    assert domains(found) == Map.new(@kinds, &{&1, ["work"]})

    # A focus on the other one, or a word that only that one has, reads as no match.
    none = Map.new(@kinds, &{&1, []})
    assert %{q: word, focus: "personal"} |> ask() |> json_response(200) == none
    assert %{q: word <> " personal"} |> ask() |> json_response(200) == none
  end

  test "a session is not found by the name of an agent that the link may not see", %{word: word} do
    work = Ontic.Repo.get_by!(Ontic.Projects.Project, name: "#{word} work yard")
    agent = Ontic.Repo.get_by!(Ontic.Agents.Agent, slug: "#{word}-personal-lead")
    login = %{domain: :work, profile: "#{word}-work", project_id: work.id}
    ToolsHelpers.session!(agent, login)
    query = word <> " personal lead"
    assert [_, _] = (%{q: query} |> ask() |> json_response(200))["sessions"]

    link!(["work"])
    assert (%{q: query} |> ask() |> json_response(200))["sessions"] == []
  end

  test "a link that names no domain finds nothing, and an agent's key is refused", %{word: word} do
    assert ask(%{q: word}, "agent_work").status in [401, 403]
    link!(nil)
    conn = ask(%{q: word})
    refute conn.resp_body =~ word
  end

  test "no words find nothing" do
    none = Map.new(@kinds, &{&1, []})
    assert %{q: ""} |> ask() |> json_response(200) == none
    assert %{} |> ask() |> json_response(200) == none
  end
end
