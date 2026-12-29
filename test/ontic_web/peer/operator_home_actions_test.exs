defmodule OnticWeb.Peer.OperatorHomeActionsTest do
  # Mark handled, Settle and Restore sent from another of the owner's
  # machines: each runs once here as the owner on that machine, and a repeat
  # never runs twice.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.{Attention, FleetStub, Holds, Ledger, Ontology, Pending, Repo, Sources}
  alias Ontic.Fleet.Remote
  alias Ontic.Pending.Item
  alias Ontic.Projects.Project
  alias OnticWeb.Peer.{OperatorController, ReadController}

  setup do
    FleetStub.use_stub!()
    FleetStub.write_key!("homebox", "operator-key")
    :ok
  end

  defp send_decision(kind, id, body) do
    build_conn()
    |> put_req_header("x-ontic-peer", "homebox")
    |> put_req_header("authorization", "Bearer operator-key")
    |> put_req_header("content-type", "application/json")
    |> dispatch(
      OnticWeb.AgentEndpoint,
      :post,
      "/peer/v1/operator/approvals/#{kind}/#{id}",
      Jason.encode!(body)
    )
  end

  # The decision as the other machine sends it: a fresh key and the digest
  # of the detail this machine's snapshot carries for the row.
  defp body(row_id, decision) do
    row = Attention.row(Attention.state(fleet: false), row_id)

    %{
      "idempotency_key" => Ecto.UUID.generate(),
      "decision" => decision,
      "digest" => Remote.digest(OperatorController.detail(row))
    }
  end

  defp item!(kind, summary, refs, attrs \\ %{}) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, summary, fn _change ->
        {:ok,
         Pending.open!(
           {:system, :test},
           Map.merge(%{kind: kind, summary: summary, refs: refs}, attrs)
         )}
      end)

    item
  end

  defp project! do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Home #{u}", slug: "home-#{u}", domain: :personal})

    project
  end

  defp settled_by(item) do
    change = Repo.get!(Ledger.Change, Pending.get(item.id).settled_change_id)
    [{change.actor_kind, change.actor_id}]
  end

  defp actors(reason) do
    Repo.all(
      from c in Ledger.Change,
        where: c.reason == ^reason,
        select: {c.actor_kind, c.actor_id}
    )
  end

  defp allow!(domains) do
    peer = %{
      name: "homebox",
      ssh_target: "me@homebox",
      ssh_key_path: "/k",
      allowed_domains: domains
    }

    File.write!(Ontic.Instances.peers_path(), Jason.encode!([peer]))
  end

  # A Scribe note read from a commit, and its row as the other machine draws it.
  defp scribe!(text) do
    dir = Ontic.TestTmp.dir!("linked-scribe")
    git = &System.cmd("git", ["-C", dir | &1])
    {_, 0} = git.(["init", "-q"])

    {_, 0} =
      git.(
        ~w(-c user.name=Fixture -c user.email=test@example.org -c core.hooksPath=/dev/null) ++
          ["commit", "--no-gpg-sign", "--allow-empty", "-qm", text]
      )

    slug = "scribe-#{System.unique_integer([:positive])}"

    {:ok, project} =
      Ontic.Projects.create(:owner, %{slug: slug, name: slug, domain: :personal, workdir: dir})

    {:ok, note} = Ontic.Scribe.index(project.id, :git_commit, %{})
    {project, note.item_id}
  end

  defp linked_row(item_id, snapshot) do
    peer = %{
      enabled: true,
      name: "other",
      status: :online,
      allowed_domains: [:personal],
      snapshot: snapshot
    }

    Enum.find(Remote.rows([peer]), &(&1.data.remote_id == "item-" <> item_id))
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "a Scribe note travels with its text and is approved once, as the owner on that machine" do
    allow!(["personal"])
    {project, item_id} = scribe!("Decision: Keep the receipt.")
    id = "item-" <> item_id
    row = linked_row(item_id, ReadController.build_snapshot(DateTime.utc_now(), :all, :personal))
    assert row.data.note == "Decision: Keep the receipt."
    assert Remote.offered(row) == ["approve", "settle"]

    # A text that is not the one they saw saves nothing.
    for digest <- [nil, "wrong"] do
      params = %{
        "idempotency_key" => Ecto.UUID.generate(),
        "decision" => "approve",
        "digest" => digest
      }

      assert json_response(send_decision("proposal", id, params), 409)["error"] =~ "changed"
    end

    params = %{
      "idempotency_key" => "note-1",
      "decision" => "approve",
      "digest" => row.data.digest
    }

    assert json_response(send_decision("proposal", id, params), 200) == %{"outcome" => "decided"}
    fact = Repo.get_by!(Ontic.Ontology.Fact, subject_id: project.node_id, predicate: "note")
    assert fact.review == :confirmed
    assert {:owner, "peer:homebox"} in actors("Accepted a project note")

    again = %{params | "idempotency_key" => "note-2"}
    assert json_response(send_decision("proposal", id, again), 200) == %{"outcome" => "already"}
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "Skip settles a Scribe note from another machine and saves nothing" do
    allow!(["personal"])
    {project, item_id} = scribe!("Decision: Drop the receipt.")
    id = "item-" <> item_id
    assert json_response(send_decision("proposal", id, body(id, "settle")), 200)
    assert Pending.get(item_id).status == :settled
    refute Repo.get_by(Ontic.Ontology.Fact, subject_id: project.node_id, predicate: "note")
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "a Scribe note outside the link's domains keeps its text and takes no answer" do
    {_project, item_id} = scribe!("Decision: Keep it here.")
    id = "item-" <> item_id

    # A link with the other domain alone does not learn that a note waits.
    allow!(["work"])
    snapshot = ReadController.build_snapshot(DateTime.utc_now(), :all, :work)
    assert linked_row(item_id, snapshot) == nil
    assert json_response(send_decision("proposal", id, body(id, "approve")), 410)

    # A machine that the links do not list has no domain.
    File.rm!(Ontic.Instances.peers_path())
    snapshot = ReadController.build_snapshot(DateTime.utc_now(), :all, :none)
    row = linked_row(item_id, snapshot)
    refute Jason.encode!(snapshot) =~ "Keep it here"
    assert row.data.blind?
    assert Remote.offered(row) == []

    for decision <- ~w(approve settle) do
      assert json_response(send_decision("proposal", id, body(id, decision)), 403)
    end

    assert Pending.get(item_id).status == :open
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "Skip puts away a proposal of any kind, and an older Ontic offers only Approve" do
    for refs <- [%{"board" => "/srv/boards/garden"}, %{"kind_key" => "a-new-kind"}] do
      item = item!(:proposal, "A proposal to skip", refs, %{offers: ["approve"]})
      id = "item-" <> item.id
      snapshot = ReadController.build_snapshot()
      row = linked_row(item.id, snapshot)
      assert Remote.offered(row) == ["approve", "settle"]
      assert row.data.meta[:adds] == if(refs["kind_key"], do: "kind_key")
      card = render_component(&OnticWeb.ObjectComponents.home_object/1, row: row)
      assert card =~ if(refs["kind_key"], do: "Add this kind", else: "Approve")

      older =
        update_in(snapshot["waiting"], fn all -> Enum.map(all, &%{&1 | "detail" => nil}) end)

      assert Remote.offered(linked_row(item.id, older)) == ["approve"]

      assert json_response(send_decision("proposal", id, body(id, "settle")), 200)
      assert %Item{status: :settled, receipt: "Skipped."} = Pending.get(item.id)
      assert {:owner, "peer:homebox"} in actors("Settled: A proposal to skip")
    end
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "a Scribe note from a machine on an older Ontic offers nothing here" do
    item = %{
      "id" => "item-old",
      "group" => "decide",
      "kind" => "proposal",
      "title" => "A note",
      "detail" => %{"local_only" => true}
    }

    caps = %{"home_actions" => true}
    row = linked_row("old", %{"waiting" => [item], "capabilities" => caps})
    assert Remote.offered(row) == []
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "Settle on a note runs once as the owner on that machine, and a repeat answers the first outcome" do
    project = project!()

    item =
      item!(:unguarded_session, "Bash ran unguarded", %{"path" => "lib/ontic.ex"}, %{
        project_id: project.id
      })

    id = "item-" <> item.id

    snapshot = Enum.find(ReadController.build_snapshot()["waiting"], &(&1["id"] == id))
    assert snapshot["detail"] == %{"project_slug" => project.slug, "path" => "lib/ontic.ex"}
    assert ReadController.build_snapshot()["capabilities"]["home_actions"] == true

    body = body(id, "settle")
    assert json_response(send_decision("note", id, body), 200) == %{"outcome" => "decided"}
    assert %Item{status: :settled} = Pending.get(item.id)
    assert actors("Settled: Bash ran unguarded") == [{:owner, "peer:homebox"}]

    # The same key answers from the cache; a new one finds it settled.
    assert json_response(send_decision("note", id, body), 200) == %{"outcome" => "decided"}

    assert json_response(send_decision("note", id, %{body | "idempotency_key" => "again"}), 200) ==
             %{"outcome" => "already"}

    assert length(actors("Settled: Bash ran unguarded")) == 1
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "Skip settles a run to grade and each handover step" do
    project = project!()
    attrs = %{project_id: project.id}

    steps =
      for step <- ~w(questions archive sources),
          do: item!(:handover_step, "Do the #{step}", %{"step" => step}, attrs)

    for item <- [item!(:grade_run, "Grade the acceptance run", %{}, attrs) | steps] do
      id = "item-" <> item.id
      waiting = ReadController.build_snapshot()["waiting"]
      assert Enum.find(waiting, &(&1["id"] == id))["detail"]["skip"]

      sent = body(id, "settle")
      assert json_response(send_decision("handover", id, sent), 200)
      assert json_response(send_decision("handover", id, sent), 200)

      assert %{status: :settled, receipt: receipt} = Pending.get(item.id)
      assert receipt == Ontic.Handover.skipped()
      assert [{:owner, "peer:homebox"}] = settled_by(item)
    end
  end

  @tag spec: "ontic.attention.remote_undo"
  test "Skip, Thumbs up and Keep the change name their change, and Undo takes it back once" do
    attrs = %{project_id: project!().id}
    report = item!(:report, "The week in short", %{}, attrs)
    step = item!(:grade_run, "Grade the acceptance run", %{}, attrs)
    changed = item!(:agent_changed, "The model of an agent changed", %{}, attrs)

    for {kind, item, decision} <- [
          {"report", report, "thumbs_up"},
          {"handover", step, "settle"},
          {"agent_changed", changed, "settle"}
        ] do
      id = "item-" <> item.id
      answer = json_response(send_decision(kind, id, body(id, decision)), 200)
      assert %{"outcome" => "decided", "change" => change} = answer
      assert Pending.get(item.id).settled_change_id == change

      undo = fn -> json_response(send_decision(kind, id, undo(change)), 200) end
      assert undo.() == %{"outcome" => "decided"}
      assert Pending.get(item.id).status == :open
      assert undo.() == %{"outcome" => "already"}
    end

    # What the owner settled on this machine itself is not theirs to take back from there.
    {:ok, %{settled_change_id: change}} = Attention.skip(step.id)
    id = "item-" <> step.id

    assert %{"outcome" => "already"} =
             json_response(send_decision("handover", id, undo(change)), 200)

    assert Pending.get(step.id).status == :settled
  end

  defp undo(change),
    do: %{"decision" => "undo", "change" => change, "idempotency_key" => Ecto.UUID.generate()}

  @tag spec: "ontic.attention.remote_home_actions"
  test "Approve on the sources step approves the list they saw, and no newer one" do
    project = project!()
    pm = Ontic.Agents.get("chief-of-staff") || hd(Repo.all(Ontic.Agents.Agent))
    actor = {:agent, pm.id, Ontic.ToolsHelpers.session!(pm).id, 1}
    sources = fn name -> [%{"kind" => "jira", "name" => name, "reason" => "Every ask"}] end
    {:ok, first} = Sources.propose_list(actor, project, sources.("Open"))

    id = "item-" <> first.item_id
    detail = OperatorController.detail(Attention.row(Attention.state(fleet: false), id))
    assert detail["sources"] == sources.("Open")
    saw = body(id, "approve")

    {:ok, second} = Sources.propose_list(actor, project, sources.("Closed"))

    assert %{"error" => "It changed" <> _} =
             json_response(send_decision("handover", id, saw), 409)

    assert Sources.approved_list(project) == nil

    id = "item-" <> second.item_id
    sent = body(id, "approve")
    assert json_response(send_decision("handover", id, sent), 200) == %{"outcome" => "decided"}
    assert Sources.approved_list(project).id == second.id
    assert settled_by(%{id: second.item_id}) == [{:owner, "peer:homebox"}]

    again = %{sent | "idempotency_key" => "again"}
    assert json_response(send_decision("handover", id, again), 200) == %{"outcome" => "already"}

    step = item!(:handover_step, "Write", %{"step" => "questions"}, %{project_id: project.id})
    id = "item-" <> step.id
    assert json_response(send_decision("handover", id, body(id, "approve")), 422)
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "Keep and Combine settle a conflict as the owner on that machine" do
    Ontic.ToolsHelpers.seed!()
    project = project!()

    conflict = fn name ->
      {:ok, node} =
        Ontology.create_node(:owner, %{kind: "decision", name: name, project_id: project.id})

      for value <- ["Live since Monday", "Late by a week"] do
        {:ok, _} =
          Ontology.assert({:system, :fixture}, %{
            subject_id: node.id,
            predicate: "status",
            value: value,
            project_id: project.id
          })
      end

      Enum.find(Attention.state(fleet: false).rows, &(&1.title == name <> " status"))
    end

    row = conflict.("Import")
    assert %{"label" => "status", "sides" => [a, _b]} = OperatorController.detail(row)["conflict"]
    assert a["value"] == "Live since Monday"

    wrong = Map.put(body(row.id, "keep"), "choice", "c")
    assert json_response(send_decision("conflict", row.id, wrong), 422)
    keep = Map.put(body(row.id, "keep"), "choice", "a")
    assert json_response(send_decision("conflict", row.id, keep), 200)
    assert settled_by(row.data.item) == [{:owner, "peer:homebox"}]

    row = conflict.("Export")
    blank = Map.put(body(row.id, "combine"), "note", " ")
    assert json_response(send_decision("conflict", row.id, blank), 422)
    combine = Map.put(body(row.id, "combine"), "note", "Live since Monday, a week late")
    assert json_response(send_decision("conflict", row.id, combine), 200)
    assert settled_by(row.data.item) == [{:owner, "peer:homebox"}]
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "an agent's change carries what changed, as text" do
    from = %{"name" => "Before", "description" => "One\nTwo", "lead_agent_id" => nil}
    to = %{"name" => "After", "description" => "One\nThree", "lead_agent_id" => "x"}
    refs = %{"project_id" => "p", "fields" => Map.keys(from), "from" => from, "to" => to}

    assert %Item{kind: :agent_changed, refs: refs}
           |> Pending.changes()
           |> Enum.sort_by(& &1.label) ==
             [
               %{label: "Description", from: "Two", to: "Three"},
               %{label: "Name", from: "Before", to: "After"}
             ]
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "Restore on a project change puts it back as the owner on that machine" do
    project = project!()

    item =
      item!(:agent_changed, "An agent renamed the project", %{
        "project_id" => project.id,
        "from" => %{"name" => "Before"}
      })

    id = "item-" <> item.id
    assert OperatorController.detail(Attention.row(Attention.state(fleet: false), id))["restore"]

    assert json_response(send_decision("agent_changed", id, body(id, "restore")), 200) ==
             %{"outcome" => "decided"}

    assert Repo.get(Project, project.id).name == "Before"
    assert %Item{status: :settled} = Pending.get(item.id)
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "answering and dismissing a remote :question hold routes through Holds with peer actor" do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    s = Ontic.ToolsHelpers.seed!()
    fake = Ontic.FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    {:ok, sid} = Ontic.Runtime.start_session(s.pm)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Runtime.topic(sid))
    assert_receive {:session, ^sid, {:event, %{event: {:session_started, _}}}}, 5_000

    open_q = fn msg_id ->
      :ok = Ontic.Runtime.send_message(sid, msg_id, "!approval AskUserQuestion")

      assert_receive {:session, ^sid,
                      {:event, %{event: {:approval_requested, %{request_id: req}}}}},
                     5_000

      call = %{
        request_id: req,
        tool: "AskUserQuestion",
        tool_use_id: "toolu_" <> msg_id,
        kind: :question,
        questions: [
          %{
            "id" => "Pick a rollout mode",
            "header" => "Rollout",
            "question" => "Pick a rollout mode",
            "options" => [%{"label" => "Canary", "description" => "Gradual"}],
            "multiple" => false,
            "other" => true,
            "secret" => false
          }
        ]
      }

      {:ask, hold} = Ontic.Runtime.Gate.question(call, %{session_id: sid})
      hold
    end

    hold1 = open_q.("m-q1")
    row_id = "question-" <> hold1.ref
    q_row = Attention.row(Attention.state(fleet: false), row_id)
    assert q_row.kind == :question

    detail = OperatorController.detail(q_row)
    assert %{"hold" => %{"kind" => "question", "payload" => %{"questions" => [q | _]}}} = detail
    assert detail["chat_slug"] == "triage-pm"

    # Answering without answers returns 422.
    bad_body = body(q_row.id, "answer")
    assert json_response(send_decision("question", q_row.id, bad_body), 422)["error"] =~ "Answer"

    # Answering with answers settles the question hold and delivers the answer to the harness.
    good_body =
      q_row.id
      |> body("answer")
      |> Map.put("answers", %{q["id"] => ["Canary"]})

    assert json_response(send_decision("question", q_row.id, good_body), 200) == %{
             "outcome" => "decided"
           }

    assert Ontic.Holds.get(hold1.ref).status == :approved
    refute Attention.row(Attention.state(fleet: false), q_row.id)

    # A second try with a fresh idempotency key sees the settled question hold and answers already.
    assert json_response(
             send_decision("question", q_row.id, %{good_body | "idempotency_key" => "again-q"}),
             200
           ) == %{"outcome" => "already"}

    assert_receive {:session, ^sid, {:status, :idle}}, 5_000
    assert is_binary(fake.log)

    # Open a second question and dismiss it remotely.
    hold2 = open_q.("m-q2")
    q2_id = "question-" <> hold2.ref

    assert json_response(
             send_decision("question", q2_id, %{
               "idempotency_key" => Ecto.UUID.generate(),
               "decision" => "dismiss"
             }),
             200
           ) == %{"outcome" => "decided"}

    assert Ontic.Holds.get(hold2.ref).status == :denied
  end

  describe "a decision and a routine from a thread here" do
    setup do
      Ontic.ToolsHelpers.clean_secrets(%{})
      s = Ontic.ToolsHelpers.seed!()
      session = Ontic.ToolsHelpers.session!(s.pm)

      %{
        row: %{agent_id: s.pm.id, session_id: session.id, project_id: s.triage.id, turn: 1},
        pm: s.pm
      }
    end

    @tag spec: "ontic.attention.remote_approvals"
    test "one choice on offer settles the decision once, and the snapshot names its thread", %{
      row: row
    } do
      ask = fn ->
        {:ok, hold} =
          Holds.open_decision_ask(row, %{
            topic: "Old backups",
            question: "Delete them?",
            options: [%{"label" => "Move them"}, %{"label" => "Delete them"}]
          })

        "decision-" <> hold.ref
      end

      id = ask.()
      [sent] = for %{"id" => ^id} = w <- ReadController.build_snapshot()["waiting"], do: w
      assert sent["thread"] == "triage-pm"
      assert sent["detail"]["hold"]["payload"]["question"] == "Delete them?"

      answer = Map.put(body(id, "decide"), "choice", "Burn them")
      assert json_response(send_decision("decision_ask", id, answer), 422)

      stale = %{answer | "choice" => "Move them", "digest" => "another"}
      assert json_response(send_decision("decision_ask", id, stale), 409)["error"] =~ "changed"

      answer = %{answer | "choice" => "Move them", "idempotency_key" => "first"}
      assert json_response(send_decision("decision_ask", id, answer), 200)["outcome"] == "kept"

      # It waits here, so the snapshot lists it apart, with the answer but not who gave it.
      snapshot = ReadController.build_snapshot()
      assert Enum.filter(snapshot["waiting"], &(&1["id"] == id)) == []

      assert [%{"id" => ^id, "answer" => %{"choice" => "Move them"} = kept}] =
               snapshot["answered"]

      assert map_size(kept) == 1

      late = %{answer | "choice" => "Delete them", "idempotency_key" => "second"}
      assert json_response(send_decision("decision_ask", id, late), 200)["outcome"] == "already"
      "decision-" <> ref = id

      # Undo opens it again there and here, for every link that lists it.
      undo = &%{"decision" => "undo", "idempotency_key" => &1}

      assert json_response(send_decision("decision_ask", id, undo.("u1")), 200)["outcome"] ==
               "decided"

      assert ReadController.build_snapshot()["answered"] == []

      assert json_response(send_decision("decision_ask", id, undo.("u2")), 200)["outcome"] ==
               "already"

      again = %{answer | "idempotency_key" => "third"}
      assert json_response(send_decision("decision_ask", id, again), 200)["outcome"] == "kept"
      assert {:ok, _} = Holds.send_answer(Holds.get(ref).id, DateTime.add(DateTime.utc_now(), 7))

      assert json_response(send_decision("decision_ask", id, undo.("u3")), 200)["outcome"] ==
               "already"

      assert %{status: :approved, payload: %{"decision" => %{"choice" => "Move them"}}} =
               Holds.get(ref)

      # Asked again, the same choice records again.
      id = ask.()
      again = Map.put(body(id, "decide"), "choice", "Move them")
      assert json_response(send_decision("decision_ask", id, again), 200)["outcome"] == "kept"
    end

    @tag spec: "ontic.attention.remote_approvals"
    test "Approve makes the routine once", %{row: row, pm: pm} do
      {:ok, hold} =
        Holds.open_routine_proposal(row, %{
          target_agent: pm,
          name: "Check the backup",
          prompt: "Compare the row counts.",
          cron: "0 7 * * *",
          cadence: "every day at 07:00",
          delivery: "own_thread"
        })

      id = "routine-prop-" <> hold.ref

      for {key, outcome} <- [{"a", "decided"}, {"b", "already"}] do
        body =
          Map.put(
            if(key == "a", do: body(id, "approve"), else: %{"decision" => "approve"}),
            "idempotency_key",
            key
          )

        assert json_response(send_decision("routine_proposal", id, body), 200)["outcome"] ==
                 outcome
      end

      assert [_one] = for(s <- Ontic.Schedules.list(), s.name == "Check the backup", do: s)
    end
  end

  ## What stopped here: a failed routine, a stuck session and a paused watch

  defp stopped! do
    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    Ontic.ToolsHelpers.clean_secrets(%{})
    allow!(["work"])
    Ontic.ToolsHelpers.seed!().pm
  end

  # The rows of these kinds as the linked machine draws them.
  defp rows(domain) do
    snapshot = DateTime.utc_now() |> ReadController.build_snapshot(:all, domain) |> plain()

    peer = %{
      enabled: true,
      name: "here",
      status: :online,
      allowed_domains: if(domain == :all, do: [:work, :personal], else: [domain]),
      snapshot: snapshot
    }

    for row <- Remote.rows([peer]),
        row.kind in [:stuck_session, :failed_routine, :paused_watch],
        do: row
  end

  defp plain(term), do: term |> Jason.encode!() |> Jason.decode!()

  defp row(kind), do: Enum.find(rows(:work), &(&1.kind == kind))

  defp decide(row, decision, status \\ 200) do
    row.kind
    |> send_decision(row.data.remote_id, %{
      "idempotency_key" => Ecto.UUID.generate(),
      "decision" => decision,
      "digest" => row.data.digest
    })
    |> json_response(status)
  end

  defp routine!(agent) do
    {:ok, schedule} =
      Ontic.Schedules.create(%{
        "name" => "Morning brief",
        "prompt" => "Check the queue",
        "agent_id" => agent.id,
        "cron" => "30 8 * * 1-5"
      })

    failed_run!(schedule, DateTime.utc_now())
    schedule
  end

  defp failed_run!(schedule, at) do
    Repo.insert!(%Ontic.Schedules.Run{
      schedule_id: schedule.id,
      trigger: :scheduled,
      status: :failed,
      message_id: "run-#{System.unique_integer([:positive])}",
      started_at: at,
      finished_at: at,
      error: "Profile rate limited"
    })
  end

  defp watch!(agent, domain, fields \\ %{}) do
    %Ontic.Watches.Watch{
      kind: :interval,
      status: :paused,
      domain: domain,
      target_type: :agent,
      target_id: agent.id,
      created_by_agent_id: agent.id,
      label: "Look at the deploy",
      prompt: "The words of the prompt.",
      stop_condition: "the build is green",
      interval_seconds: 3600,
      runs_count: 4,
      next_run_at: DateTime.utc_now()
    }
    |> Map.merge(fields)
    |> Repo.insert!()
  end

  defp personal!(name) do
    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: name, slug: String.downcase(name), domain: :personal})

    {:ok, lead} = Ontic.Projects.Lead.ensure(:owner, project)
    lead
  end

  @tag spec: "ontic.attention.remote_stopped"
  test "a failed routine shows its error there, and is run again or dismissed" do
    pm = stopped!()
    schedule = routine!(pm)
    row = row(:failed_routine)
    assert {row.title, row.data.error} == {"Routine Morning brief failed", "Profile rate limited"}
    assert Remote.offered(row) == ["run", "dismiss"]

    assert %{"outcome" => "decided"} = decide(row, "run")

    assert Enum.any?(Repo.all(Oban.Job), &(&1.args["trigger"] == "manual"))

    # Another run failed since they looked, so Dismiss would clear what they never saw.
    failed_run!(schedule, DateTime.add(DateTime.utc_now(), 60))
    decide(row, "dismiss", 409)
    decide(row(:failed_routine), "dismiss")
    assert row(:failed_routine) == nil
  end

  @tag spec: "ontic.attention.remote_stopped"
  test "a stuck session says why it stopped, opens its thread and is marked handled" do
    pm = stopped!()

    Repo.insert!(%Ontic.Sessions.Session{
      agent_id: pm.id,
      agent_version_id: Ontic.Agents.current_version(pm).id,
      kind: :chat,
      harness: :claude,
      profile: "work",
      domain: :work,
      status: :ended,
      end_reason: :crashed,
      ended_at: DateTime.utc_now()
    })

    row = row(:stuck_session)
    assert row.data.error == "crashed"
    assert row.data.thread.path == "/instances/here/chat/" <> pm.slug
    assert {row.action, Remote.offered(row)} == {:retry, ["mark_handled"]}
    decide(row, "mark_handled")
    assert row(:stuck_session) == nil

    allow!(["work", "personal"])
    assert %{"outcome" => "already"} = decide(row, "mark_handled")
  end

  @tag spec: "ontic.attention.remote_stopped"
  test "a paused watch says when it ran and goes on or stops there" do
    pm = stopped!()
    [goes, stops] = for _ <- 1..2, do: watch!(pm, :work)
    by_id = Map.new(rows(:work), &{&1.data.remote_id, &1})
    [first, second] = for w <- [goes, stops], do: by_id["watch-" <> w.id]
    assert first.data.watch.stop_condition == "the build is green"
    assert Remote.offered(first) == ["keep_watch", "stop_watch"]

    refute Jason.encode!(ReadController.build_snapshot(DateTime.utc_now(), :all, :work)) =~
             "The words of the prompt"

    decide(first, "keep_watch")
    decide(second, "stop_watch")
    assert Repo.reload!(goes).status == :active
    assert Repo.reload!(stops).status == :cancelled
    assert rows(:work) == []
  end

  @tag spec: "ontic.attention.remote_stopped"
  test "a watch that the daily limit holds can only be stopped" do
    pm = stopped!()
    watch!(pm, :work, %{status: :active, held: :budget})
    assert Remote.offered(row(:paused_watch)) == ["stop_watch"]
  end

  @tag spec: "ontic.attention.remote_stopped"
  test "a link for one domain gets only what is of that domain" do
    pm = stopped!()
    lead = personal!("Tidewrack")
    # The login says work, and the project it wakes says personal.
    hidden = watch!(lead, :work)
    routine!(lead)
    watch!(pm, :work)

    assert [%{kind: :paused_watch}] = rows(:work)
    assert length(rows(:all)) == 3

    id = "watch-" <> hidden.id
    assert Attention.row(Attention.state(fleet: false), id)
    row = Enum.find(rows(:all), &(&1.data.remote_id == id))
    assert %{"error" => "gone"} = decide(row, "stop_watch", 410)
    assert Repo.reload!(hidden).status == :paused
  end
end
