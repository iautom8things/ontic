defmodule OnticWeb.LinkedHandoverTest do
  # The Handover tab of a project on a linked machine, annex, and the calls behind it.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ontic.ToolsHelpers, only: [put_env: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Handover, Ledger, Ontology, Pending, Projects, Repo, Sources}
  alias Ontic.Backfill.Run
  alias OnticWeb.Peer.HandoverController

  setup do
    FleetStub.use_stub!()
    :ok
  end

  describe "the tab" do
    setup [:register_and_log_in_owner]

    @entry %{
      "slug" => "harbour",
      "name" => "Harbour",
      "domain" => "work",
      "repo" => "northwind/harbour"
    }

    @state %{
      "from" => "the old desk",
      "count" => 2,
      "questions" => %{"1" => "Who opens the lock?"},
      "saved_at" => nil,
      "archive" => nil,
      "downloads" => [
        %{"name" => "desk.jsonl", "size" => 2048, "at" => "2026-12-20T10:00:00Z"}
      ],
      "list" => %{
        "id" => "list-1",
        "approved_at" => nil,
        "sources" => [%{"kind" => "slack", "name" => "#harbour", "reason" => "Daily talk"}]
      }
    }

    @answer %{
      "id" => "answer-1",
      "position" => 1,
      "question" => "Who opens the lock?",
      "text" => "Zuri does. [[f-1abc234]]",
      "no_text" => nil,
      "mark" => nil,
      "cited" => [],
      "not_looked_up" => ["Slack #harbour, Dec 4"],
      "unknown" => [],
      "grader" => nil,
      "missing" => []
    }

    @claude %{
      "harness" => "claude",
      "state" => "done",
      "line" => "Finished 10:00.",
      "kind" => "turn",
      "word" => "1 to grade",
      "start" => "Run again",
      "refused" => false,
      "answers" => [@answer]
    }

    @acceptance %{
      "state" => "call",
      "lamp" => ["turn", "1 to grade"],
      "verdict" => "Not passing yet. Codex has no finished run.",
      "facts" => %{
        "f-1abc234" => %{"text" => "Slack #harbour, Dec 5", "state" => "solid", "marks" => []}
      },
      "runs" => [
        @claude,
        %{@claude | "harness" => "codex", "state" => "not_run", "word" => "Not run"}
        |> Map.merge(%{"kind" => "quiet", "start" => "Run", "answers" => []})
      ]
    }

    # annex answers each step with `reply`.
    defp annex!(project \\ %{"handover" => true}, reply \\ &{200, &1}, state \\ @state) do
      test = self()

      FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "leads", [@entry]), fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/peer/v1/projects/harbour"} ->
            Req.Test.json(conn, @entry |> Map.put("workers", []) |> Map.merge(project))

          {"GET", "/peer/v1/operator/projects/harbour/handover"} ->
            Req.Test.json(conn, state)

          {"POST", "/peer/v1/operator/projects/harbour/handover"} ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            send(test, {:step, Jason.decode!(body)})
            {status, answer} = reply.(state)
            conn |> Plug.Conn.put_status(status) |> Req.Test.json(answer)
        end
      end)
    end

    defp open!(conn, query \\ "?tab=handover") do
      {:ok, view, _html} = live(conn, "/instances/annex/projects/harbour" <> query)
      # The project first, then its handover.
      render_async(view)
      render_async(view)
      view
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "does each step there", %{conn: conn} do
      annex!()
      view = open!(conn)
      assert has_element?(view, "#question-1", "Who opens the lock?")

      view
      |> form("#questions-form", questions: %{"2" => "Who pays the pilot?"})
      |> render_submit()

      render_async(view)

      assert_received {:step,
                       %{"step" => "questions", "texts" => %{"2" => "Who pays the pilot?"}}}

      view |> form("#import-form", import: %{files: ["desk.jsonl"]}) |> render_submit()
      render_async(view)
      assert_received {:step, %{"step" => "archive", "files" => ["desk.jsonl"]}}

      view |> element("#approve-sources") |> render_click()
      render_async(view)
      assert_received {:step, %{"step" => "sources", "list" => "list-1"}}
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "a refused step says why and keeps what was typed", %{conn: conn} do
      annex!(%{"handover" => true}, fn _state -> {422, %{"error" => "The disk is full."}} end)
      view = open!(conn)

      view
      |> form("#questions-form", questions: %{"2" => "Who pays the pilot?"})
      |> render_submit()

      render_async(view)
      assert render(view) =~ "The disk is full."
      assert has_element?(view, "#question-2", "Who pays the pilot?")
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "grades an answer and starts a run there", %{conn: conn} do
      annex!(%{"handover" => true}, &{200, &1}, Map.put(@state, "acceptance", @acceptance))
      view = open!(conn, "?tab=handover&step=acceptance")

      assert has_element?(view, "#hs-acceptance[data-target]", "1 to grade")
      assert has_element?(view, "#run-claude-answer-1", "Zuri does.")
      assert has_element?(view, "#run-claude-answer-1", "Slack #harbour, Dec 5")
      assert has_element?(view, "#run-claude-answer-1-unserved", "Slack #harbour, Dec 4")
      refute has_element?(view, "#linked-handover-rest", "acceptance run")

      view |> element("#run-claude-answer-1-grade-right") |> render_click()
      render_async(view)
      assert_received {:step, %{"step" => "mark", "answer" => "answer-1", "mark" => "right"}}

      view |> element("#run-codex-start") |> render_click()
      render_async(view)
      assert_received {:step, %{"step" => "run", "harness" => "codex"}}

      view |> element("#run-claude-toggle") |> render_click()
      refute has_element?(view, "#run-claude-answers")
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "reads again while a run asks, and holds no button back", %{conn: conn} do
      running = put_in(@acceptance, ["runs", Access.at(0), "state"], "running")
      annex!(%{"handover" => true}, &{200, &1}, Map.put(@state, "acceptance", running))
      view = open!(conn)

      send(view.pid, :read_linked_handover)
      view |> element("#run-claude-answer-1-grade-wrong") |> render_click()
      render_async(view)
      assert_received {:step, %{"step" => "mark", "mark" => "wrong"}}
    end

    @digest %{
      "facts" => 41,
      "secrets" => 2,
      "coverage" => %{"done" => 3, "total" => 4},
      "states" => %{"unreviewed" => 38, "conflict" => 1, "changed" => 0, "gone" => 0},
      "source_count" => 16,
      "sources" => [%{"id" => "s1", "label" => "Slack #harbour", "count" => 30}],
      "merges" => [
        %{"a_id" => "n1", "b_id" => "n2", "a" => "Zuri", "b" => "Zuri K", "why" => "91% alike"}
      ],
      "settled_at" => nil
    }

    @tag spec: "ontic.web.project.req.linked_handover"
    test "shows the digest, with nothing to press that acts there", %{conn: conn} do
      annex!(%{"handover" => true}, &{200, &1}, Map.put(@state, "digest", @digest))
      view = open!(conn, "?tab=handover&step=digest")

      assert has_element?(view, "#hs-digest[data-target]", "41 facts from 16 sources")
      assert has_element?(view, "#digest-review-unreviewed", "38")
      assert has_element?(view, "#digest-review-conflict", "1")
      refute has_element?(view, "#digest-review-changed")
      assert has_element?(view, "#digest-source-s1", "Slack #harbour")
      assert has_element?(view, "#hs-digest", "and 8 more")
      assert has_element?(view, "#digest-merges", "Zuri K")
      assert has_element?(view, "#hs-digest", "read 3 of 4 parts")
      assert has_element?(view, "#digest-on-home")
      refute has_element?(view, "#hs-digest :is(a, button)")
      refute has_element?(view, "#linked-handover-rest", "review")
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "a digest with a thumbs up is done", %{conn: conn} do
      settled = %{@digest | "settled_at" => "2026-12-20T10:00:00Z"}
      annex!(%{"handover" => true}, &{200, &1}, Map.put(@state, "digest", settled))
      view = open!(conn)
      assert has_element?(view, "#hs-digest", "You gave it a thumbs up.")
      refute has_element?(view, "#digest-on-home")
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "a digest to come says so", %{conn: conn} do
      annex!(%{"handover" => true}, &{200, &1}, Map.put(@state, "digest", nil))
      assert conn |> open!() |> has_element?("#hs-digest", "when the backfill is done")
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "an older Ontic keeps its digest and its acceptance run", %{conn: conn} do
      annex!()
      view = open!(conn)
      refute has_element?(view, "#hs-digest")
      refute has_element?(view, "#hs-acceptance")
      assert has_element?(view, "#linked-handover-rest", "its review and the acceptance run")
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "an older Ontic has no such tab", %{conn: conn} do
      annex!(%{})
      view = open!(conn)
      refute has_element?(view, "#tab-handover")
      refute has_element?(view, "#handover")
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "a project without a handover has no such tab", %{conn: conn} do
      annex!(%{"handover" => false})
      refute conn |> open!() |> has_element?("#tab-handover")
    end
  end

  describe "the calls" do
    setup do
      dir = Ontic.TestTmp.dir!("linked-handover")
      put_env(Ontic.Paths, Keyword.put(Ontic.Env.get(Ontic.Paths, []), :downloads, dir))
      slug = "pier-#{System.unique_integer([:positive])}"

      {:ok, project} =
        Projects.create(:owner, %{
          slug: slug,
          name: "Pier",
          domain: :work,
          handover_from: "the old desk"
        })

      %{project: project, dir: dir}
    end

    defp call(action, project, params \\ %{}, domains \\ [:work]) do
      conn =
        build_conn() |> assign(:peer_domains, domains) |> assign(:peer_name, "annex")

      params = Map.put(params, "slug", project.slug)
      conn = apply(HandoverController, action, [conn, params])
      {conn.status, Jason.decode!(conn.resp_body)}
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "save questions, and name files in Downloads", %{project: project, dir: dir} do
      File.write!(Path.join(dir, "desk.jsonl"), "{}\n")
      step = %{"step" => "questions", "texts" => %{"3" => "Who opens the lock?"}}

      assert {200, %{"questions" => %{"3" => "Who opens the lock?"}, "archive" => nil} = state} =
               call(:create, project, step)

      assert [%{"name" => "desk.jsonl"} = file] = state["downloads"]
      refute Map.has_key?(file, "path")
      assert %{3 => %{text: "Who opens the lock?"}} = Handover.questions(project)

      # A path that Downloads does not list is not read.
      assert {422, %{"error" => _why}} =
               call(:create, project, %{"step" => "archive", "files" => ["/etc/passwd"]})
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "approve the list that waits, and no other", %{project: project} do
      {:ok, list} =
        Sources.propose_list(:owner, project, [
          %{"kind" => "slack", "name" => "#pier", "reason" => "Daily talk"}
        ])

      other = %{"step" => "sources", "list" => Ecto.UUID.generate()}
      assert {422, %{"error" => "There is a newer list" <> _}} = call(:create, project, other)

      assert {200, %{"list" => %{"approved_at" => at}}} =
               call(:create, project, %{"step" => "sources", "list" => list.id})

      assert is_binary(at)
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "send the digest of a finished backfill", %{project: project} do
      assert {200, %{"digest" => nil}} = call(:show, project)

      people =
        for name <- ["Zuri", "Zuri K"] do
          node = %{kind: :person, name: name, project_id: project.id}
          {:ok, node} = Ontology.create_node(:owner, node)
          fact = %{subject_id: node.id, predicate: "note", value: "v", project_id: project.id}
          {:ok, _written} = Ontology.assert(:owner, fact)
          node.id
        end

      refs = %{
        "facts" => 2,
        "secrets" => 1,
        "coverage" => %{"done" => 3, "total" => 4},
        "node_merges" => [people ++ [0.91]]
      }

      {:ok, {_change, item}} =
        Ledger.transact({:system, :test}, "Finish a backfill", fn _change ->
          item =
            Pending.open!({:system, :test}, %{
              kind: :digest,
              summary: "The backfill wrote 2 facts",
              refs: refs,
              project_id: project.id
            })

          Repo.insert!(%Run{
            project_id: project.id,
            started_at: DateTime.utc_now(),
            status: :done,
            digest_item_id: item.id
          })

          {:ok, item}
        end)

      assert {200, %{"digest" => digest}} = call(:show, project)
      assert %{"facts" => 2, "secrets" => 1, "settled_at" => nil} = digest
      assert digest["coverage"] == %{"done" => 3, "total" => 4}
      assert %{"unreviewed" => _, "conflict" => 0} = digest["states"]
      assert [%{"a" => "Zuri", "b" => "Zuri K", "why" => _}] = digest["merges"]
      assert length(digest["sources"]) == digest["source_count"]

      {:ok, _item} = Pending.settle(:owner, item.id)
      assert {200, %{"digest" => %{"settled_at" => "" <> _}}} = call(:show, project)
    end

    @tag spec: "ontic.web.project.req.linked_handover"
    test "another domain and a project without a handover are not there", %{project: project} do
      assert {404, %{"error" => _}} = call(:show, project, %{}, [:personal])
      {:ok, plain} = Projects.update(:owner, project, %{handover_from: nil})
      assert {404, _} = call(:show, plain)
    end
  end
end
