defmodule OnticWeb.Peer.ProjectControllerTest do
  # What a linked machine reads of a project here beside its workers, and what its owner may do.
  use OnticWeb.ConnCase, async: true

  import Ecto.Query, only: [from: 2]

  @moduletag :web_platform
  @moduletag spec: "ontic.web.project.req.linked_project_work"

  alias Ontic.Bw.Store
  alias Ontic.{FleetStub, Instances, Projects, Repo, ToolsHelpers}
  alias Ontic.Projects.BoardLinks
  alias Ontic.Workers.{Commitment, Promise, Proposal}

  setup do
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "operator", :operator)
    root = "/linked-work/#{System.unique_integer([:positive])}"

    for {name, domain} <- [quay: :work, crane: :work, diary: :personal],
        do: :ok = Store.put_for_test(%{path: "#{root}/#{name}", domain: domain}, [])

    link!(["work"])
    %{root: root, work: project!(:work, root <> "/quay"), own: project!(:personal, root)}
  end

  defp project!(domain, workdir) do
    n = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Harbour #{n}", domain: domain, workdir: workdir})

    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    Repo.reload!(project)
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp call(method, slug, params \\ %{}, status \\ 200, part \\ "work") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer operator")
    |> put_req_header(
      "content-type",
      if(is_binary(params), do: "text/plain", else: "application/json")
    )
    |> dispatch(
      OnticWeb.AgentEndpoint,
      method,
      "/peer/v1/operator/projects/#{slug}/#{part}",
      params
    )
    |> json_response(status)
  end

  defp tap(project, act, id, status \\ 200),
    do: call(:post, project.slug, %{"act" => act, "id" => id}, status)

  defp promise!(project) do
    Repo.insert!(%Promise{
      project_id: project.id,
      agent_id: project.lead_agent_id,
      domain: project.domain,
      summary: "Look at the tide table",
      wake_trigger: :manual,
      status: :open
    })
  end

  test "it reads the commitments, the proposals and the boards the link serves", c do
    promise = promise!(c.work)

    proposal =
      Repo.insert!(%Proposal{
        project_id: c.work.id,
        lead_id: c.work.lead_agent_id,
        session_id: Ecto.UUID.generate(),
        turn: 1,
        source: "/chat/harbour-pm",
        board: c.root <> "/quay",
        ticket: "qy-9",
        fingerprint: <<1>>,
        revision: 0,
        title: "Paint the crane",
        outcome: "The crane is red"
      })

    assert %{
             "commitments" => [%{"summary" => "Look at the tide table", "kind" => "promise"}],
             "proposals" => [%{"ticket" => "qy-9", "thread" => "harbour-pm"} = sent],
             "boards" => [%{"name" => "quay", "linked" => false}],
             "linkable" => linkable,
             "watcher" => "agent:" <> _lead
           } = answer = call(:get, c.work.slug)

    assert sent["id"] == proposal.id
    assert hd(answer["commitments"])["id"] == promise.id
    assert "crane" in Enum.map(linkable, & &1["name"])
    refute Jason.encode!(answer) =~ "diary"
    refute Jason.encode!(answer) =~ c.root
  end

  test "a project of the other domain reads as one that is not here", c do
    promise = promise!(c.own)
    said = fn slug -> :get |> call(slug, %{}, 404) |> inspect() |> String.replace(slug, "it") end
    assert said.(c.own.slug) == said.("nothing-here")
    tap(c.own, "done", promise.id, 404)
    assert Repo.reload!(promise).status == :open

    # A personal project can have work boards, which a personal link does not serve.
    {:ok, _} = BoardLinks.link(c.own, c.root <> "/quay", by: :owner)
    link!(["personal"])
    assert %{"boards" => [], "linkable" => linkable} = call(:get, c.own.slug)
    assert "diary" in Enum.map(linkable, & &1["name"])
    refute "crane" in Enum.map(linkable, & &1["name"])

    assert %{"error" => "That board is not there any more."} =
             tap(c.own, "unlink_board", "quay", 422)

    link!(["work", "personal"])
    assert %{"boards" => [%{"name" => "quay", "linked" => true}]} = call(:get, c.own.slug)
  end

  @tag spec: "ontic.web.project.req.linked_worktrees"
  test "a project without a repo has no worktrees, and one of the other domain is not here", c do
    assert %{"repo" => false, "worktrees" => []} = call(:get, c.work.slug, %{}, 200, "worktrees")
    call(:get, c.own.slug, %{}, 404, "worktrees")
    new = %{"act" => "new", "id" => "feat/x"}
    call(:post, c.own.slug, new, 404, "worktrees")

    assert %{"error" => "This project has no git repo in its domain."} =
             call(:post, c.work.slug, new, 422, "worktrees")
  end

  @tag spec: "ontic.web.project.req.linked_facts"
  test "the facts and archived threads are those of the project, in the link's domain", c do
    fact! = fn project, value ->
      {:ok, node} =
        Ontic.Ontology.create_node(:owner, %{
          kind: "note",
          name: "Tide of #{value}",
          project_id: project.id,
          domain: project.domain
        })

      about = %{subject_id: node.id, predicate: "note", value: value, project_id: project.id}
      {:ok, %{fact: fact}} = Ontic.Ontology.assert(:owner, about)
      fact.id
    end

    other = project!(:work, c.root <> "/crane")
    mine = fact!.(c.work, "high")
    _theirs = fact!.(other, "low")
    facts = &call(:get, &1.slug, %{"tab" => "facts"}, &2, "facts")
    assert [%{"id" => ^mine}] = facts.(c.work, 200)["rows"]
    facts.(c.own, 404)

    {:ok, open} = Ontic.Threads.create(c.work, %{title: "Open"}, by: :owner)
    {:ok, done} = Ontic.Threads.create(c.work, %{title: "Done"}, by: :owner)
    {:ok, _archived} = Ontic.Threads.archive(done)

    assert [%{"id" => id, "title" => "Done"}] =
             call(:get, c.work.slug, %{}, 200, "archived")["threads"]

    assert id == done.id
    refute id == open.id
    call(:get, c.own.slug, %{}, 404, "archived")
  end

  @tag spec: "ontic.web.project.req.linked_edit"
  test "the owner edits a project in the link's domain, and one of the other is not here", c do
    assert %{"domains" => ["work"], "archived" => false} =
             call(:get, c.work.slug, %{}, 200, "edit")

    renamed = %{"changes" => %{"name" => %{"was" => c.work.name, "now" => "Quay"}}}
    assert %{"project" => %{"name" => "Quay"}} = call(:post, c.work.slug, renamed, 200, "edit")
    call(:get, c.own.slug, %{}, 404, "edit")
    call(:post, c.own.slug, %{"archive" => true}, 404, "edit")
    assert Repo.reload!(c.own).archived_at == nil
  end

  @tag spec: "ontic.web.project.req.linked_upload"
  test "a file is stored for a project in the link's domain alone", c do
    path = "uploads?name=tide.md"
    assert %{"said" => "Uploaded tide.md."} = call(:post, c.work.slug, "High at noon", 200, path)
    assert [%{name: "tide.md", path: stored}] = Ontic.Uploads.list(c.work)
    assert File.read!(stored) == "High at noon"

    call(:post, c.own.slug, "High at noon", 404, path)
    assert Ontic.Uploads.list(c.own) == []
    call(:post, c.work.slug, "High at noon", 422, "uploads")
  end

  @tag spec: "ontic.web.project.req.linked_timeline"
  test "the Timeline tells a link for one domain only what is of it, and no gap", c do
    fact! = fn project, name, domain ->
      home = if domain == project.domain, do: project.id
      thing = %{kind: "note", name: name, project_id: home, domain: domain}
      {:ok, node} = Ontic.Ontology.create_node(:owner, thing)
      about = %{subject_id: node.id, predicate: "note", value: "high", project_id: project.id}
      {:ok, %{fact: fact}} = Ontic.Ontology.assert(:owner, about)
      fact
    end

    own = project!(:personal, c.root)
    tide = fact!.(own, "Tide", :personal)
    # Newer, in the same project, and about a thing of work.
    crane = fact!.(own, "Crane", :work)
    {:ok, _} = Ontic.Ontology.confirm(:owner, tide.id)

    read = &call(:get, own.slug, %{"count" => &1}, 200, "timeline")
    told = fn answer -> for(e <- answer["entries"], do: {e["statement"], e["action"]}) end

    link!(["work", "personal"])

    assert [{"Tide" <> _, "confirmed"}, {"Crane" <> _, nil}, {"Tide" <> _, nil}] =
             told.(read.("40"))

    assert %{"more" => true, "entries" => [%{"by" => "owner"}]} = read.("1")

    link!(["personal"])
    answer = read.("40")
    assert [{"Tide" <> _, "confirmed"}, {"Tide" <> _, nil}] = told.(answer)
    refute inspect(answer) =~ crane.ref
    assert %{"more" => false, "entries" => [_, _]} = read.("2")

    link!(["work"])
    call(:get, own.slug, %{}, 404, "timeline")
  end

  @tag spec: "ontic.web.project.req.linked_truth"
  test "the map, the changes and one fact tell a link for one domain only what is of it", c do
    own = project!(:personal, c.root)

    fact! = fn name, domain ->
      home = if domain == own.domain, do: own.id
      thing = %{kind: "person", name: name, project_id: home, domain: domain}
      {:ok, node} = Ontic.Ontology.create_node(:owner, thing)
      about = %{subject_id: node.id, predicate: "works_on", object_id: own.node_id}

      {:ok, %{fact: fact}} =
        Ontic.Ontology.assert(:owner, Map.put(about, :project_id, own.id))

      {:ok, _} = Ontic.Ontology.confirm(:owner, fact.id)
      fact
    end

    ana = fact!.("Ana Diaz", :personal)
    # In the same project, and about a person of work.
    ben = fact!.("Ben Ode", :work)
    day = Date.to_iso8601(Date.utc_today())
    before = Date.to_iso8601(Date.add(Date.utc_today(), -2))
    read = &call(:get, own.slug, &1, 200, "truth")
    asks = [%{}, %{"date" => day}, %{"date" => before, "view" => "changes"}]
    fact = &call(:get, own.slug, %{"ref" => &1.ref}, &2, "fact")

    link!(["work", "personal"])
    for ask <- asks, do: assert(inspect(read.(ask)) =~ "Ben Ode")
    assert %{"rows" => []} = read.(%{})
    assert %{"statement" => "Ben Ode" <> _} = fact.(ben, 200)

    link!(["personal"])

    for ask <- asks do
      answer = read.(ask)

      assert inspect(answer) =~ "Ana Diaz"
      refute inspect(answer) =~ "Ben"
      refute inspect(answer) =~ ben.ref
    end

    assert %{"rows" => [%{"change" => "Added"}]} = read.(%{"date" => before, "view" => "changes"})
    assert %{"statement" => "Ana Diaz" <> _, "changed_by" => nil} = fact.(ana, 200)
    # One that is hidden reads as one that is not there.
    assert fact.(ben, 422) == fact.(%{ref: "f-none"}, 422)

    # Truth Health counts what its lists hold.
    note = fn name, domain ->
      home = if domain == own.domain, do: own.id
      thing = %{kind: "note", name: name, project_id: home, domain: domain}
      {:ok, node} = Ontic.Ontology.create_node(:owner, thing)
      about = %{subject_id: node.id, predicate: "note", value: "high", project_id: own.id}
      {:ok, _} = Ontic.Ontology.assert(:owner, about)
    end

    for {name, domain} <- [{"Tide", :personal}, {"Crane", :work}], do: note.(name, domain)
    list = &call(:get, own.slug, %{"list" => &1}, 200, "list")
    told = &for(row <- &1["rows"], do: row["statement"])

    assert read.(%{})["health"]["unreviewed"] == 1
    assert ["Tide" <> _] = told.(list.("unreviewed"))
    for name <- ~w(conflict changed gone attention history), do: assert(told.(list.(name)) == [])
    call(:get, own.slug, %{"list" => "secrets"}, 422, "list")

    link!(["work", "personal"])
    assert read.(%{})["health"]["unreviewed"] == 2
    assert length(told.(list.("unreviewed"))) == 2

    link!(["work"])
    call(:get, own.slug, %{"list" => "unreviewed"}, 404, "list")
    call(:get, own.slug, %{}, 404, "truth")
    call(:get, own.slug, %{"ref" => ana.ref}, 404, "fact")
  end

  @tag spec: "ontic.web.project.req.linked_truth_lists"
  test "why a decision needs attention names nothing that a link for one domain may not see", c do
    own = project!(:personal, c.root)

    decide = fn name, domain, more ->
      home = if domain == own.domain, do: own.id
      thing = %{kind: "decision", name: name, project_id: home, domain: domain}
      {:ok, node} = Ontic.Ontology.create_node(:owner, thing)

      about = %{
        subject_id: node.id,
        predicate: "note",
        value: name <> " holds",
        project_id: own.id
      }

      {:ok, %{fact: fact}} = Ontic.Ontology.assert(:owner, Map.merge(about, more))
      {:ok, _} = Ontic.Ontology.confirm(:owner, fact.id)
      fact
    end

    premise = decide.("Crane", :work, %{})
    gate = decide.("Gate", :personal, %{derived_from: [premise.ref]})
    # A decision of work takes the place of Gate, and the premise of Gate falls.
    quay = decide.("Quay", :work, %{})
    replaces = %{subject_id: quay.subject_id, predicate: "supersedes", object_id: gate.subject_id}
    {:ok, _} = Ontic.Ontology.assert(:owner, Map.put(replaces, :project_id, own.id))
    {:ok, _} = Ontic.Ontology.retract(:owner, premise.id)

    list = &call(:get, own.slug, %{"list" => &1}, 200, "list")
    link!(["personal"])
    assert %{"rows" => [row]} = answer = list.("attention")
    assert %{"superseded" => "A premise changed. Revisit this plan."} = row
    assert %{"rows" => []} = list.("history")
    refute inspect(answer) =~ "Crane"
    refute inspect(answer) =~ "Quay"
  end

  @tag :tmp_dir
  @tag spec: "ontic.web.project.req.linked_decide"
  test "a new decision and the check of a change, over a link for one domain", c do
    root = Path.join(c.tmp_dir, "harbour")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "README.md"), "The gate opens at six.\n")
    # A document of the project that lies outside its folder.
    File.ln_s!(Path.join(c.tmp_dir, "elsewhere.md"), Path.join(root, "tides.md"))
    own = project!(:personal, root)
    link!(["personal"])
    add = &call(:post, own.slug, &1, &2, "decisions")
    add.(%{"title" => "Gate", "text" => " "}, 422)
    add.(%{"title" => "Gate", "text" => "Gate opens at six"}, 200)
    [old] = Ontic.Ontology.Resolver.agreements(own).current

    # Two decisions rest on it, one of them about a thing of work.
    for {name, domain} <- [{"Lamps", :personal}, {"Crane", :work}] do
      home = if domain == own.domain, do: own.id
      thing = %{kind: "decision", name: name, project_id: home, domain: domain}
      {:ok, node} = Ontic.Ontology.create_node(:owner, thing)
      about = %{subject_id: node.id, predicate: "note", value: "holds", project_id: own.id}

      {:ok, _} =
        Ontic.Ontology.assert(:owner, Map.put(about, :derived_from, [old.ref]))
    end

    {:ok, _} = Ontic.Ontology.revise_agreement(:owner, old, "Gate opens at seven")

    assert [%{"name" => "Gate", "ref" => ref}] =
             call(:get, own.slug, %{}, 200, "truth")["revisions"]

    check = fn -> call(:get, own.slug, %{"ref" => ref}, 200, "impact") end

    link!(["work", "personal"])
    assert "Crane needs review" in check.()["will"]

    link!(["personal"])
    answer = check.()
    assert answer["will"] == ["Lamps needs review"]
    assert [%{"source" => "README.md", "line" => 1}] = answer["may"]
    refute inspect(answer) =~ "Crane"
    refute inspect(answer) =~ c.tmp_dir
    call(:get, own.slug, %{"ref" => "f-none"}, 422, "impact")

    # One that no longer holds still opens, also when its thing is gone, and takes no tap then.
    fact = &call(:get, own.slug, %{"ref" => &1}, 200, "fact")
    named = from f in Ontic.Ontology.Fact, join: s in assoc(f, :subject), where: s.name == "Lamps"
    lamps = Repo.one!(named)
    {:ok, _} = Ontic.Ontology.retract(:owner, lamps.id)

    for domains <- [["personal"], ["work", "personal"]] do
      link!(domains)
      assert %{"acts" => []} = fact.(lamps.ref)
      assert %{"acts" => []} = fact.(old.ref)
    end

    {:ok, _} = Ontic.Ontology.retire_node(:owner, lamps.subject_id)

    assert %{"statement" => _} = fact.(lamps.ref)

    link!(["work"])
    call(:get, own.slug, %{"ref" => ref}, 404, "impact")
    call(:post, own.slug, %{"text" => "Closed"}, 404, "decisions")
    assert [%{value: "Gate opens at seven"}] = Ontic.Ontology.Resolver.agreements(own).current
  end

  @tag spec: "ontic.web.project.req.linked_timeline"
  test "the Timeline has the last visit, over a link for one domain only one of its own", c do
    {:ok, thread} = Ontic.Threads.create(c.work, %{title: "Tides"}, by: :owner)
    lead = Ontic.Agents.get(c.work.lead_agent_id)
    seen = ~U[2026-12-01 10:00:00.000000Z]
    later = DateTime.add(seen, 3600)
    at = &%{project_id: c.work.id, last_visit_at: &1}
    ToolsHelpers.session!(lead, Map.put(at.(seen), :thread_id, thread.id))

    # Its thread went to the other domain since.
    {:ok, moved} = Ontic.Threads.create(c.own, %{title: "Diary"}, by: :owner)
    ToolsHelpers.session!(lead, Map.put(at.(later), :thread_id, moved.id))

    visit = fn -> call(:get, c.work.slug, %{}, 200, "timeline")["visit"] end
    assert visit.() == DateTime.to_iso8601(seen)
    link!(["work", "personal"])
    assert visit.() == DateTime.to_iso8601(later)
  end

  test "the owner links and unlinks a board, and settles a commitment", c do
    slug = Enum.find(call(:get, c.work.slug)["linkable"], &(&1["name"] == "crane"))["slug"]
    assert tap(c.work, "link_board", slug) == %{"said" => "Linked crane."}

    assert [%{"name" => "crane", "linked" => true}, %{"name" => "quay"}] =
             call(:get, c.work.slug)["boards"]

    assert tap(c.work, "unlink_board", slug) == %{"said" => "Unlinked crane."}
    # quay is in the project's folder, so nobody linked it by hand.
    tap(c.work, "unlink_board", "quay", 422)
    assert [%{"name" => "quay"}] = call(:get, c.work.slug)["boards"]

    promise = promise!(c.work)
    assert tap(c.work, "done", promise.id) == %{"said" => "Marked done."}
    assert Repo.reload!(promise).status == :done
    assert %{"error" => "That is no longer open."} = tap(c.work, "done", promise.id, 422)

    # One of another project stays as it is.
    other = promise!(project!(:work, c.root))
    tap(c.work, "done", other.id, 422)
    assert Repo.reload!(other).status == :open
    tap(c.work, "launch", other.id, 422)
  end

  test "Undo holds a ticket that the owner had accepted", c do
    row =
      Repo.insert!(%Commitment{
        project_id: c.work.id,
        owner_id: c.work.lead_agent_id,
        board: c.root <> "/quay",
        ticket: "qy-4",
        revision: 1,
        instruction: "accept",
        outcome: "Ship it",
        source: "/chat/harbour-pm",
        request_id: "req-1",
        quote: "Start qy-4",
        approved: true,
        dispatch_after: DateTime.add(DateTime.utc_now(), 60)
      })

    assert [%{"ticket" => "qy-4", "undoable?" => true}] = call(:get, c.work.slug)["commitments"]
    tap(c.own, "undo", row.id, 404)
    assert %{"said" => _receipt} = tap(c.work, "undo", row.id)
    # A held ticket is no open commitment, here as there.
    assert call(:get, c.work.slug)["commitments"] == []
  end
end
