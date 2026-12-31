defmodule OnticWeb.ProjectFactsLineTest do
  # async: false -- Ontic.Fleet.FactSync has one registered name on a machine.
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.facts_line"

  import Phoenix.LiveViewTest

  alias Ontic.Fleet.FactSync
  alias Ontic.{Attention, FleetStub, Ontology, Projects, Repo, TestEnv}
  alias Ontic.Ontology.{Conflict, Sync}
  alias OnticWeb.ProjectLive.FactsLine

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    {:ok, project} = Projects.create(:owner, %{name: "Kite shop", domain: :work})
    {:ok, project: project}
  end

  defp sync! do
    TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Clean)
    TestEnv.put(FactSync, on: true)
    start_supervised!({FactSync, callers: [self()]})
    :ok
  end

  defp open(conn, project) do
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}")
    render_async(view)
    view
  end

  defp one(machine, fields \\ %{}) do
    Map.merge(
      %{
        machine: machine,
        at: ~U[2026-12-01 09:00:00Z],
        state: :same,
        reason: nil,
        held: %{},
        running?: false
      },
      fields
    )
  end

  test "nothing stands there while the sync is off, or before a machine said anything", %{
    conn: conn,
    project: project
  } do
    refute has_element?(open(conn, project), "#project-facts")
    sync!()
    view = open(conn, project)
    refute has_element?(view, "#project-facts")

    # That it does not have the project is what Set up on it says.
    FactSync.heard("annex", %{project.id => :none})
    FactSync.standing(project.id)
    render(view)
    refute has_element?(view, "#project-facts")
  end

  test "it says with whom the facts are the same, and why they do not travel", %{
    conn: conn,
    project: project
  } do
    sync!()
    view = open(conn, project)
    FactSync.heard("annex", %{project.id => {:same, %{}}})
    FactSync.standing(project.id)
    render(view)
    assert has_element?(view, "#facts-line summary", "Facts up to date with annex")
    refute has_element?(view, "#facts-line[open]")
    refute has_element?(view, "#facts-conflicts")

    FactSync.heard("annex", %{project.id => :two})
    FactSync.standing(project.id)
    render(view)
    assert has_element?(view, "#facts-line summary", "Facts do not travel to annex")
    assert has_element?(view, "#facts-on-annex", "Two projects here or on annex")
    assert has_element?(view, "#facts-on-annex", "They were last up to date")

    {:ok, _} = Projects.archive(:owner, project)
    refute has_element?(open(conn, project), "#project-facts")
  end

  test "it says when the link lets no facts through, on either side", %{
    conn: conn,
    project: project
  } do
    sync!()
    FactSync.heard("annex", %{project.id => :closed_there})
    FactSync.standing(project.id)
    view = open(conn, project)
    assert has_element?(view, "#facts-line summary", "Facts do not travel to annex")
    assert has_element?(view, "#facts-on-annex", "On annex, look at the link to this machine")

    FactSync.heard("annex", %{project.id => {:same, %{}}})
    link!("annex", true)
    FactSync.standing(project.id)
    assert has_element?(open(conn, project), "#facts-line summary", "Facts up to date with annex")

    link!("annex", false)
    view = open(conn, project)
    assert has_element?(view, "#facts-line summary", "Facts do not travel to annex")
    assert has_element?(view, "#facts-on-annex", "for annex on this machine")
  end

  defp link!(name, reads?) do
    path = Ontic.Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    entry = %{
      name: name,
      enabled: false,
      they_connect: true,
      may_ask_here: reads?,
      allowed_domains: [:work]
    }

    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  test "it counts what stayed home, and names each reason and machine" do
    assert FactsLine.read([], 0) == nil
    assert FactsLine.read([one("annex", %{state: :apart, reason: :none, at: nil})], 3) == nil

    held = %{state: :held, held: %{"secret" => 1, "domain" => 2}, at: ~U[2026-12-01 08:00:00Z]}
    line = FactsLine.read([one("annex"), one("shed", held)], 0)
    assert line.says == "Facts up to date with annex and shed, 3 stayed home"
    assert line.at == Ontic.Stamp.stamp(~U[2026-12-01 08:00:00Z])

    assert [%{machine: "annex", says: [_at]}, %{machine: "shed", says: [_, domain, secret]}] =
             line.more

    assert domain == "2 facts stay home, about something of another domain."
    assert secret == "1 fact stays home and may hold a password or key."

    # Two names say the same, so a run with one of them says only that.
    running = one("shed", %{running?: true, state: :apart, reason: :none, at: nil})
    line = FactsLine.read([one("annex"), running], 0)
    assert %{running?: true, says: "Bringing facts up to date with shed", at: nil} = line
  end

  test "it links to each fact that the check keeps here, with its rule and no text", %{
    conn: conn,
    project: project
  } do
    sync!()

    {:ok, kite} =
      Ontology.create_node(:owner, %{kind: "ticket", name: "Red kite", project_id: project.id})

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: kite.id,
        predicate: "note",
        value: "flies on Sundays",
        project_id: project.id
      })

    Repo.insert!(%Sync.Held{fact_id: fact.id, mark: "1", rule: "credential"})
    FactSync.heard("annex", %{project.id => {:held, %{"secret" => 1}}})
    FactSync.standing(project.id)
    view = open(conn, project)
    assert has_element?(view, "#facts-line summary", "1 stayed home")
    assert has_element?(view, "#facts-kept dd", "rule “credential”")
    assert has_element?(view, ~s(#facts-kept a[href="/memory?fact=#{fact.ref}"]), fact.ref)
    refute view |> element("#facts-kept") |> render() =~ "Sundays"

    # The other machine keeps it, so there is nothing to open here.
    Repo.delete_all(Sync.Held)
    refute has_element?(open(conn, project), "#facts-kept")
  end

  test "it says that a run goes on only after a tap that asked for it", %{
    conn: conn,
    project: project
  } do
    sync!()
    view = open(conn, project)

    # A run by itself, as after each change of a fact.
    run!("annex", view)
    refute has_element?(view, "#project-facts")

    # What Set up on annex does with the page.
    :sys.replace_state(view.pid, fn state ->
      %{state | socket: FactsLine.await(state.socket, "annex")}
    end)

    run!("annex", view)
    assert has_element?(view, "#facts-line summary", "Bringing facts up to date with annex")
    assert has_element?(view, "#facts-on-annex", "A run goes on now.")

    :sys.replace_state(FactSync, &%{&1 | wanted: []})
    FactSync.heard("annex", %{project.id => {:same, %{"domain" => 1}}})
    FactSync.standing(project.id)
    assert render(view) =~ "Facts up to date with annex, 1 stayed home"

    run!("annex", view)
    refute render(view) =~ "Bringing facts up to date"
  end

  test "a run that ends before the machine has answered is not the one that was asked for", %{
    conn: conn,
    project: project
  } do
    sync!()
    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    test = self()

    lead = %{
      "slug" => project.slug,
      "name" => project.name,
      "domain" => "work",
      "no_repo" => true,
      "lead" => %{"slug" => "kite-pm", "name" => "Kite PM"},
      "lead_pin" => nil
    }

    FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "leads", [lead]), fn
      %{method: "GET"} = conn ->
        Req.Test.json(conn, %{})

      conn ->
        send(test, {:asked, self()})

        receive do
          {:answer, answer} -> Req.Test.json(conn, answer)
        end
    end)

    FleetStub.write_key!("annex", "a-key-for-tests")
    view = open(conn, project)
    view |> element("#make-lead-annex--kite-pm") |> render_click()
    assert_receive {:asked, peer}

    # One that goes on by itself ends meanwhile.
    run!("annex", view)
    refute render(view) =~ "Bringing facts up to date"
    :sys.replace_state(FactSync, &%{&1 | wanted: []})
    FactSync.heard("annex", %{project.id => {:same, %{}}})
    FactSync.standing(project.id)
    assert render(view) =~ "Facts up to date with annex"

    pin = %{"number" => 1, "machine" => "annex", "at" => "2026-12-20T10:00:00Z"}
    send(peer, {:answer, %{pin: pin}})
    render_async(view)
    run!("annex", view)
    assert has_element?(view, "#facts-line summary", "Bringing facts up to date with annex")
  end

  # The run waits for its turn, so that no other machine is called.
  defp run!(machine, view) do
    :sys.replace_state(FactSync, &%{&1 | wanted: [machine]})
    send(view.pid, {:fact_sync, machine})
    render(view)
  end

  test "facts that disagree after a sync show here with no item on Home, and can be settled", %{
    conn: conn,
    project: project
  } do
    sync!()

    {:ok, kite} =
      Ontology.create_node(:owner, %{kind: "ticket", name: "Red kite", project_id: project.id})

    {:ok, %{fact: open}} =
      Ontology.assert(:owner, %{
        subject_id: kite.id,
        predicate: "status",
        value: "open",
        project_id: project.id
      })

    # What annex has says otherwise.
    %{rows: [row]} = Sync.export(project, [open.id])
    done = Ecto.UUID.generate(version: 7)
    row = Map.merge(row, %{"id" => done, "ref" => Ontology.Ref.generate(), "value" => "done"})
    assert {:ok, %{new: 1}} = Sync.import(project, "annex", [row])
    conflict = Repo.get_by!(Conflict, status: :open)
    assert Attention.state().rows |> Enum.filter(&(&1.kind == :conflict)) == []
    FactSync.heard("annex", %{project.id => {:same, %{}}})
    FactSync.standing(project.id)

    view = open(conn, project)

    assert has_element?(
             view,
             "#facts-conflicts[href='/projects/kite-shop?review=conflict']",
             "2 facts in conflict"
           )

    render_patch(view, ~p"/projects/#{project.slug}?fact=#{open.ref}")
    render_async(view)
    # Both facts were added at the same time, so either can be the first side.
    side = if conflict.fact_a_id == done, do: "a", else: "b"
    view |> element("#fact-conflict-keep-#{side}") |> render_click()
    assert %{status: :resolved} = Repo.get!(Conflict, conflict.id)
    assert Repo.get!(Ontology.Fact, open.id).replaced_by_id == done
    refute has_element?(view, "#facts-conflicts")

    view |> element("#fact-toast button", "Undo") |> render_click()
    assert %{status: :open} = Repo.get!(Conflict, conflict.id)
  end
end
