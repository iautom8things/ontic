Code.require_file("../backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.SourcesTest do
  # The source list a PM proposes and only the owner approves, and the two
  # on-demand source tools, against a fake mcpd client.
  use OnticWeb.ConnCase, async: true

  @moduletag :backfill
  use Oban.Testing, repo: Ontic.Repo

  import Ecto.Query
  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers

  alias Ontic.{Pending, Projects, Repo, Sources, Tools, Uploads}
  alias Ontic.Sources.{Fetch, List}
  alias Ontic.Backfill.Chunk
  alias Ontic.BackfillHelper.FakeMcpd
  alias Ontic.Ontology.Source
  alias Ontic.Pending.Item
  alias Ontic.Projects.Project
  alias Ontic.ScratchMcpd

  setup :clean_secrets

  setup do
    seeded = fresh_project!()
    room!()
    put_env(Ontic.Backfill, extractor: Ontic.BackfillHelper.FakeExtractor)
    put_env(Ontic.Mcpd.Client, impl: FakeMcpd)
    pm = session!(seeded.pm, %{profile: "work"})
    %{seeded: seeded, triage: seeded.triage, pm: ctx(pm)}
  end

  @five [
    %{
      "kind" => "slack",
      "name" => "#triage",
      "id" => "C07TRIAGE",
      "reason" => "Named in 31 turns"
    },
    %{
      "kind" => "slack",
      "name" => "#triage-eng",
      "id" => "C07TRIENG",
      "reason" => "Where the poller is discussed"
    },
    %{
      "kind" => "jira",
      "name" => "project = TRI AND updated >= -60d",
      "reason" => "The triage tickets"
    },
    %{
      "kind" => "bw",
      "name" => "/Users/example/dev/home/triage/.bw",
      "reason" => "The triage board"
    },
    %{
      "kind" => "artifacts",
      "name" => "/Users/example/vault/triage",
      "reason" => "The field notes"
    }
  ]

  @tag spec: "ontic.backfill.source_list_approved_by_owner"
  @tag spec: "ontic.backfill.scn.propose_list_item"
  @tag spec: "ontic.backfill.scn.only_owner_approves"
  @tag spec: "ontic.backfill.start_requires_questions_and_sources"
  test "proposing writes one handover_step item; only the owner approves it and the run reads that list",
       %{pm: pm, triage: triage} do
    two = Enum.take(@five, 2)
    assert {:ok, proposed} = Tools.call(pm, "sources.propose_list", %{"sources" => two})

    assert [%Item{kind: :handover_step, status: :open} = item] =
             Repo.all(
               from i in Item,
                 where:
                   i.kind == :handover_step and i.project_id == ^triage.id and
                     fragment("?->>'step'", i.refs) == "sources"
             )

    assert item.id == proposed.item
    assert item.refs["step"] == "sources"
    for source <- two, do: assert(item.summary =~ List.line(source))
    assert Sources.proposed_list(triage).sources == two

    assert {:error, :owner_only} = Sources.approve_list(pm.actor, proposed.item)
    assert Sources.approved_list(triage) == nil
    assert Pending.get(proposed.item).status == :open

    assert {:ok, list} = Sources.approve_list(:owner, proposed.item)
    assert list.status == :approved
    assert Pending.get(proposed.item).status == :settled

    archive!(triage, [record(1, "turn 1")])
    questions!(triage)
    run = started_run!(triage)

    slack =
      Repo.all(
        from c in Chunk, where: c.run_id == ^run.id and c.source == :slack, select: c.target
      )

    assert Enum.sort(slack) == ["C07TRIAGE", "C07TRIENG"]

    jobs = all_enqueued(worker: Ontic.Jobs.Backfill.SlackChannel)
    assert length(jobs) == 2

    refute Repo.exists?(
             from c in Chunk, where: c.run_id == ^run.id and c.source in [:jira, :bw, :artifacts]
           )
  end

  @tag spec: "ontic.backfill.sources_read_live"
  @tag spec: "ontic.backfill.scn.read_writes_nothing"
  test "sources.read returns a Slack thread's text live and writes nothing", %{pm: pm} do
    put_env(FakeMcpd,
      test: self(),
      answer: fn _tool, _args ->
        {:ok, FakeMcpd.slack([{"U01", "1795883400.000400", "the poller moved READ-LIVE-4410"}])}
      end
    )

    before = rows()
    changes = Repo.aggregate(Ontic.Ledger.Change, :count)

    assert {:ok, read} =
             Tools.call(pm, "sources.read", %{
               "kind" => "slack",
               "channel" => "C07TRIAGE",
               "thread_ts" => "1795883400.000400"
             })

    assert read.text =~ "READ-LIVE-4410"
    assert_received {:mcpd_call, "slack_conversations_replies", _}
    assert rows() == before
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == changes
  end

  # Row counts of every table in the public schema.
  defp rows do
    %{rows: tables} =
      Repo.query!(
        "SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename"
      )

    for [table] <- tables, into: %{} do
      %{rows: [[n]]} = Repo.query!(~s|SELECT count(*) FROM "#{table}"|)
      {table, n}
    end
  end

  @tag spec: "ontic.backfill.sources_read_live"
  @tag spec: "ontic.domains.req.scoped_reads"
  test "a work session reads no personal project's source, upload or artifact location",
       %{pm: pm} do
    {:ok, env} =
      Projects.create(:owner, %{name: "Agent environment", slug: "agent-env", domain: :personal})

    tmp = Path.join(Ontic.TestTmp.dir!("upload"), "standup.txt")
    File.write!(tmp, "PERSONAL-CANARY standup")
    {:ok, %{upload: upload, source: source}} = Uploads.store(:owner, env, tmp, "standup.txt")
    notes = notes!()
    File.write!(Path.join(notes, "env.md"), "PERSONAL-CANARY notes")
    approved_sources!(env, [%{"kind" => "artifacts", "name" => notes, "reason" => "Notes"}])

    reads = [
      %{"source" => source.id},
      %{"kind" => "upload", "upload" => upload.id},
      %{"kind" => "artifacts", "path" => Path.join(notes, "env.md")}
    ]

    for args <- reads do
      assert {:error, why} = Tools.call(pm, "sources.read", args)
      refute why =~ "PERSONAL-CANARY"
    end

    for args <- reads do
      assert {:ok, %{text: text}} = Sources.read(args, scope: {:agent, :personal})
      assert text =~ "PERSONAL-CANARY"
    end
  end

  @tag spec: "ontic.backfill.sources_read_live"
  test "a long upload reads as its start, cut between characters", %{triage: triage} do
    # Each é takes two code points, so 40,000 of them are longer than what is read.
    text = "x" <> String.duplicate("e\u0301", 100_000)

    {:ok, %{upload: upload}} =
      Uploads.store(:owner, triage, Ontic.TestTmp.file!(text), "allhands.txt")

    args = %{"kind" => "upload", "upload" => upload.id}
    assert {:ok, %{text: read, cut: true}} = Sources.read(args, scope: {:agent, :work})
    assert String.valid?(read)
    assert String.starts_with?(text, read)
    assert String.length(read) == 40_000

    # Family emoji: seven code points and 25 bytes each, one character.
    family = String.duplicate("👨‍👩‍👧‍👦", 10_000)

    {:ok, %{upload: upload}} =
      Uploads.store(:owner, triage, Ontic.TestTmp.file!(family), "family.txt")

    args = %{"kind" => "upload", "upload" => upload.id}
    assert {:ok, %{text: read, cut: true}} = Sources.read(args, scope: {:agent, :work})
    assert String.valid?(read)
    assert String.starts_with?(family, read)
  end

  @tag spec: "ontic.platform.unreadable_folder_shown"
  test "an artifact location Ontic is refused fails with the path and why, and an empty one says it holds no file",
       %{pm: pm, triage: triage} do
    locked = notes!()
    File.chmod!(locked, 0o000)
    on_exit(fn -> File.chmod(locked, 0o755) end)
    empty = Ontic.TestTmp.dir!("empty")

    assert {:error, why} = Fetch.artifacts(locked)

    assert why =~
             "Could not read #{locked}: permission denied. macOS may be keeping Ontic out of that folder"

    assert Fetch.artifacts(empty) == {:error, "No .md, .txt or .vtt file at #{empty}."}

    approved_sources!(triage, [%{"kind" => "artifacts", "name" => locked, "reason" => "Notes"}])

    assert {:ok, %{added: [], failed: [%{source: ^locked, reason: ^why}]}} =
             Tools.call(pm, "sources.refresh", %{})
  end

  @tag spec: "ontic.tools.jira_fetch_reuses_mcp_session"
  test "a five-issue Jira filter opens one MCP session" do
    put_env(Ontic.Mcpd.Client, impl: Ontic.Mcpd.HTTP)
    put_env(Ontic.Mcpd, ScratchMcpd.stub!())
    test = self()

    search =
      Enum.map_join(1..5, "\n", fn n ->
        "TRI-#{n} [open] task - poller (Owner, updated 2026-12-05T18:52:0#{n}Z)"
      end)

    Req.Test.stub(Ontic.Req, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/mcp/jira"
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      session = Plug.Conn.get_req_header(conn, "mcp-session-id")
      send(test, {:request, request["method"], session, request["id"]})

      case request do
        %{"method" => "initialize", "id" => id} ->
          conn
          |> Plug.Conn.put_resp_header("mcp-session-id", "jira-filter")
          |> Req.Test.json(%{"jsonrpc" => "2.0", "id" => id, "result" => %{}})

        %{"method" => "notifications/initialized"} ->
          Plug.Conn.send_resp(conn, 202, "")

        %{"method" => "tools/call", "id" => id, "params" => params} ->
          body =
            case params do
              %{"name" => "jira_search"} -> search
              %{"name" => "jira_get_issue", "arguments" => %{"issue_key" => key}} -> key
            end

          Req.Test.json(conn, %{
            "jsonrpc" => "2.0",
            "id" => id,
            "result" => ScratchMcpd.result(body)
          })
      end
    end)

    assert {:ok, items} = Fetch.jira("project = TRI")
    assert Enum.map(items, &{&1.id, &1.text}) == Enum.map(1..5, &{"TRI-#{&1}", "TRI-#{&1}"})

    assert_received {:request, "initialize", [], _}
    assert_received {:request, "notifications/initialized", ["jira-filter"], nil}

    ids =
      for _ <- 1..6 do
        assert_received {:request, "tools/call", ["jira-filter"], id}
        id
      end

    assert Enum.uniq(ids) == ids
    refute_received {:request, _, _, _}
  end

  @tag spec: "ontic.backfill.refresh_on_ask_only"
  @tag spec: "ontic.backfill.scn.refresh_adds_new_only"
  test "sources.refresh adds what is newer than the mark, moves it, and a second call adds nothing",
       %{pm: pm, triage: triage} do
    approved_sources!(triage, [Enum.at(@five, 0)])
    key = Sources.mark_key(Enum.at(@five, 0))

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Set the #triage mark", fn _ ->
        {:ok, Sources.put_marks!(triage, %{key => "1795883400.000400"})}
      end)

    put_env(FakeMcpd,
      test: self(),
      answer: fn "slack_conversations_history", _ ->
        {:ok,
         FakeMcpd.slack([
           {"U02", "1796296500.000500", "the poller is back to 15 minutes"},
           {"U01", "1795883400.000400", "the poller moved"}
         ])}
      end
    )

    sources = fn -> Repo.aggregate(Source, :count) end
    before = sources.()

    assert {:ok, first} = Tools.call(pm, "sources.refresh", %{})

    assert [
             %{
               kind: :slack_message,
               locator: %{"channel" => "C07TRIAGE", "ts" => "1796296500.000500"}
             }
           ] = first.added

    assert first.message == "1 new source."
    assert sources.() == before + 1
    assert Sources.marks(triage)[key] == "1796296500.000500"
    assert Repo.get!(Project, triage.id).refresh_marks == %{}

    assert {:ok, second} = Tools.call(pm, "sources.refresh", %{})
    assert second.added == []
    assert second.message == "Nothing new since the last look."
    assert sources.() == before + 1
  end
end
