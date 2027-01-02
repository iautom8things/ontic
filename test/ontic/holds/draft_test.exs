defmodule Ontic.Holds.DraftTest do
  # outbox.draft and outbox.withdraw through the tool registry, the path a
  # session's /mcp call takes: the screen flags instead of refusing, the
  # draft is written in one change and answered at once, and a withdrawal
  # ends the draft and its card. mcpd is the goldens' stub.
  use Ontic.DataCase, async: true

  @moduletag :holds

  import Ontic.ToolsHelpers,
    only: [seed!: 0, session!: 2, ctx: 1, use_secrets: 1, unfinished_secrets: 0]

  alias Ontic.{Ledger, Pending, Repo, Tools}
  alias Ontic.Holds.{Draft, Hold, Sender}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology
  alias Ontic.ScratchMcpd

  defmodule FakeSecrets do
    @moduledoc false
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(text, _opts) do
      case :binary.match(text, "SCREEN-ME") do
        {start, length} ->
          prefix = binary_part(text, 0, start)
          {:found, [%{kind: "test-marker", start: String.length(prefix), length: length}]}

        :nomatch ->
          :clean
      end
    end
  end

  setup do
    use_secrets(impl: FakeSecrets)
    seeded = seed!()
    session = session!(seeded.pm, %{turn: 4})
    {:ok, seeded: seeded, session: session}
  end

  defp fact!(seeded, value) do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Zuri #{value}",
        project_id: seeded.triage.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: value,
        project_id: seeded.triage.id
      })

    {:ok, {_, fact}} =
      Ledger.transact(:owner, "Unreviewed for the test", fn _ ->
        {:ok, fact |> Ecto.Changeset.change(review: :unreviewed) |> Repo.update!()}
      end)

    fact
  end

  defp draft(session, attrs) do
    args =
      Map.merge(
        %{
          "kind" => "slack_reply",
          "to" => "C0CASETRIAGE",
          "thread_ts" => "1764838800.000100",
          "to_label" => "the #support-triage thread"
        },
        attrs
      )

    Tools.call(ctx(session), "outbox.draft", args)
  end

  defp items(hold),
    do: Repo.all(from i in Pending.Item, where: fragment("?->>'hold_id' = ?", i.refs, ^hold.id))

  describe "the screen" do
    @tag spec: "ontic.outbox.draft_screened_first"
    @tag spec: "ontic.outbox.scn.secret_in_body_flagged"
    @tag spec: "ontic.visibility.agent_text_screened"
    @tag spec: "ontic.visibility.scn.token_in_draft_flagged"
    test "a finding keeps the text, flags the field, and the answer names it without the text",
         %{session: session} do
      assert {:ok, answer} = draft(session, %{"body" => "Zuri, the key is SCREEN-ME"})
      assert answer.answer =~ ~r/^Drafted as h-\d+\. It waits for Owner's sign-off\.$/
      assert [note] = answer.notes
      assert note =~ "Possible secret in body"
      refute inspect(answer) =~ "SCREEN-ME"

      hold = Repo.get_by!(Hold, ref: answer.hold)
      assert hold.payload["body"] == "Zuri, the key is SCREEN-ME"

      assert hold.payload["screen"] == %{
               "flagged" => [%{"field" => "body", "rule" => "test-marker"}]
             }

      assert Draft.notices(hold) == [
               "Possible secret in the message. Read it before you approve."
             ]

      assert [%{kind: :hold, status: :open, offers: ["approve", "deny"]}] = items(hold)

      assert hold |> Draft.meta() |> Map.keys() |> Enum.sort() ==
               ~w(agent facts hold item_url unconfirmed)
    end

    @tag spec: "ontic.outbox.draft_screened_first"
    @tag spec: "ontic.outbox.withdraw_ends_draft"
    @tag spec: "ontic.visibility.agent_text_screened"
    @tag :capture_log
    test "a scan cut short twice still saves the draft as unscreened, and its withdrawal goes through",
         %{session: session} do
      unfinished_secrets()

      assert {:ok, %{hold: ref, notes: [note]}} =
               draft(session, %{"body" => "Zuri, the poller is back."})

      assert note =~ "not screened"
      hold = Repo.get_by!(Hold, ref: ref)
      assert hold.payload["screen"] == %{"unscreened" => true}
      assert Draft.notices(hold) == ["Not screened for secrets."]

      assert {:ok, %{answer: "Withdrew " <> _}} =
               Tools.call(ctx(session), "outbox.withdraw", %{"hold" => ref})

      assert Repo.get!(Hold, hold.id).status == :withdrawn
    end
  end

  @tag spec: "ontic.outbox.draft_answers_at_once"
  @tag spec: "ontic.outbox.scn.draft_returns_before_card"
  test "the draft is written in one change by the session's turn and answered while mcpd waits",
       %{seeded: seeded, session: session} do
    client = ScratchMcpd.stub!()
    [f1, f2] = [fact!(seeded, "ships Thursday"), fact!(seeded, "poller fixed")]

    assert {:ok, %{answer: answer, hold: ref}} =
             draft(session, %{
               "body" => "Zuri, the poller fix ships Thursday.",
               "cites" => [f1.ref, f2.ref]
             })

    assert answer == "Drafted as #{ref}. It waits for Owner's sign-off."
    hold = Repo.get_by!(Hold, ref: ref)

    assert %Hold{kind: :draft, status: :pending, card_state: :none, tool: "slack_post_message"} =
             hold

    assert hold.cites == [f1.id, f2.id]
    assert hold.project_id == seeded.triage.id
    assert [item] = items(hold)

    [change_id] =
      Repo.all(
        from r in "change_rows",
          where: r.table_name == "holds" and r.row_id == ^hold.id,
          select: type(r.change_id, :binary_id)
      )

    change = Repo.get!(Change, change_id)
    assert {change.actor_kind, change.session_id, change.turn_seq} == {:agent, session.id, 4}

    assert Repo.exists?(
             from r in "change_rows",
               where:
                 r.change_id == type(^change_id, :binary_id) and r.table_name == "pending_items" and
                   r.row_id == ^item.id
           )

    assert {:ok, [_]} =
             Sender.run(DateTime.utc_now(), client: client, ready?: true, draining?: false)

    assert_receive {:mcpd, :waiting, call_pid, %{name: "slack_post_message"}}
    assert Repo.get!(Hold, hold.id).card_state == :live
    done = Process.monitor(call_pid)
    send(call_pid, {:release, ScratchMcpd.result("Rejected by user. Action was NOT executed.")})
    assert_receive {:DOWN, ^done, :process, ^call_pid, _reason}
  end

  @tag spec: "ontic.outbox.withdraw_ends_draft"
  @tag spec: "ontic.outbox.scn.withdraw_after_sent"
  @tag spec: "ontic.runtime.floor.decision_via_inbox"
  test "withdrawing a sent draft changes nothing, and sent/failed/denied outcomes notify the drafting session",
       %{session: session} do
    {:ok, %{hold: sent_ref}} = draft(session, %{"body" => "Zuri, the fix is out."})
    sent_hold = Repo.get_by!(Hold, ref: sent_ref)
    assert {:ok, _} = Draft.sent!(sent_hold, %{via: :ontic, at: ~U[2026-12-04 09:13:00Z]})

    changes = Repo.aggregate(Change, :count)

    assert {:ok, %{answer: answer, status: :sent}} =
             Tools.call(ctx(session), "outbox.withdraw", %{"hold" => sent_ref})

    assert answer == "#{sent_ref} was already sent, so withdrawing changed nothing."
    assert Repo.get_by!(Hold, ref: sent_ref).status == :sent
    assert Repo.aggregate(Change, :count) == changes

    {:ok, %{hold: failed_ref}} = draft(session, %{"body" => "Oops!"})
    assert {:ok, _} = Draft.failed!(Repo.get_by!(Hold, ref: failed_ref), "mcpd timed out.")

    {:ok, %{hold: denied_ref}} = draft(session, %{"body" => "Hold off."})

    assert {:ok, _} =
             Draft.denied!(Repo.get_by!(Hold, ref: denied_ref), :ontic, "Wait for the release")

    texts = Enum.map(Ontic.Runtime.Inbox.waiting(session.id), & &1.text)
    assert Enum.any?(texts, &(&1 =~ "#{sent_ref} sent."))
    assert Enum.any?(texts, &(&1 =~ "#{failed_ref} failed: mcpd timed out."))
    assert Enum.any?(texts, &(&1 =~ "#{denied_ref} denied: Wait for the release"))
  end

  @tag spec: "ontic.attention.signoff_lists_facts"
  test "a draft names the id it is sent to, whatever the agent calls it", %{session: session} do
    draft = fn label ->
      {:ok, %{hold: ref}} =
        Tools.call(ctx(session), "outbox.draft", %{
          "kind" => "slack_message",
          "to" => "C0123",
          "to_label" => label,
          "body" => "It ships Thursday."
        })

      Repo.get_by!(Hold, ref: ref)
    end

    assert %Hold{target: "#kites (C0123)"} = hold = draft.("#kites")
    assert Draft.target(hold) == "#kites (C0123)"
    assert Draft.recipient(hold) == "#kites (C0123)"

    # A draft from before the id was kept in its target.
    assert Draft.target(%{hold | target: "#kites"}) == "#kites (C0123)"

    # mcpd's name wins, for this id alone.
    card = %{"target" => "C0123", "target_label" => "#harbor"}
    assert Draft.recipient(hold, card) == "#harbor (C0123)"
    assert Draft.recipient(hold, %{card | "target" => "C9"}) == "#kites (C0123)"

    assert draft.(nil).target == "C0123"
    assert draft.("#kites\u202E\n\n").target == "#kites (C0123)"
    assert draft.(String.duplicate("k", 500)).target =~ ~r/\Ak{79}… \(C0123\)\z/

    # A flagged name stays out of titles, and the card still has the id.
    flagged = draft.("SCREEN-ME")
    assert Draft.target(flagged) == "Slack message"
    assert Draft.recipient(flagged) == "SCREEN-ME (C0123)"
  end

  @tag spec: "ontic.attention.signoff_lists_facts"
  test "a new Jira issue lists each field that its text leaves out", %{session: session} do
    {:ok, %{hold: ref}} =
      Tools.call(ctx(session), "outbox.draft", %{
        "kind" => "jira_create",
        "to" => "CRM",
        "summary" => "Fix the poller",
        "issue_type" => "Bug",
        "parent_key" => "CRM-1",
        "assignee" => "zuri",
        "labels" => ["cedar", "flake"],
        "components" => ["poller"],
        "fields" => %{"priority" => %{"name" => "High"}, "customfield_1" => "x"},
        "reason" => "Found in review"
      })

    hold = Repo.get_by!(Hold, ref: ref)

    assert Draft.sent_fields(hold) == [
             {"Parent", "CRM-1"},
             {"Assignee", "zuri"},
             {"Labels", "cedar, flake"},
             {"Components", "poller"},
             {"customfield_1", "x"},
             {"priority", ~s({"name":"High"})},
             {"Reason", "Found in review"}
           ]

    # Every argument of the call is in the card's text, its recipient or this list.
    {"jira", "jira_create_issue", arguments} = Draft.mcpd_call(hold)

    assert Enum.sort(Map.keys(arguments)) ==
             ~w(assignee components fields issue_type labels parent_key project_key reason summary)
  end

  @tag spec: "ontic.outbox.draft_screened_first"
  test "jira_create, jira_update, and jira_transition draft through outbox.draft, screen fields, and build mcpd calls",
       %{session: session} do
    assert {:ok, %{hold: create_ref}} =
             Tools.call(ctx(session), "outbox.draft", %{
               "kind" => "jira_create",
               "to" => "CRM",
               "summary" => "Fix flaky Cedar poller",
               "issue_type" => "Bug",
               "description" => "Observed in PR 834",
               "labels" => ["cedar", "flake"]
             })

    create_hold = Repo.get_by!(Hold, ref: create_ref)
    assert create_hold.tool == "jira_create_issue"
    assert create_hold.target == "CRM"

    assert {"jira", "jira_create_issue",
            %{
              "project_key" => "CRM",
              "summary" => "Fix flaky Cedar poller",
              "issue_type" => "Bug",
              "description" => "Observed in PR 834",
              "labels" => ["cedar", "flake"]
            }} = Draft.mcpd_call(create_hold)

    assert {:error, msg} =
             Tools.call(ctx(session), "outbox.draft", %{
               "kind" => "jira_update",
               "to" => "CRM-123"
             })

    assert msg =~ "At least one field to update is required for jira_update"

    assert {:ok, %{hold: update_ref, notes: [note]}} =
             Tools.call(ctx(session), "outbox.draft", %{
               "kind" => "jira_update",
               "to" => "CRM-123",
               "description" => "Leak SCREEN-ME here"
             })

    assert note =~ "Possible secret in"
    update_hold = Repo.get_by!(Hold, ref: update_ref)
    assert update_hold.tool == "jira_update_issue"
    assert [%{"rule" => "test-marker"}] = update_hold.payload["screen"]["flagged"]

    assert {"jira", "jira_update_issue",
            %{"issue_key" => "CRM-123", "description" => "Leak SCREEN-ME here"}} =
             Draft.mcpd_call(update_hold)

    assert {:ok, %{hold: tr_ref}} =
             Tools.call(ctx(session), "outbox.draft", %{
               "kind" => "jira_transition",
               "to" => "CRM-123",
               "transition" => "In Progress",
               "comment" => "Worker picked up ticket"
             })

    tr_hold = Repo.get_by!(Hold, ref: tr_ref)
    assert tr_hold.tool == "jira_transition_issue"

    assert {"jira", "jira_transition_issue",
            %{
              "issue_key" => "CRM-123",
              "transition" => "In Progress",
              "comment" => "Worker picked up ticket"
            }} = Draft.mcpd_call(tr_hold)
  end
end
