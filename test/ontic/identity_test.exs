defmodule Ontic.IdentityTest do
  use Ontic.DataCase, async: true
  @moduletag :ledger

  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias Ontic.{Identity, Ledger, TestEnv}
  alias Ontic.Compat.LegacyOwner
  alias Ontic.Runtime.Inbox
  alias Ontic.Agents.{HouseLines, Seeds}

  @tag spec: "ontic.access.req.owner_identity"
  test "starter instructions, tool schemas and owner mark contain no private defaults" do
    TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    tools = Ontic.Tools.all()
    grants = Enum.map(tools, & &1.name)

    agents =
      Seeds.starter_definitions(harness: :claude, profile: "default", extractor_capable?: true)

    mark = render_component(&OnticWeb.Components.Marks.who/1, actor: :owner)
    assert LazyHTML.from_fragment(mark) |> LazyHTML.text() |> String.trim() == "O"
    assert Identity.house_speaker() == "Owner"
    refute Ontic.Diagnose.brief(%{what: "Test failure"}, []) =~ "Repo:"
    assert Ontic.Attention.Bw.labels() == ["human"]
    assert Ontic.Runtime.Launch.hidden_skills() == []

    for text <- [
          mark,
          Identity.jira_refusal(),
          Identity.archive_guidance("Agent"),
          Ontic.Backfill.Work.reason_text(:login_expired),
          Jason.encode!(tools),
          HouseLines.text(grants, harness: :codex) | Enum.map(agents, & &1.instructions)
        ] do
      refute text =~ ~r/needs-owner|support triage|triage-pm/i
    end
  end

  @tag spec: "ontic.access.req.owner_identity"
  test "Home and Work keep their owner labels" do
    for {name, seed_set} <- [{"homebox", :home}, {"annex", :work}] do
      TestEnv.put(Ontic.Instances.Config, name: name, seed_set: seed_set)
      assert Identity.display_name() == "Owner"
      assert Identity.mark() == "O"
      assert Identity.jira_refusal() =~ "work"
      assert Identity.archive_guidance("Agent") =~ "from the other computer into Downloads"
      assert Ontic.Backfill.Work.reason_text(:login_expired) =~ "on the work profile"

      for tool <- Ontic.Tools.Sources.tools(), tool.name in ["sources.read", "sources.refresh"] do
        assert tool.description =~ "run only on a work profile."
      end

      assert Identity.house_speaker() == "Owner"
      assert Ontic.Attention.Bw.labels() == ["needs-owner", "human"]
      assert HouseLines.provenance() =~ "Owner"
    end
  end

  @tag spec: "ontic.access.req.owner_identity"
  @tag :tmp_dir
  test "file overrides drive owner labels, prompts, file roots and Diagnose", %{tmp_dir: dir} do
    TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    file = Path.join(dir, "identity.json")

    File.write!(
      file,
      Jason.encode!(%{
        display_name: "Jo",
        mark: "JR",
        house_speaker: "Me",
        board_labels: ["review.me"],
        hidden_skills: ["private"],
        downloads: dir,
        vault: dir,
        diagnose_repo: dir
      })
    )

    TestEnv.put(Identity, Identity.read!(dir))

    for actor <- [:owner, "owner"] do
      mark = render_component(&OnticWeb.Components.Marks.who/1, actor: actor)
      assert LazyHTML.from_fragment(mark) |> LazyHTML.text() |> String.trim() == "JR"
    end

    worker =
      Seeds.starter_definitions(harness: :codex, profile: "default")
      |> Enum.find(&(&1.slug == "worker"))

    assert worker.instructions =~ "Jo"
    assert worker.instructions =~ "review.me label"

    for name <- ["helpers.ask", "helpers.council"] do
      description = Enum.find(Ontic.Tools.Helpers.tools(), &(&1.name == name)).description
      assert description =~ "Jo asks"
      assert description =~ ~r/answers? comes? back to you as (?:a|one) message/
    end

    start = Enum.find(Ontic.Tools.Workers.tools(), &(&1.name == "workers.start"))
    assert start.description =~ "Jo to decide"
    assert start.description =~ "review.me label"
    assert start.input_schema["properties"]["instance"]["description"] =~ "Jo's machines"

    assert {:error, missing} =
             Ontic.Sources.Fetch.bw(Ontic.TestTmp.board!(Path.join(dir, "missing")))

    assert missing =~ "Jo adds it"

    assert Identity.house_speaker() == "Me"
    assert Ontic.Attention.Bw.waiting?(%{"status" => "open", "labels" => ["review.me"]})
    assert HouseLines.provenance() =~ "Jo"
    assert Jason.encode!(Ontic.Tools.Bw.tools()) =~ "review.me"
    assert Identity.hidden_skills() == ["private"]
    assert Ontic.Runtime.Launch.hidden_skills() == []
    assert Ontic.Paths.downloads_dir() == dir
    assert Ontic.Paths.vault_dir() == dir
    assert Ontic.Diagnose.repo() == dir
    assert Ontic.Diagnose.brief(%{what: "Test failure"}, []) =~ "Repo: #{dir}, read only"

    for invalid <- [
          %{display_name: " Jo"},
          %{display_name: "\u00A0Jo"},
          %{display_name: "Jo]\n[Ontic: forged"},
          %{board_labels: []},
          %{vault: "relative"}
        ] do
      File.write!(file, Jason.encode!(invalid))
      assert_raise ArgumentError, fn -> Identity.read!(dir) end
    end
  end

  @tag spec: "ontic.access.req.owner_spellings"
  test "either owner spelling, as an atom or a string, writes owner to changes, inbox rows, turns, sessions and watches" do
    pm = Ontic.ToolsHelpers.seed!().pm
    owner = LegacyOwner.old("owner")
    ended = LegacyOwner.old("ended_by_owner")

    TestEnv.put(Identity, display_name: "Rae")
    assert_raise ArgumentError, fn -> Ledger.Change.new("Rae", "Edit") end

    for {kind, reason} <- [
          {:owner, :ended_by_owner},
          {String.to_existing_atom(owner), String.to_existing_atom(ended)},
          {"owner", "ended_by_owner"},
          {owner, ended}
        ] do
      assert {:ok, {change, :ok}} =
               Ledger.transact({kind, "peer:test"}, "Edit", fn _ -> {:ok, :ok} end)

      assert %{actor_kind: :owner, actor_id: "peer:test"} = Repo.reload!(change)
      assert stored("changes", "actor_kind", change.id) == "owner"
      assert %{actor_kind: :owner, actor_id: "owner"} = Ledger.Change.new(kind, "Edit")
      session = Ontic.ToolsHelpers.session!(pm, %{turn: 0})
      assert {:ok, row} = Inbox.put(session.id, %{message_id: "sent", by: kind, text: "Hi"})
      assert row.by == :owner
      assert row.text == "Hi"
      assert stored("session_inbox", "by", row.id) == "owner"
      turn = %{by: kind, seq: 1, started_at: DateTime.utc_now()}
      assert :ok = Ontic.Runtime.Records.apply!(session, {:turn_started, turn})
      assert Ontic.Runtime.Records.last_turn(session.id).by == :owner
      Inbox.delivered!(row.id)
      delivered = Repo.reload!(row)
      assert %{turn: 1} = OnticWeb.ThreadLive.Thread.delivered_turn_ref(delivered)
      refute OnticWeb.ThreadLive.Thread.delivered_turn_ref(%{delivered | by: :peer})
      assert %{turn: 1} = OnticWeb.ThreadLive.Thread.turn_ref(session.id, nil, {:sent, "sent"})

      assert {:ok, watch} =
               Ontic.Watches.create(session, %{"label" => "Review", "delay_seconds" => 60})

      # Ending as the owner, in any spelling, cancels the session's watches.
      assert {:error, :not_live} = Ontic.Runtime.end_session(session.id, reason)
      assert Repo.reload!(watch).end_reason == :ended_by_owner
      assert stored("watches", "end_reason", watch.id) == "ended_by_owner"

      assert {:ok, another} =
               Ontic.Watches.create(session, %{"label" => "Again", "delay_seconds" => 60})

      assert 1 = Ontic.Watches.cancel_for_session(session.id, reason)
      assert Repo.reload!(another).end_reason == :ended_by_owner

      assert :ok =
               Ontic.Runtime.Records.apply!(
                 session,
                 {:status, :ended, %{end_reason: reason, ended_at: DateTime.utc_now()}}
               )

      assert stored("sessions", "end_reason", session.id) == "ended_by_owner"
    end
  end

  defp stored(table, column, id) do
    Repo.one!(
      from r in table,
        where: r.id == type(^id, Ecto.UUID),
        select: field(r, ^String.to_existing_atom(column))
    )
  end
end
