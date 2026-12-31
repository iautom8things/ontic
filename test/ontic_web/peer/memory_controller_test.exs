defmodule OnticWeb.Peer.MemoryControllerTest do
  # The facts here for the owner on a linked machine: what each link sees, and one tap.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.linked_memory"

  alias Ontic.{FleetStub, Instances, Ontology, Projects, Repo}
  alias Ontic.Ontology.Fact
  alias OnticWeb.ProjectLive.Facts

  @path "/peer/v1/operator/memory"
  @gone %{"error" => "That is not there any more."}

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    link!(["work", "personal"])
    work = project!("Oakfield", :work)
    home = project!("Quillfeather", :personal)

    {:ok,
     work: work,
     home: home,
     ours: fact!(work, "Oak boards"),
     theirs: fact!(home, "Feather count"),
     loose: fact!(nil, "Loose end")}
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entries = if domains, do: [%{name: "annex", ssh_target: "me@annex", allowed_domains: domains}]
    File.write!(path, Jason.encode!(entries || []))
    File.chmod!(path, 0o600)
  end

  # No two tests give a project the same name, since two that run at once would wait for each other.
  defp project!(name, domain) do
    name = "#{name} #{System.unique_integer([:positive])}"
    slug = name |> String.downcase() |> String.replace(" ", "-")
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})
    project
  end

  defp fact!(project, name, attrs \\ %{}) do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: attrs[:kind] || "note",
        name: name,
        project_id: project && project.id,
        domain: attrs[:domain] || (project && project.domain) || :work
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: attrs[:predicate] || "note",
        value: attrs[:value] || "Value of #{name}",
        project_id: attrs[:project_id] || (project && project.id)
      })

    fact
  end

  defp ask(method, params, key \\ "operator", path \\ @path) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, method, path, params)
  end

  defp listed(params \\ %{}), do: json_response(ask(:get, params), 200)
  defp ids(params \\ %{}), do: params |> listed() |> Map.fetch!("rows") |> Enum.map(& &1["id"])

  defp press(fact, ask, more \\ %{}) do
    seen = DateTime.to_iso8601(Repo.get(Fact, fact.id).updated_at)
    ask(:post, Map.merge(%{id: fact.id, ask: ask, seen: seen}, more))
  end

  test "a link with both domains reads all, by words, domain and review", c do
    all = ids()
    for fact <- [c.ours, c.theirs, c.loose], do: assert(fact.id in all)

    assert ids(%{q: "feather"}) == [c.theirs.id]
    refute c.theirs.id in ids(%{domain: "work"})
    {:ok, _} = Ontology.confirm(:owner, c.ours.id)
    assert ids(%{review: "confirmed", q: "oak"}) == [c.ours.id]

    row = Enum.find(listed()["rows"], &(&1["id"] == c.ours.id))
    name = c.work.name
    assert %{"project" => ^name, "domain" => "work", "acts" => ["correct", "retire"]} = row
    assert row["statement"] =~ "Oak boards"
  end

  test "a long list comes page by page", c do
    for n <- 1..55, do: fact!(c.work, "Plank #{n}")
    first = listed(%{q: "plank"})
    assert length(first["rows"]) == 50
    rest = listed(%{q: "plank", after: first["next"]})
    assert %{"next" => nil, "rows" => [_, _, _, _, _]} = rest
    assert Enum.uniq(first["rows"] ++ rest["rows"]) == first["rows"] ++ rest["rows"]
  end

  test "a link for one domain gets its projects alone, also with another one opened", c do
    # A fact of the project about a thing of the other domain stays home too.
    mixed = fact!(nil, "Quill of oak", %{domain: :personal, project_id: c.work.id})
    link!(["work"])
    # What the owner opens of a project does not open its memory.
    {:ok, _} = Projects.update_autonomy(:owner, c.home, %{"linked_messages" => true})
    assert ids() == [c.ours.id]
    refute inspect(listed()) =~ ~r/quill|feather|loose/i

    for hidden <- [c.theirs, c.loose, mixed], ask <- ["confirm", "retire", "undo"] do
      assert hidden |> press(ask) |> json_response(422) == @gone
      assert Repo.get(Fact, hidden.id).review == :unreviewed
    end
  end

  test "a link with no domain and an agent's key get nothing", c do
    assert ask(:get, %{}, "agent_work").status in [401, 403]
    seen = DateTime.to_iso8601(c.ours.updated_at)
    taps = %{id: c.ours.id, ask: "confirm", seen: seen}
    assert ask(:post, taps, "agent_work").status in [401, 403]

    link!(nil)
    assert :get |> ask(%{}) |> json_response(403)
    assert c.ours |> press("confirm") |> json_response(403)
    assert Repo.get(Fact, c.ours.id).review == :unreviewed
  end

  test "a tap confirms, corrects and retracts as the owner's, and Undo takes it back", c do
    assert %{"change" => change} = c.ours |> press("confirm") |> json_response(200)
    assert Repo.get(Fact, c.ours.id).review == :confirmed
    assert Repo.get(Ontic.Ledger.Change, change).actor_kind == :owner

    assert %{"change" => change} =
             c.ours |> press("correct", %{value: "Twelve"}) |> json_response(200)

    assert [%{"value" => "Twelve", "id" => new}] = listed(%{q: "twelve"})["rows"]
    assert new != c.ours.id
    assert c.ours |> press("undo", %{change: change}) |> json_response(200)
    assert ids(%{q: "oak"}) == [c.ours.id]

    assert c.theirs |> press("retire") |> json_response(200)
    assert Repo.get(Fact, c.theirs.id).end_reason == :retracted
  end

  test "a fact that changed since is left alone, and so is another change", c do
    seen = c.ours.updated_at |> DateTime.add(-1, :second) |> DateTime.to_iso8601()
    old = %{id: c.ours.id, ask: "retire", seen: seen}
    assert %{"error" => "That fact changed since." <> _} = json_response(ask(:post, old), 422)
    assert Fact.standing?(Repo.get(Fact, c.ours.id))

    other = Facts.last_change(c.theirs.id)
    assert c.ours |> press("undo", %{change: other}) |> json_response(422)
    assert Fact.standing?(Repo.get(Fact, c.theirs.id))

    assert %{"error" => "Write a value first."} =
             c.ours |> press("correct", %{value: " "}) |> json_response(422)
  end

  test "Decisions are changed and retired by the same taps", c do
    {:ok, %{fact: decision}} =
      Ontology.capture_agreement(:owner, c.work, "Timber", "Use oak", %{"at" => "table"})

    assert ids(%{tab: "decisions"}) == [decision.id]
    assert decision |> press("correct", %{value: "Use ash"}) |> json_response(200)
    assert [%{"value" => "Use ash", "id" => id}] = listed(%{tab: "decisions"})["rows"]
    assert Fact |> Repo.get(id) |> press("retire") |> json_response(200)
    assert ids(%{tab: "decisions"}) == []
  end

  @tag spec: "ontic.web.shell.req.linked_kinds"
  test "the kinds are for the owner's key alone, over a link with both domains" do
    n = System.unique_integer([:positive])
    attrs = %{key: "tide_table_#{n}", label: "Tide table", family: :artifacts}
    {:ok, kind} = Ontology.propose_kind({:system, :test}, attrs)
    tap = %{ask: "approve-kind", key: kind.key, seen: DateTime.to_iso8601(kind.updated_at)}
    kinds = &ask(&1, if(&1 == :post, do: tap, else: %{}), &2, @path <> "/kinds")

    for method <- [:get, :post], do: assert(kinds.(method, "agent_work").status in [401, 403])

    for domains <- [["work"], ["personal"], nil], method <- [:get, :post] do
      link!(domains)
      answer = kinds.(method, "operator")
      assert answer.status in [403, 404]
      refute answer.resp_body =~ ~r/tide|kind/i
    end

    assert Repo.reload!(kind).status == :proposed
    link!(["work", "personal"])

    assert kind.key in Enum.map(
             json_response(kinds.(:get, "operator"), 200)["proposed_kinds"],
             & &1["key"]
           )

    assert json_response(kinds.(:post, "operator"), 200)["change"]
    assert Repo.reload!(kind).status == :approved
  end
end
