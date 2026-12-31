defmodule OnticWeb.LinkedBackfillTest do
  # The run and the digest of a backfill on the linked machine annex. annex is this machine behind
  # its own peer routes, so both ends run.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_backfill"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Instances, Ledger, Ontology, Pending, Projects, Repo, Sources}
  alias Ontic.Backfill.{Chunk, Run}
  alias Ontic.Ontology.MergeRejection
  alias OnticWeb.{AgentEndpoint, LinkedBackfill}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.seed!()
    %{pier: project!("Pier", :work)}
  end

  defp project!(name, domain, more \\ %{}) do
    slug = "#{String.downcase(name)}-#{System.unique_integer([:positive])}"
    fields = Map.merge(%{slug: slug, name: name, domain: domain}, more)
    {:ok, project} = Projects.create(:owner, fields)
    project
  end

  defp person!(name, project, domain \\ :work) do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: name,
        domain: domain,
        project_id: project && project.id
      })

    node
  end

  defp note!(node, value, project) do
    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: value,
        project_id: project.id
      })

    fact
  end

  defp run!(project, fields) do
    insert!(struct!(%Run{project_id: project.id, started_at: DateTime.utc_now()}, fields))
  end

  defp insert!(row) do
    {:ok, {_change, row}} =
      Ledger.transact({:system, :test}, "A row for the test", fn _change ->
        {:ok, row |> Ecto.Changeset.change() |> Repo.insert_or_update!()}
      end)

    row
  end

  # A run that is done, with the pairs that its digest proposes to merge.
  defp done!(project, pairs, fields \\ %{}) do
    refs = %{"facts" => 4, "secrets" => 0, "coverage" => %{"done" => 1, "total" => 1}}

    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "Finish a backfill", fn _change ->
        {:ok,
         Pending.open!({:system, :test}, %{
           kind: :digest,
           summary: "The backfill wrote 4 facts",
           refs: Map.merge(refs, pairs),
           project_id: project.id
         })}
      end)

    done = %{status: :done, finished_at: DateTime.utc_now(), digest_item_id: item.id}
    {run!(project, Map.merge(done, fields)), item}
  end

  defp link!(domains) do
    FleetStub.write_key!("homebox", "key-for-annex")
    entry = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp annex!(project, domains \\ [:work, :personal], caps \\ %{"project_backfill" => true}) do
    link!(domains)
    domain = to_string(project.domain)
    entry = %{"slug" => project.slug, "name" => project.name, "domain" => domain, "lead" => nil}
    entry = Map.put(entry, "no_repo", true)
    snapshot = Map.merge(FleetStub.snapshot(), %{"leads" => [entry], "capabilities" => caps})

    FleetStub.online!("annex", snapshot, fn conn ->
      conn
      |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
      |> AgentEndpoint.call(AgentEndpoint.init([]))
    end)
  end

  defp open!(conn, project, tab \\ "backfill") do
    {:ok, view, _html} = live(conn, "/instances/annex/projects/#{project.slug}?tab=#{tab}")
    settle(view)
    view
  end

  # The project, then the backfill, then what it would read.
  defp settle(view), do: for(_read <- 1..4, do: render_async(view, 5_000))

  defp press(view, selector) do
    view |> element(selector) |> render_click()
    settle(view)
  end

  test "a pair of things is merged there, and Undo says first what it takes back",
       %{conn: conn, pier: pier} do
    zuri = person!("Zuri", pier)
    same = person!("Zuri K", pier)
    fact = note!(same, "Pays the pilot", pier)
    other = person!("Zane", pier)
    done!(pier, %{"node_merges" => [[zuri.id, same.id, 0.93], [zuri.id, other.id, 0.41]]})
    annex!(pier)

    view = open!(conn, pier)
    press(view, "#digest-merge-node-#{zuri.id}-#{same.id}")
    assert has_element?(view, "#hs-toast-text", "Merged Zuri K into Zuri.")
    assert has_element?(view, "#hs-toast-text", "Undo makes them two again and puts 1 fact back.")
    assert Repo.reload!(same).merged_into_id == zuri.id
    refute has_element?(view, "#digest-merge-node-#{zuri.id}-#{same.id}")

    press(view, "#hs-toast-undo")
    assert %{retired_at: nil, merged_into_id: nil} = Repo.reload!(same)
    assert Repo.reload!(fact).status != :replaced
    assert has_element?(view, "#digest-merge-node-#{zuri.id}-#{same.id}")

    press(view, "#digest-not-same-#{zuri.id}-#{other.id}")
    assert Repo.aggregate(MergeRejection, :count) == 1
    refute has_element?(view, "#digest-not-same-#{zuri.id}-#{other.id}")
    refute has_element?(view, "#hs-toast-undo")
  end

  test "two single facts are merged there, with Undo", %{conn: conn, pier: pier} do
    gate = person!("Zuri", pier)
    a = note!(gate, "Opens at 7", pier)
    b = note!(gate, "Opens at seven", pier)
    done!(pier, %{"near_duplicates" => [[a.id, b.id, 0.92]]})
    annex!(pier)

    view = open!(conn, pier)
    press(view, "#digest-merge-fact-#{a.id}-#{b.id}")
    assert %{status: :replaced, end_reason: :merged} = Repo.reload!(b)
    assert has_element?(view, "#hs-toast-text", "Undo brings both facts back.")

    press(view, "#hs-toast-undo")
    assert Repo.reload!(b).status != :replaced
  end

  test "a failed part is read again there, and the thumbs up can be taken back",
       %{conn: conn, pier: pier} do
    {run, item} = done!(pier, %{})
    folder = "/srv/yard/pier/papers"

    chunk =
      insert!(%Chunk{
        run_id: run.id,
        project_id: pier.id,
        source: :artifacts,
        n: 0,
        target: folder,
        status: :failed,
        reason: "Could not read #{folder}/list.md"
      })

    annex!(pier)
    view = open!(conn, pier)
    assert has_element?(view, "#failed-#{chunk.id}", "papers")
    refute render(view) =~ "/srv/yard"

    press(view, "#digest-thumbs-up")
    assert Repo.reload!(item).status == :settled
    assert has_element?(view, "#hs-toast-text", "Undo opens the digest again.")
    press(view, "#hs-toast-undo")
    assert Repo.reload!(item).status == :open

    press(view, "#retry-#{chunk.id}")
    assert Repo.reload!(chunk).status == :pending
    assert Repo.reload!(run).status == :running
    assert has_element?(view, "#hs-backfill-lamp", "Running")
  end

  test "Start backfill approves the waiting sources there and starts the run",
       %{conn: conn, pier: pier} do
    annex!(pier)
    view = open!(conn, pier)
    assert has_element?(view, "#bf-missing", "Import sessions or add a source")

    {:ok, _list} =
      Sources.propose_list(:owner, pier, [
        %{"kind" => "slack", "name" => "#pier", "reason" => "Daily talk"}
      ])

    view = open!(conn, pier)
    assert has_element?(view, "#bf-estimate", "It will read 1 source.")
    press(view, "#bf-start")
    assert %Run{status: :starting} = Repo.get_by(Run, project_id: pier.id)
    assert Sources.approved_list(pier)
    assert has_element?(view, "#backfill-reading")
  end

  test "the Handover tab there has the same steps", %{conn: conn} do
    quay = project!("Quay", :work, %{handover_from: "the old desk"})
    {_run, item} = done!(quay, %{})
    annex!(quay)

    view = open!(conn, quay, "handover")
    refute has_element?(view, "#tab-backfill")
    assert has_element?(view, "#hs-backfill #backfill-done", "Added")
    assert has_element?(view, "#linked-handover-rest", "The questions Ontic missed are")
    press(view, "#digest-thumbs-up")
    assert Repo.reload!(item).status == :settled
    assert has_element?(view, "#digest-settled")
  end

  test "the page here leads to it, and a link to its digest opens the tab it has",
       %{conn: conn, pier: pier} do
    done!(pier, %{})
    annex!(pier)

    {:ok, here, _html} = live(conn, "/projects/#{pier.slug}?tab=backfill")
    render_async(here, 5_000)
    path = "/instances/annex/projects/#{pier.slug}?tab=backfill"
    assert has_element?(here, "#backfill-on-annex[href='#{path}']")

    view = open!(conn, pier, "handover&step=digest")
    assert has_element?(view, "#hs-digest[data-target]")
  end

  test "a link for one domain hears of nothing of the other one", %{pier: pier} do
    garden = project!("Garden", :personal)
    zuri = person!("Zuri", pier)
    same = person!("Zuri K", pier)
    rose = person!("Rose", garden, :personal)
    pairs = %{"node_merges" => [[zuri.id, same.id, 0.9], [zuri.id, rose.id, 0.9]]}
    {run, _item} = done!(pier, pairs)
    {_run, hidden} = done!(garden, %{})
    annex!(pier, [:work])

    chunk = fn project, run ->
      insert!(%Chunk{
        run_id: run.id,
        project_id: project.id,
        source: :slack,
        n: 0,
        target: "C1",
        status: :failed
      })
    end

    theirs = chunk.(garden, run!(project!("Shed", :personal), %{status: :running}))

    assert {:ok, %{digest: digest}} = LinkedBackfill.read("annex", pier.slug)
    assert [%{b: "Zuri K"}] = digest.merges

    gone = {:error, "That is not in this backfill any more. Look at it again."}
    act = &LinkedBackfill.act("annex", pier.slug, &1)
    assert act.(%{"step" => "merge", "a" => zuri.id, "b" => rose.id}) == gone
    assert act.(%{"step" => "not-same", "a" => zuri.id, "b" => rose.id}) == gone
    assert act.(%{"step" => "retry", "chunk" => theirs.id}) == gone
    assert act.(%{"step" => "thumbs-up", "item" => hidden.id}) == gone
    assert act.(%{"step" => "undo", "undo" => run.id}) == gone
    assert Repo.reload!(rose).merged_into_id == nil

    # An Undo of one project is none for another.
    assert {:ok, %{said: %{"undo" => undo}}} =
             act.(%{"step" => "merge", "a" => zuri.id, "b" => same.id})

    other = project!("Quay", :work)
    assert LinkedBackfill.act("annex", other.slug, %{"step" => "undo", "undo" => undo}) == gone
    assert {:closed, _not_there} = LinkedBackfill.read("annex", garden.slug)
  end

  test "a link for one domain gets a pair of facts only when all they name is of that domain",
       %{pier: pier} do
    garden = project!("Garden", :personal)
    zuri = person!("Zuri", pier)
    seen = for value <- ["Opens at 7", "Opens at seven"], do: note!(zuri, value, pier)
    theirs = for value <- ["Sleeps at 9", "Sleeps at nine"], do: note!(zuri, value, garden)

    rose = person!("Rose", garden, :personal)
    named = for n <- [1, 2], do: insert!(link(note!(zuri, "Knows #{n}", pier), rose))

    pairs = for pair <- [seen, theirs, named], do: Enum.map(pair, & &1.id) ++ [0.9]
    done!(pier, %{"near_duplicates" => pairs})
    annex!(pier, [:work])

    assert {:ok, %{digest: digest}} = LinkedBackfill.read("annex", pier.slug)
    assert [%{kind: "fact", b: "Opens at seven"}] = digest.merges
    assert digest.merges_note == "Some merges can only be reviewed on annex."

    [a, b] = theirs
    act = %{"step" => "merge", "a" => a.id, "b" => b.id}

    assert {:error, "That is not in this backfill" <> _} =
             LinkedBackfill.act("annex", pier.slug, act)

    link!([:work, :personal])
    assert {:ok, %{digest: digest}} = LinkedBackfill.read("annex", pier.slug)
    assert length(digest.merges) == 3
    assert digest.merges_note == nil
  end

  test "a link for one domain gets no pair of things when one has a fact it may not see",
       %{conn: conn, pier: pier} do
    garden = project!("Garden", :personal)
    zuri = person!("Zuri", pier)
    same = person!("Zuri K", pier)
    note!(same, "Pays the pilot", pier)
    done!(pier, %{"node_merges" => [[zuri.id, same.id, 0.9]]})
    annex!(pier, [:work])
    assert {:ok, %{digest: %{merges: [_pair]}}} = LinkedBackfill.read("annex", pier.slug)

    note!(same, "Waters the roses", garden)
    assert {:ok, %{digest: %{merges: []}}} = LinkedBackfill.read("annex", pier.slug)
    act = %{"step" => "merge", "a" => zuri.id, "b" => same.id}

    assert {:error, "That is not in this backfill" <> _} =
             LinkedBackfill.act("annex", pier.slug, act)

    assert Repo.reload!(same).merged_into_id == nil

    view = open!(conn, pier)
    assert has_element?(view, "#digest-merges-note", "Some merges can only be reviewed on annex.")
    refute render(view) =~ "Zuri K"
  end

  # The fact with the thing `other` in place of its text.
  defp link(fact, other) do
    Ecto.Changeset.change(fact, object_node_id: other.id, value: nil)
  end

  test "a run that waits behind a project of the other domain does not name it", %{pier: pier} do
    garden = project!("Garden", :personal)

    for {project, status} <- [{garden, :running}, {pier, :pending}] do
      run = run!(project, %{status: :running})

      insert!(%Chunk{
        run_id: run.id,
        project_id: project.id,
        source: :slack,
        n: 0,
        target: "C1",
        status: status
      })
    end

    annex!(pier, [:work])
    assert {:ok, %{run: run}} = LinkedBackfill.read("annex", pier.slug)
    assert run.queued_behind == ["another project"]

    link!([:work, :personal])
    assert {:ok, %{run: run}} = LinkedBackfill.read("annex", pier.slug)
    assert run.queued_behind == ["Garden"]
  end

  test "a refusal takes the backfill away, and an older Ontic has no such tab",
       %{conn: conn, pier: pier} do
    done!(pier, %{})
    annex!(pier)
    view = open!(conn, pier)
    assert has_element?(view, "#hs-digest")

    File.write!(Instances.peers_path(), "[]")
    press(view, "#digest-thumbs-up")
    assert has_element?(view, "#linked-backfill-failed")
    refute has_element?(view, "#hs-digest")
  end

  test "an older Ontic there has no Backfill tab", %{conn: conn, pier: pier} do
    annex!(pier, [:work, :personal], %{})
    view = open!(conn, pier)
    refute has_element?(view, "#tab-backfill")
    refute has_element?(view, "#backfill")
  end
end
