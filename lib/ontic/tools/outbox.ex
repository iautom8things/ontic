defmodule Ontic.Tools.Outbox do
  @moduledoc """
  The outbox family (ontic.outbox): `outbox.draft` and `outbox.withdraw`.

  A draft is a durable hold that waits for the owner's sign-off in Ontic, in
  mcpd's inbox or in their Slack DM; mcpd sends it once they approve. The call
  answers at once ("Drafted as h-31. It waits for the owner's sign-off.") and
  the turn goes on: the card goes to mcpd from `Ontic.Holds.Sender`, and their
  decision reaches the session as a message. A possible secret never
  refuses a draft: the answer names the field without its text, and the owner
  reads the warning on the sign-off object before they approve.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.Holds.{Draft, Sender}
  alias Ontic.Mcpd.Poller

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "outbox.draft",
        "Draft an outbound message or Jira write: a Slack reply or message, a Jira comment, or creating, updating, or transitioning a Jira issue. Ontic keeps it as a hold until #{Ontic.Identity.display_name()} signs off. Local drafts require approval in Ontic. For mcpd drafts, the inbox and Slack DM also accept approval. Ontic returns the hold's ref at once. Cite the facts the message rests on.",
        %{
          "kind" =>
            enum(
              Draft.kinds(),
              "slack_reply (into a thread), slack_message (a channel or DM), jira_comment, jira_create (create a Jira issue), jira_update (update a Jira issue), jira_transition (transition a Jira issue), or selftest (mcpd's echo, for checks)."
            ),
          "to" =>
            str(
              "The Slack channel or DM id (C..., D...), the Jira issue key (ABC-12) for jira_comment/jira_update/jira_transition, or the Jira project key (ABC) for jira_create."
            ),
          "thread_ts" => str("For slack_reply: the ts of the thread's parent message."),
          "to_label" =>
            str(
              "How #{Ontic.Identity.display_name()} reads the target: \"the #support-triage thread\", \"Alex Lee\", \"ABC-12\"."
            ),
          "body" =>
            str(
              "The message or comment exactly as it should go out (optional description/comment for jira_create, jira_update, and jira_transition)."
            ),
          "summary" => str("For jira_create (required) or jira_update: the Jira issue title."),
          "issue_type" =>
            str("For jira_create (required): the Jira issue type, e.g. Task, Bug, Story."),
          "description" =>
            str("For jira_create or jira_update: plain text/markdown issue description."),
          "transition" =>
            str(
              "For jira_transition (required): transition id or name from jira_list_transitions."
            ),
          "comment" => str("For jira_transition: optional comment posted after the transition."),
          "parent_key" => str("For jira_create: optional parent issue or epic key."),
          "assignee" =>
            str("For jira_create or jira_update: `me`, an email address, or a Jira accountId."),
          "labels" => strs("For jira_create or jira_update: Jira labels."),
          "components" => strs("For jira_create or jira_update: Jira component names."),
          "fields" => %{
            "type" => "object",
            "additionalProperties" => true,
            "description" =>
              "For jira_create or jira_update: extra Jira fields keyed by id or name (from jira_create_meta)."
          },
          "reason" => str("Optional short reason shown on the Jira approval card."),
          "cites" => strs("Refs of the facts the message rests on, as served to you (f-...).")
        },
        ["kind"]
      ),
      tool(
        "outbox.withdraw",
        "Withdraw one of your drafts that still waits for #{Ontic.Identity.display_name()}'s sign-off, so nothing is sent for it. A draft already sent or decided stays as it is, and the answer says so.",
        %{"hold" => str("The draft's ref, such as h-31.")},
        ["hold"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("outbox.draft", args, ctx) do
    case Draft.open(ctx, args) do
      {:ok,
       %{
         hold: hold,
         flagged: flagged,
         unscreened?: unscreened?,
         dropped_cites: dropped_cites,
         auto_approved?: auto_approved?
       }} ->
        notes = draft_notes(flagged, unscreened?, dropped_cites)

        if auto_approved? do
          dispatch_auto_draft(hold, notes)
        else
          Poller.kick()

          answer = %{
            answer:
              "Drafted as #{hold.ref}. It waits for #{Ontic.Identity.display_name()}'s sign-off.",
            hold: hold.ref
          }

          {:ok, maybe_notes(answer, notes)}
        end

      {:error, message} ->
        {:error, message}
    end
  end

  def call("outbox.withdraw", args, ctx) do
    case Draft.withdraw(ctx, optional(args, "hold")) do
      {:ok, hold} ->
        if card = Poller.card_for(hold.ref), do: Sender.end_cards([card])
        {:ok, %{answer: "Withdrew #{hold.ref}. Nothing will be sent for it.", hold: hold.ref}}

      {:already, hold} ->
        {:ok,
         %{
           answer: "#{hold.ref} was already #{hold.status}, so withdrawing changed nothing.",
           hold: hold.ref,
           status: hold.status
         }}

      {:error, message} ->
        {:error, message}
    end
  end

  defp dispatch_auto_draft(hold, notes) do
    case Sender.dispatch_auto(hold) do
      {:ok, sent} ->
        answer = %{
          answer: "Sent automatically as #{sent.ref} via autonomy.",
          hold: sent.ref,
          status: sent.status,
          auto_approved: true
        }

        {:ok, maybe_notes(answer, notes)}

      {:queued, queued} ->
        answer = %{
          answer: "Auto-approved as #{queued.ref} via autonomy; queued for delivery.",
          hold: queued.ref,
          status: queued.status,
          auto_approved: true
        }

        {:ok, maybe_notes(answer, notes)}

      {:error, message} ->
        {:error, message}
    end
  end

  defp draft_notes(flagged, unscreened?, dropped_cites) do
    Enum.map(
      flagged,
      &"Possible secret in #{&1}: #{Ontic.Identity.display_name()} reads that warning before they approve. The text stays as you wrote it."
    ) ++
      if(unscreened?,
        do: ["The secret screen gave no verdict, so the draft is marked not screened."],
        else: []
      ) ++
      if(dropped_cites != [],
        do: [
          "Dropped unresolved fact ref(s): #{Enum.join(dropped_cites, ", ")}."
        ],
        else: []
      )
  end

  defp maybe_notes(answer, []), do: answer
  defp maybe_notes(answer, notes), do: Map.put(answer, :notes, notes)
end
