defmodule Ontic.Turns.TurnsTest do
  # The turn-end checks on fake-harness turns: cited refs and the uncited
  # mark, and artifact nodes linked to the project, the agent and the
  # conversation whether or not the agent called link_artifact.
  use Ontic.RuntimeCase, async: true

  @moduletag :context

  alias Ontic.{Repo, Tools, Turns}
  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Sessions.{Session, Turn}

  defp served!(id) do
    session = Repo.get!(Session, id)

    {:ok, node} =
      Ontic.Ontology.create_node(:owner, %{
        kind: :ticket,
        name: "Poller",
        project_id: session.project_id
      })

    {:ok, %{fact: fact}} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "status",
        value: "Active",
        project_id: session.project_id
      })

    {:ok, _} = Tools.call(Ontic.ToolsHelpers.ctx(session), "ontology_get", %{"id" => fact.ref})
    fact.ref
  end

  defp turn(id, seq), do: Repo.get_by!(Turn, session_id: id, seq: seq)

  defp report!(id) do
    assert_receive {:session, ^id, {:turn_report, report}}, 5_000
    report
  end

  describe "cited refs and the uncited mark" do
    @tag spec: "ontic.tools.uncited_turn_marked"
    @tag spec: "ontic.tools.scn.read_without_citation"
    test "a turn served a ref that cites none is marked uncited", %{seeded: s} do
      id = start!(s.pm)
      served!(id)
      say!(id, "m-1", "!reply Zuri owns the poller.")
      await_event(id, {:turn_done, _})

      assert %{uncited: true, cited: []} = report!(id)
      assert %Turn{uncited: true, cited_refs: []} = turn(id, 1)
    end

    @tag spec: "ontic.tools.uncited_turn_marked"
    @tag spec: "ontic.tools.scn.cited_turn_not_marked"
    test "a turn that cites its served ref records it and is not marked", %{seeded: s} do
      id = start!(s.pm)
      ref = served!(id)
      say!(id, "m-1", "!reply Zuri owns the poller [[#{ref}]], says [[#{ref}]].")
      await_event(id, {:turn_done, _})

      assert %{uncited: false, cited: [^ref]} = report!(id)
      assert %Turn{uncited: false, cited_refs: [^ref]} = turn(id, 1)
    end

    @tag spec: "ontic.tools.uncited_turn_marked"
    @tag spec: "ontic.tools.scn.no_read_not_marked"
    test "a turn served no ref is never marked uncited", %{seeded: s} do
      id = start!(s.pm)
      say!(id, "m-1", "!reply What should we look at first?")
      await_event(id, {:turn_done, _})

      assert %{uncited: false} = report!(id)
      assert %Turn{uncited: false, cited_refs: []} = turn(id, 1)
    end

    @tag spec: "ontic.tools.uncited_turn_marked"
    test "incidental refs on operational or worker turns are not flagged uncited", %{seeded: s} do
      id = start!(s.pm)
      session = Repo.get!(Session, id)
      ref = served!(id)

      # Even when a ref was served earlier, an operational non-ontology tool turn is not flagged.
      events = [
        {:tool_started, %{call_id: "c1", name: "status_waiting", kind: :mcp}},
        {:tool_updated, %{call_id: "c1", status: :completed, summary: ""}},
        {:text_delta, %{message_id: "a1", text: "Merged PR #42."}}
      ]

      assert %{uncited: false} = Turns.check(session, 1, events)

      # An explicit ontology query turn without citations IS flagged uncited.
      ont_events = [
        {:tool_started, %{call_id: "c2", name: "mcp__ontic__ontology_get", kind: :mcp}},
        {:tool_updated, %{call_id: "c2", status: :completed, summary: ""}},
        {:text_delta, %{message_id: "a2", text: "Zuri owns it."}}
      ]

      assert %{uncited: true} = Turns.check(session, 1, ont_events)

      # Citing the served ref clears uncited.
      cited_events = [
        {:tool_started, %{call_id: "c3", name: "mcp__ontic__ontology_get", kind: :mcp}},
        {:tool_updated, %{call_id: "c3", status: :completed, summary: ""}},
        {:text_delta, %{message_id: "a3", text: "Zuri owns it [[#{ref}]]."}}
      ]

      assert %{uncited: false, cited: [^ref]} = Turns.check(session, 1, cited_events)

      # Worker sessions are never flagged uncited.
      worker = %{session | kind: :worker}
      assert %{uncited: false} = Turns.check(worker, 1, ont_events)
    end
  end

  describe "artifact links" do
    setup do
      dir = Ontic.TestTmp.dir!("artifacts")
      %{dir: dir, vault: Ontic.Paths.vault_dir()}
    end

    defp links(node_id) do
      Repo.all(
        from f in Fact,
          join: o in Node,
          on: o.id == f.object_node_id,
          where: f.subject_id == ^node_id,
          select: {f.predicate, o.kind_key, o.id}
      )
    end

    @tag spec: "ontic.ontology.req.artifacts_linked_at_turn_end"
    @tag spec: "ontic.ontology.scn.artifacts_found_after_turn"
    test "each artifact a turn made becomes a node linked to the project, agent and conversation",
         %{seeded: s, dir: dir, vault: vault} do
      id = start!(s.pm)
      html = "/srv/poller/poller-timeline.html"
      note = Path.join(vault, "field-notes/bw-9k1.md")

      say!(id, "m-1", """
      !tool Write #{html}
      !tool_done
      !tool Write #{note}
      !tool_done
      !tool mcp__exoterm-artifacts__artifact_publish #{Path.join(dir, "report.html")}
      !tool_done Published https://exoterm.example/a/7
      !tool Write #{Path.join(dir, "notes.txt")}
      !tool_done
      !reply done
      """)

      await_event(id, {:turn_done, _})
      %{artifacts: artifacts} = report!(id)

      assert Enum.map(artifacts, & &1.name) == [
               "poller-timeline.html",
               "bw-9k1.md",
               "report.html"
             ]

      assert Enum.at(artifacts, 2).url == "https://exoterm.example/a/7"

      session = Repo.get!(Session, id)
      triage = s.triage

      for artifact <- artifacts do
        node = Repo.get!(Node, artifact.id)
        assert node.kind_key == "artifact"
        assert node.project_id == triage.id
        links = links(node.id)

        assert {"belongs_to", "project", triage.node_id} in links
        assert [{"made_by", "agent", agent_node}] = for({"made_by", _, _} = l <- links, do: l)
        assert Repo.get!(Node, agent_node).name == s.pm.name

        assert [{"made_in", "conversation", conversation}] =
                 for({"made_in", _, _} = l <- links, do: l)

        assert Repo.get!(Node, conversation).props["session_id"] == session.id
      end
    end

    @tag spec: "ontic.ontology.req.artifacts_linked_at_turn_end"
    test "a work login in a personal project keeps what it made, once", %{seeded: s} do
      {:ok, project} =
        Ontic.Projects.create(:owner, %{
          name: "Quillfeather",
          slug: "quillfeather-#{System.unique_integer([:positive])}",
          domain: :personal
        })

      session = Repo.get!(Session, start!(s.pm))
      session = %{session | project_id: project.id, domain: :work}
      path = "/srv/garden/garden-plan.html"

      events = [
        {:tool_started, %{call_id: "c-1", name: "Write", kind: :edit, title: path, input: %{}}},
        {:tool_updated, %{call_id: "c-1", status: :completed, summary: ""}}
      ]

      calls = %{"c-1" => %{input: %{"file_path" => path, "content" => "x"}, output: ""}}
      assert %{artifacts: [%{id: id}]} = Turns.check(session, 1, events, calls)
      assert %Node{domain: :personal, project_id: project_id} = Repo.get!(Node, id)
      assert project_id == project.id
      assert {"belongs_to", "project", project.node_id} in links(id)
      assert %{artifacts: [%{id: ^id}]} = Turns.check(session, 2, events, calls)
    end

    @tag spec: "ontic.ontology.req.put_away_stays_away"
    test "a link that was put away stays away when a turn makes the artifact again",
         %{seeded: s} do
      {:ok, project} =
        Ontic.Projects.create(:owner, %{
          name: "Away",
          slug: "away-#{System.unique_integer([:positive])}",
          domain: :work
        })

      path = "/srv/poller/poller-timeline.html"

      {:ok, node} =
        Ontic.Ontology.create_node(:owner, %{
          kind: :artifact,
          name: "Poller timeline #{System.unique_integer([:positive])}",
          project_id: s.triage.id,
          props: %{"path" => path}
        })

      {:ok, %{fact: fact}} =
        Ontic.Ontology.assert({:backfill, Ecto.UUID.generate()}, %{
          subject_id: node.id,
          predicate: "belongs_to",
          object_id: s.triage.node_id,
          project_id: project.id
        })

      {:ok, %{total: 1}} =
        Ontic.Ontology.put_away(:owner, project, subjects: ["artifact"], apply: true)

      id = start!(s.pm)
      say!(id, "m-1", "!tool Write #{path}\n!tool_done\n!reply done")
      await_event(id, {:turn_done, _})

      node_id = node.id
      assert %{artifacts: [%{id: ^node_id}]} = report!(id)
      assert %Fact{end_reason: :put_away} = Repo.reload!(fact)

      assert ~w(belongs_to made_by made_in) =
               node.id |> links() |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    end

    @tag spec: "ontic.ontology.req.artifacts_linked_at_turn_end"
    @tag spec: "ontic.ontology.scn.exoterm_publish_linked"
    test "an Exoterm publish, known only by the JSON it answers, becomes one artifact linked to the agent and project",
         %{seeded: s, dir: dir} do
      id = start!(s.pm)
      artifact = "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d"
      tool = "mcp__exoterm-artifacts__artifact_publish"
      input = %{"title" => "Poller report", "type" => "html", "content" => "<h1>Poller</h1>"}

      # Exoterm's answer: the artifact as JSON, its URL relative to Exoterm.
      output =
        Jason.encode!(%{
          id: artifact,
          url: "/artifacts/#{artifact}",
          title: "Poller report",
          version: 1,
          current_version: 1,
          description: nil,
          sharing: "private",
          team_id: nil
        })

      # The call as Claude's module hands it to the session.
      fixture = Path.join(dir, "exoterm-publish.jsonl")

      File.write!(fixture, [
        Jason.encode!(%{
          event: "tool_started",
          call_id: "toolu_x1",
          name: tool,
          summary: Ontic.Harness.Claude.summary(tool, input),
          input: input
        }),
        "\n",
        Jason.encode!(%{
          event: "tool_updated",
          call_id: "toolu_x1",
          status: "completed",
          output: output
        }),
        "\n"
      ])

      say!(id, "m-1", "!replay #{fixture}\n!reply published")
      await_event(id, {:turn_done, _})

      url = "https://exoterm.dev/artifacts/#{artifact}"

      assert %{artifacts: [%{id: node_id, name: "Poller report", url: ^url, path: nil}]} =
               report!(id)

      node = Repo.get!(Node, node_id)
      assert node.project_id == s.triage.id

      assert %{
               "url" => ^url,
               "provider" => "exoterm",
               "content_type" => "html",
               "external_id" => ^artifact,
               "title" => "Poller report",
               "version" => 1,
               "session_id" => ^id,
               "turn_seq" => 1,
               "last_published_at" => _
             } = node.props

      links = links(node_id)
      assert {"belongs_to", "project", s.triage.node_id} in links
      assert [{"made_by", "agent", agent_node}] = for({"made_by", _, _} = l <- links, do: l)
      assert Repo.get!(Node, agent_node).name == s.pm.name
    end

    @tag spec: "ontic.ontology.req.artifacts_linked_at_turn_end"
    @tag spec: "ontic.ontology.scn.rewritten_artifact_one_node"
    test "a file written again and linked by the agent keeps one node", %{seeded: s} do
      id = start!(s.pm)
      html = "/srv/poller/poller-timeline.html"

      say!(id, "m-1", "!tool Write #{html}\n!tool_done\n!reply drew it")
      await_event(id, {:turn_done, _})
      %{artifacts: [%{id: node_id}]} = report!(id)

      say!(id, "m-2", "!tool Write #{html}\n!tool_done\n!reply redrew it")
      await_event(id, {:turn_done, _})
      %{artifacts: [%{id: ^node_id}]} = report!(id)

      ctx = Ontic.ToolsHelpers.ctx(Repo.get!(Session, id))

      assert {:ok, %{artifact: %{id: ^node_id}}} =
               Tools.call(ctx, "ontology.link_artifact", %{
                 "name" => "Poller timeline",
                 "path" => html,
                 "subject_id" => s.triage.node_id
               })

      assert Repo.aggregate(from(n in Node, where: n.kind_key == "artifact"), :count) == 1
    end

    # A completed call as the session hands it to the turn check.
    defp call!(session, seq, name, input, output, answer \\ "") do
      id = "call-#{seq}-#{System.unique_integer([:positive])}"

      events = [
        {:tool_started, %{call_id: id, name: name, kind: :mcp}},
        {:tool_updated, %{call_id: id, status: :completed, summary: ""}},
        {:text_delta, %{message_id: "a-#{seq}", text: answer}}
      ]

      output = if is_binary(output), do: output, else: Jason.encode!(output)

      %{artifacts: artifacts} =
        Turns.check(session, seq, events, %{id => %{input: input, output: output}})

      artifacts
    end

    @tag spec: "ontic.artifacts.linked_facts"
    @tag spec: "ontic.artifacts.scenario.published_again"
    test "a page published, updated and written again keeps one node with its newest facts", %{
      seeded: s
    } do
      session = Repo.get!(Session, start!(s.pm))
      uuid = Ecto.UUID.generate()
      file = "/x/#{uuid}/report.html"
      page = %{id: uuid, url: "/artifacts/#{uuid}", title: "Poller report", version: 1}
      publish = "mcp__exoterm_artifacts__artifact_publish"
      update = "mcp__exoterm-artifacts__artifact_update"

      [%{id: node_id}] = call!(session, 1, "Write", %{"file_path" => file}, "")
      input = %{"file_path" => file, "type" => "html", "title" => "Poller report"}
      [%{id: ^node_id}] = call!(session, 2, publish, input, page)

      again = %{page | title: "Poller report, week 2", version: 2}
      [%{id: ^node_id}] = call!(session, 3, update, %{"id" => uuid, "type" => "html"}, again)
      [%{id: ^node_id}] = call!(session, 4, "Write", %{"file_path" => file}, "")

      url = "https://exoterm.dev/artifacts/#{uuid}"
      sid = session.id

      assert %{
               "provider" => "exoterm",
               "path" => ^file,
               "url" => ^url,
               "title" => "Poller report, week 2",
               "version" => 2,
               "session_id" => ^sid,
               "turn_seq" => 3
             } = Repo.get!(Node, node_id).props
    end

    @tag spec: "ontic.artifacts.linked_facts"
    test "a turn that only changes a part of an artifact's file makes it again", %{
      seeded: s,
      dir: dir
    } do
      session = Repo.get!(Session, start!(s.pm))
      note = Path.join(dir, "note.md")
      File.write!(note, "Two rows")

      props = %{
        "path" => note,
        "provider" => "field_note",
        "content_type" => "markdown",
        "title" => "Berths",
        "summary" => "Six rows",
        "session_id" => Ecto.UUID.generate(),
        "last_published_at" => "2026-12-02T10:00:00.000000Z"
      }

      {:ok, %{id: id}} =
        Ontic.Ontology.create_node({:system, :test}, %{
          kind: "artifact",
          name: "Berths",
          domain: session.domain,
          props: props
        })

      edit = %{"file_path" => note, "old_string" => "Six", "new_string" => "Two"}
      assert [%{id: ^id}] = call!(session, 1, "Edit", edit, "")
      sid = session.id

      assert %{
               "title" => "Berths",
               "provider" => "field_note",
               "summary" => "Two rows",
               "session_id" => ^sid,
               "turn_seq" => 1,
               "updated" => true,
               "last_published_at" => at
             } = Repo.get!(Node, id).props

      assert at > props["last_published_at"]

      patch = %{"changes" => [%{"path" => note, "kind" => %{"type" => "update"}, "diff" => ""}]}
      assert [%{id: ^id}] = call!(session, 2, "apply_patch", patch, "")

      # An edit of any other file still makes none.
      other = Path.join(dir, "other.md")
      File.write!(other, "Plain")
      assert [] = call!(session, 3, "Edit", %{"file_path" => other}, "")
      assert [] = call!(session, 4, "Read", %{"file_path" => note}, "")
    end

    @tag spec: "ontic.artifacts.scratch"
    @tag spec: "ontic.artifacts.scenario.test_copies"
    test "a page's test copies link nothing until the answer links to one", %{seeded: s, dir: dir} do
      session = Repo.get!(Session, start!(s.pm))
      copy = Path.join(dir, "dark.html")
      File.write!(copy, "<p>Dark</p>")
      write = &call!(session, &1, "Write", %{"file_path" => &2}, "", &3)

      assert [%{name: "report.html"}] = write.(1, "/srv/plans/report.html", "")
      assert [] = write.(2, copy, "I looked at `#{copy}` too.")
      assert [] = write.(3, copy, "[Gone](/tmp/#{Ecto.UUID.generate()}.html)")

      # Linked by a turn that did not write it, and written again by one that does not link it.
      assert [%{id: id, path: ^copy}] =
               write.(4, "/tmp/other.html", "See [the dark page](#{copy}).")

      assert [%{id: ^id}] = write.(5, copy, "Fixed.")
      assert %{"linked" => true, "turn_seq" => 5} = Repo.get!(Node, id).props
    end

    @tag spec: "ontic.artifacts.linked_facts"
    @tag spec: "ontic.artifacts.scratch"
    test "a work login in a personal project finds the pages it made there before", %{
      seeded: s,
      dir: dir
    } do
      {:ok, project} =
        Ontic.Projects.create(:owner, %{
          name: "Garden",
          slug: "garden-#{System.unique_integer([:positive])}",
          domain: :personal
        })

      session = Repo.get!(Session, start!(s.pm))
      session = %{session | project_id: project.id, domain: :work}
      uuid = Ecto.UUID.generate()
      write = &call!(session, &1, "Write", %{"file_path" => &2}, "", &3)

      # A relative publish joins the file, from a folder the shell moved to.
      [%{id: id}] = write.(1, "/srv/#{uuid}/plans/beds.html", "")
      publish = %{"command" => "exoterm artifacts publish beds.html"}
      url = "https://exoterm.dev/artifacts/#{uuid}"
      assert [%{id: ^id, url: ^url}] = call!(session, 2, "Bash", publish, url)

      # And a scratch page it linked before stays one.
      page = Path.join(dir, "beds.html")
      File.write!(page, "<p>Beds</p>")
      assert [%{id: linked}] = write.(3, page, "[Beds](#{page})")
      assert [%{id: ^linked}] = write.(4, page, "Done.")
      assert %Node{domain: :personal} = Repo.get!(Node, linked)
    end

    @tag spec: "ontic.artifacts.linked_facts"
    test "a page published from a folder the shell moved to joins the file this session wrote", %{
      seeded: s
    } do
      session = Repo.get!(Session, start!(s.pm))
      uuid = Ecto.UUID.generate()
      file = "/srv/#{uuid}/plans/report.html"
      publish = %{"command" => "exoterm artifacts publish report.html --title Speed"}
      url = "https://exoterm.dev/artifacts/#{uuid}"

      [%{id: id}] = call!(session, 1, "Write", %{"file_path" => file}, "")
      assert [%{id: ^id, path: ^file, url: ^url}] = call!(session, 2, "Bash", publish, url)

      # With two such files, or none, it stands without one.
      call!(session, 3, "Write", %{"file_path" => "/srv/#{uuid}/old/report.html"}, "")
      other = "https://exoterm.dev/artifacts/#{Ecto.UUID.generate()}"
      assert [%{path: nil, url: ^other}] = call!(session, 4, "Bash", publish, other)
      refute is_map_key(Repo.get!(Node, id).props, "typed")
    end
  end
end
