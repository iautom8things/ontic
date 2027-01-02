defmodule Ontic.Holds.Draft do
  @moduledoc """
  Draft holds: an agent's outbound message (a Slack reply or message, a
  Jira comment, mcpd's selftest echo) that waits for the owner's sign-off and
  never expires (ontic.decision.drafts_in_ontic). The hold keeps its original
  backend. Local mounts use Ontic.Holds.Delivery. Legacy cards stay with mcpd.

  `open/2` (`outbox.draft`) screens every text field it stores through
  `Ontic.Secrets` in one call, and never refuses for what the screen finds:
  a finding keeps the text as the agent wrote it and records the field and
  the rule, and a failed screen records the draft as unscreened. It writes
  the hold and a Sign-off pending item (kind `:hold`) in one ledger change
  by the calling session and turn, and calls nothing in mcpd.

  ## States

  `status`, what the owner decided:

    * `pending` - waiting for them, however long;
    * `approved` - a local delivery awaits its recipient receipt.
    * `sent` - the local server confirmed delivery or mcpd ran the write (its approved result, or its recorded
      outcome at boot), with the final text in `result`;
    * `failed` - they approved and mcpd's write failed, with mcpd's error;
    * `denied` - they denied it in Ontic, mcpd's inbox or the Slack DM;
    * `withdrawn` - the agent withdrew it with `outbox.withdraw`.

  A final decision settles the Sign-off item in the same ledger change. `sent` alone confirms cited facts, and only
  when they approved in Ontic or in mcpd's inbox with the text unchanged
  (ontic.decision.fact_confirmation).

  `card_state`, where its mcpd card is:

    * `none` - never submitted;
    * `queued` - waiting for one of the 4 card slots, or put back after a
      drain or cap refusal;
    * `live` - a `tools/call` for it is waiting in mcpd, or one that broke
      after it went out waits for mcpd's recorded outcome to settle it;
    * `expired` - mcpd's card expired; the hold still waits;
    * `withdrawn` - mcpd's recorded outcome says it withdrew the card
      (Ontic's call ended, or mcpd restarted);
    * `gone` - the card ended for another reason (decided, or refused).

  From `none` and `queued` the Sender takes a hold to `live` on its own,
  oldest first. From `expired`, `withdrawn` and `gone` only the owner's
  Approve in Ontic submits a fresh card (ontic.outbox.resubmit_only_on_tap).
  A refusal records `drain`, `cap` or `duplicate` in the payload's
  `refusal`; a duplicate waits for their tap too, so it is never refused
  again on a loop. The payload's `card_risk` and `card_short_name`
  keep what the card's last rendering said, so an Approve after it expired
  still sends mcpd the short name of a high-risk card.

  A deny reaches the drafting session at its next turn: a live session
  takes it at its turn boundary, and an ended chat or worker session goes
  through `Ontic.Runtime.start_session/2`, which finds the agent's live
  session or resumes one, as a tool hold's decision does. A chat session
  of a project thread goes back to that thread, never to its PM's
  canonical chat.

  ## Versions

  The owner can change a draft's text while it waits (`revise/5`). `payload` always holds the
  text that goes out, `revision` counts the changes, and `Ontic.Holds.DraftRevision` keeps each
  version. `payload["edited"]` is true while the text differs from the agent's. An edited draft
  confirms no cited fact.
  """
  import Ecto.Query, only: [from: 2, dynamic: 2]
  import Ontic.Repo.Dialect, only: [json_merge: 2]

  alias Ontic.{Autonomy, Ledger, Pending, Repo, Secrets}
  alias Ontic.Agents.Agent
  alias Ontic.Holds.{DraftRevision, Hold, Sender, Words}
  alias Ontic.Ontology.Fact
  alias Ontic.Projects.Project
  alias Ontic.Tools.{Context, Visible}

  @kinds [
    {"slack_reply", %{mount: "slack", tool: "slack_post_message", label: "Slack reply"}},
    {"slack_message", %{mount: "slack", tool: "slack_post_message", label: "Slack message"}},
    {"jira_comment", %{mount: "jira", tool: "jira_add_comment", label: "Jira comment"}},
    {"jira_create", %{mount: "jira", tool: "jira_create_issue", label: "Jira issue"}},
    {"jira_update", %{mount: "jira", tool: "jira_update_issue", label: "Jira update"}},
    {"jira_transition",
     %{mount: "jira", tool: "jira_transition_issue", label: "Jira transition"}},
    {"selftest", %{mount: "mcpd-selftest", tool: "gated_echo", label: "mcpd selftest echo"}}
  ]

  # The text fields a draft stores, in the order the screen reads them.
  @fields ~w(body to thread_ts to_label)
  @screen_fields ~w(body to thread_ts to_label summary description comment issue_type transition parent_key assignee reason labels components fields)
  # The fields the owner can change, by draft kind, and whether one needs a text.
  @editable %{
    "slack_reply" => [{"body", :required}],
    "slack_message" => [{"body", :required}],
    "jira_comment" => [{"body", :required}],
    "jira_create" => [{"summary", :required}, {"description", :optional}],
    "jira_update" => [{"summary", :kept}, {"description", :kept}],
    "jira_transition" => [{"comment", :optional}]
  }
  # The fields of a new Jira issue that its preview leaves out.
  @issue_fields [
    {"parent_key", "Parent"},
    {"assignee", "Assignee"},
    {"labels", "Labels"},
    {"components", "Components"}
  ]
  # How much of a recipient's name shows before its id.
  @name_limit 80
  @edited "These approved values were passed to the action:\n"

  @refusals %{
    "drain" =>
      "mcpd was restarting, so the card waits in Ontic's queue and goes out when it is back.",
    "cap" =>
      "mcpd's inbox is full for Ontic, so the card waits in Ontic's queue for a free slot.",
    "duplicate" =>
      "mcpd already holds an identical card from Ontic. Decide that one, or Approve here to send this one."
  }

  @doc "The draft kinds `outbox.draft` takes."
  @spec kinds() :: [String.t()]
  def kinds, do: Enum.map(@kinds, &elem(&1, 0))

  def outbound_tool?(tool), do: Enum.any?(@kinds, fn {_, spec} -> spec.tool == tool end)

  @doc "How a draft kind reads, such as Slack reply."
  @spec label(String.t()) :: String.t()
  def label(kind) do
    case List.keyfind(@kinds, kind, 0) do
      {_kind, spec} -> spec.label
      nil -> "Draft"
    end
  end

  ## Opening

  @doc """
  Writes a draft hold for the calling session from `outbox.draft`'s
  arguments (`kind`, `to`, `thread_ts`, `to_label`, `body`, `cites`).
  Returns the hold and what the screen found: `flagged` (field names) and
  `unscreened?`.
  """
  @spec open(Context.t(), map()) ::
          {:ok,
           %{
             hold: Hold.t(),
             flagged: [String.t()],
             unscreened?: boolean(),
             dropped_cites: [String.t()],
             auto_approved?: boolean()
           }}
          | {:error, String.t()}
  def open(%Context{} = ctx, args) do
    with {:ok, kind, spec} <- kind(args["kind"]),
         {:ok, fields} <- fields(kind, args),
         {:ok, cites, dropped} <- cites(ctx, args["cites"]) do
      screen = screen(fields)
      autonomy = Autonomy.for_session(ctx.session)
      draft = Map.merge(fields, %{"kind" => kind, "screen" => screen})
      auto? = Autonomy.allows_outbox?(autonomy, draft)
      write(ctx, kind, spec, fields, cites, screen, dropped, auto?)
    end
  end

  defp kind(kind) do
    case List.keyfind(@kinds, kind, 0) do
      {kind, spec} -> {:ok, kind, spec}
      nil -> {:error, "kind must be one of #{Enum.join(kinds(), ", ")}."}
    end
  end

  defp fields("jira_create", args) do
    to = text(args["to"]) || text(args["project_key"])
    issue_type = text(args["issue_type"])
    summary = text(args["summary"])
    description = text(args["description"]) || text(args["body"])

    cond do
      to == nil ->
        {:error, "to is required: the Jira project key (e.g. PROJ)."}

      issue_type == nil ->
        {:error, "issue_type is required for jira_create (e.g. Task, Bug, Story)."}

      summary == nil ->
        {:error, "summary is required for jira_create: the issue title."}

      true ->
        preview =
          if description,
            do: "[#{issue_type}] #{summary}\n\n#{description}",
            else: "[#{issue_type}] #{summary}"

        {:ok,
         %{"to" => to, "issue_type" => issue_type, "summary" => summary, "body" => preview}
         |> put_present("description", description)
         |> put_present("to_label", text(args["to_label"]))
         |> put_present("parent_key", text(args["parent_key"]))
         |> put_present("assignee", text(args["assignee"]))
         |> put_present("reason", text(args["reason"]))
         |> put_present("labels", string_list(args["labels"]))
         |> put_present("components", string_list(args["components"]))
         |> put_present("fields", map_value(args["fields"]))}
    end
  end

  defp fields("jira_update", args) do
    to = text(args["to"]) || text(args["issue_key"])
    summary = text(args["summary"])
    description = text(args["description"]) || text(args["body"])
    assignee = text(args["assignee"])
    labels = string_list(args["labels"])
    components = string_list(args["components"])
    custom_fields = map_value(args["fields"])

    updates =
      %{}
      |> put_present("summary", summary)
      |> put_present("description", description)
      |> put_present("assignee", assignee)
      |> put_present("labels", labels)
      |> put_present("components", components)
      |> put_present("fields", custom_fields)

    cond do
      to == nil ->
        {:error, "to is required: the Jira issue key."}

      map_size(updates) == 0 ->
        {:error,
         "At least one field to update is required for jira_update (summary, description/body, assignee, labels, components, or fields)."}

      true ->
        preview = jira_update_preview(updates)

        {:ok,
         updates
         |> Map.merge(%{"to" => to, "body" => preview})
         |> put_present("to_label", text(args["to_label"]))
         |> put_present("reason", text(args["reason"]))}
    end
  end

  defp fields("jira_transition", args) do
    to = text(args["to"]) || text(args["issue_key"])
    transition = text(args["transition"])
    comment = text(args["comment"]) || text(args["body"])

    cond do
      to == nil ->
        {:error, "to is required: the Jira issue key."}

      transition == nil ->
        {:error, "transition is required for jira_transition: the transition id or name."}

      true ->
        preview =
          if comment,
            do: "Transition to #{transition}\n\n#{comment}",
            else: "Transition to #{transition}"

        {:ok,
         %{"to" => to, "transition" => transition, "body" => preview}
         |> put_present("comment", comment)
         |> put_present("to_label", text(args["to_label"]))
         |> put_present("reason", text(args["reason"]))}
    end
  end

  defp fields(kind, args) do
    fields = for field <- @fields, value = text(args[field]), into: %{}, do: {field, value}

    cond do
      fields["body"] == nil ->
        {:error, "body is required: the message as it should go out."}

      kind != "selftest" and fields["to"] == nil ->
        {:error, "to is required: the Slack channel or DM id, or the Jira issue key."}

      kind == "slack_reply" and fields["thread_ts"] == nil ->
        {:error,
         "thread_ts is required for a slack_reply: the ts of the thread's parent message."}

      true ->
        {:ok, fields}
    end
  end

  defp string_list(list) when is_list(list) do
    cleaned =
      for item <- list, is_binary(item), trimmed = String.trim(item), trimmed != "", do: trimmed

    if cleaned == [], do: nil, else: cleaned
  end

  defp string_list(_other), do: nil

  defp map_value(map) when is_map(map) and map_size(map) > 0, do: map
  defp map_value(_other), do: nil

  defp jira_update_preview(updates) do
    header =
      [
        updates["summary"] && "Summary: #{updates["summary"]}",
        updates["assignee"] && "Assignee: #{updates["assignee"]}",
        updates["labels"] && "Labels: #{Enum.join(updates["labels"], ", ")}",
        updates["components"] && "Components: #{Enum.join(updates["components"], ", ")}",
        updates["fields"] && "Fields: #{Jason.encode!(updates["fields"])}"
      ]
      |> Enum.reject(&is_nil/1)

    case {header, updates["description"]} do
      {[], description} -> description
      {lines, nil} -> Enum.join(lines, "\n")
      {lines, description} -> Enum.join(lines, "\n") <> "\n\n" <> description
    end
  end

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      _ -> value
    end
  end

  defp text(_value), do: nil

  # Cited refs the session sees, as facts. Unresolved or invisible refs are
  # stripped and returned as warnings rather than hard-failing the draft.
  defp cites(ctx, refs) do
    refs =
      refs |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.map(&String.trim/1) |> Enum.uniq()

    visible = Visible.refs(ctx, refs)
    dropped = refs -- visible
    facts = Repo.all(from f in Fact, where: f.ref in ^visible, select: {f.ref, f.id})
    by_ref = Map.new(facts)
    {:ok, Enum.map(visible_in_order(refs, by_ref), &Map.fetch!(by_ref, &1)), dropped}
  end

  defp visible_in_order(refs, by_ref), do: Enum.filter(refs, &Map.has_key?(by_ref, &1))

  # One Secrets call over every field, joined by newlines; each finding is
  # mapped back to the fields it overlaps.
  defp screen(fields) do
    entries =
      for field <- @screen_fields,
          text = screen_text(fields[field]),
          do: {field, text}

    {ranges, _next} =
      Enum.map_reduce(entries, 0, fn {_field, text}, start ->
        length = text |> String.to_charlist() |> length()
        {{start, start + length}, start + length + 1}
      end)

    case Secrets.screen(Enum.map_join(entries, "\n", &elem(&1, 1))) do
      :clean ->
        %{}

      {:found, findings} ->
        flagged =
          for {{field, _text}, {from, to}} <- Enum.zip(entries, ranges),
              %{start: s, length: l} = finding <- findings,
              s < to and s + l > from,
              uniq: true,
              do: %{"field" => field, "rule" => finding.kind}

        flagged =
          if flagged == [],
            do: Enum.map(findings, &%{"field" => "body", "rule" => &1.kind}),
            else: flagged

        %{"flagged" => Enum.uniq_by(flagged, & &1["field"])}

      {:error, _why} ->
        %{"unscreened" => true}
    end
  end

  defp screen_text(value) when is_binary(value) and value != "", do: value
  defp screen_text(value) when is_list(value) and value != [], do: Enum.join(value, ", ")
  defp screen_text(value) when is_map(value) and map_size(value) > 0, do: Jason.encode!(value)
  defp screen_text(_other), do: nil

  defp write(ctx, kind, spec, fields, cites, screen, dropped_cites, auto_approved?) do
    agent = ctx.agent
    session = ctx.session
    # The call that drafted it, so the thread draws the hold under its line.
    call_id =
      Ontic.Runtime.Session.running_call(
        session.id,
        "outbox.draft",
        fn call_args ->
          call_args["body"] == fields["body"] or
            (call_args["kind"] == kind and call_args["to"] == fields["to"])
        end
      )

    payload =
      fields
      |> Map.merge(%{"kind" => kind, "screen" => screen})
      |> then(&if(call_id, do: Map.put(&1, "tool_use_id", call_id), else: &1))
      |> then(&if(auto_approved?, do: Map.put(&1, "auto_approved", true), else: &1))

    target = named(fields["to_label"], fields["to"]) || spec.label

    ledger_reason =
      if auto_approved?,
        do: "Auto-approved #{spec.label} via autonomy",
        else: "Drafted a #{spec.label}"

    # The reason and the item's summary name the kind and the agent, never
    # a field's text, so a flagged field stays in the payload alone. The
    # reason is Ontic's own words, so the ledger does not screen it, and a
    # scan cut short never refuses the draft (ontic.outbox.draft_screened_first).
    result =
      ctx.actor
      |> Ledger.transact(
        ledger_reason,
        fn _change ->
          Repo.advisory_lock!("holds")
          n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0)) + 1

          backend = Ontic.Mcp.Mounts.binding(domain(session), spec.mount, spec.tool)
          if backend == {:error, :unavailable}, do: Repo.rollback(:unavailable)

          hold =
            Repo.insert!(%Hold{
              n: n,
              ref: Hold.ref(n),
              kind: :draft,
              agent_id: agent.id,
              session_id: session.id,
              project_id: session.project_id,
              target: if(flagged?(screen, ["to", "to_label"]), do: spec.label, else: target),
              tool: spec.tool,
              backend: backend,
              status: Hold.initial_status(backend),
              payload: payload,
              cites: cites
            })

          unless auto_approved? do
            Pending.open!(ctx.actor, %{
              kind: :hold,
              summary: "Sign off: #{agent.name}'s #{spec.label} (#{hold.ref})",
              refs: %{
                "hold_id" => hold.id,
                "hold" => hold.ref,
                "session_id" => session.id,
                "draft" => true
              },
              offers: ~w(approve deny),
              project_id: session.project_id,
              agent_id: agent.id
            })
          end

          {:ok, hold}
        end,
        screen_reason: false
      )

    case result do
      {:ok, {_change, hold}} ->
        unless auto_approved?, do: :ok = Ontic.Holds.stir(hold)

        {:ok,
         %{
           hold: Hold.current(hold),
           flagged: Enum.map(screen["flagged"] || [], & &1["field"]),
           unscreened?: screen["unscreened"] == true,
           dropped_cites: dropped_cites,
           auto_approved?: auto_approved?
         }}

      {:error, reason} ->
        {:error, "The draft was not saved. " <> Ontic.Reason.words(reason, "Saving a draft")}
    end
  end

  defp flagged?(screen, fields),
    do: Enum.any?(screen["flagged"] || [], &(&1["field"] in fields))

  ## Changing the text

  @doc """
  The text of every field the owner can change, with nil for one the draft lacks. Empty for a
  draft that takes no change.
  """
  @spec texts(Hold.t()) :: %{String.t() => String.t() | nil}
  def texts(%Hold{payload: %{"auto_approved" => true}}), do: %{}

  def texts(%Hold{payload: payload}),
    do:
      for({field, _} <- @editable[payload["kind"]] || [], into: %{}, do: {field, payload[field]})

  @doc "Whether the owner can change this draft's text now, on this machine."
  @spec edits?(Hold.t()) :: boolean()
  def edits?(hold), do: texts(hold) != %{} and Sender.takes_back?(hold)

  @doc """
  Replaces text of a draft that waits (ontic.outbox.draft_revised). `base` is the revision the
  owner read, and `changes` maps field names from `texts/1` to their new text. A nil takes the
  field out, which is how Undo returns to a version without it.

  Nothing is sent. The new text passes the same screen as the first, and its result replaces the
  old one. A live card is withdrawn from mcpd first (`Ontic.Holds.Sender.take_back/3`), and
  the text stays as it was unless mcpd confirms that. So no card can show or send another
  text than the draft holds, and only the owner's next Approve makes a new one.

  `actor` is the user session, as for `Ontic.Holds.Sender.approve/3`. Options: `:by`
  (`:owner`, or `:card` for an agent they asked on the card) and those of `take_back/3`.
  """
  @spec revise(String.t(), String.t(), non_neg_integer(), map(), keyword()) ::
          {:ok, Hold.t()} | {:error, term()}
  def revise(ref, actor, base, changes, opts \\ []) do
    with {:ok, hold} <- Sender.pending_draft(ref),
         true <- hold.revision == base || {:error, :changed},
         :ok <- changeable(hold, changes),
         {:ok, fields} <- changed_fields(hold, changes) do
      new = Map.merge(hold.payload, Map.new(@screen_fields, &{&1, fields[&1]}))

      if texts(%{hold | payload: new}) == texts(hold) do
        {:ok, hold}
      else
        new = Map.put(new, "screen", screen(fields))

        with :ok <- Sender.take_back(hold, actor, opts),
             do: write_revision(hold, new, actor, opts[:by] || :owner)
      end
    end
  end

  defp changeable(hold, changes) do
    texts = texts(hold)

    Enum.find_value(changes, :ok, fn {field, text} ->
      rule = Map.new(@editable[hold.payload["kind"]])[field]

      cond do
        not is_map_key(texts, field) -> {:error, {:not_editable, field}}
        text(text) != nil -> nil
        rule == :required -> {:error, {:blank, field}}
        # A Jira update without a field leaves that field as it is in Jira, so an emptied one
        # would not do what it shows. Undo takes the field out.
        rule == :kept and text != nil and texts[field] != nil -> {:error, {:blank, field}}
        true -> nil
      end
    end)
  end

  # The same builder as `open/2`. A Jira issue's `body` is a preview of its other fields, and
  # the builder would take an old one for a description or a comment.
  defp changed_fields(hold, changes) do
    kept = Map.take(hold.payload, @screen_fields)
    kept = if is_map_key(texts(hold), "body"), do: kept, else: Map.delete(kept, "body")

    with {:error, text} <- fields(hold.payload["kind"], Map.merge(kept, changes)),
         do: {:error, {:refused, text}}
  end

  # Under the lock a claim for a card takes, and only while the draft waits at the revision they
  # read with no live card.
  defp write_revision(hold, new, actor, by) do
    texts = texts(%{hold | payload: new})
    version = %DraftRevision{hold_id: hold.id, n: hold.revision + 1, by: by, actor: actor}

    actor
    |> Sender.ledger_actor()
    |> Ledger.transact(
      "Changed the text of #{hold.ref}",
      fn _change ->
        Repo.advisory_lock!("outbox_sender")
        first = first_version(hold)

        marks =
          new
          |> Map.take(["screen" | @screen_fields])
          |> Map.merge(%{"refusal" => nil, "card_error" => nil})
          |> Map.put("edited", if(texts != first.fields, do: true))

        with {:ok, revised} <- put_revision(hold, marks) do
          if hold.revision == 0, do: Repo.insert!(first)
          Repo.insert!(%{version | fields: texts, screen: new["screen"]})
          {:ok, Hold.current(revised)}
        end
      end,
      screen_reason: false
    )
    |> case do
      {:ok, {_change, revised}} ->
        {:ok, revised}

      {:error, :changed} ->
        with {:ok, _} <- Sender.pending_draft(hold.ref), do: {:error, :changed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The marks merge in the update itself, so a key the poll set meanwhile stays.
  defp put_revision(hold, marks) do
    card_state = if hold.backend == "mcpd", do: :withdrawn, else: hold.card_state

    query =
      from h in Hold,
        where: h.id == ^hold.id and h.revision == ^hold.revision and h.card_state != :live,
        where: ^Hold.waiting(),
        select: h,
        update: [
          set: [
            digest: nil,
            card_state: ^card_state,
            updated_at: ^DateTime.utc_now(),
            payload: json_merge(h.payload, type(^marks, :map))
          ],
          inc: [revision: 1]
        ]

    case Repo.update_all(query, []) do
      {1, [revised]} -> {:ok, revised}
      {0, []} -> {:error, :changed}
    end
  end

  defp first_version(%Hold{revision: 0} = hold) do
    %DraftRevision{
      hold_id: hold.id,
      n: 0,
      by: :agent,
      actor: hold.agent_id,
      fields: texts(hold),
      screen: hold.payload["screen"] || %{}
    }
  end

  defp first_version(hold), do: Repo.get_by!(DraftRevision, hold_id: hold.id, n: 0)

  @doc "A draft's versions, oldest first. Empty while nobody changed it."
  @spec versions(Hold.t()) :: [DraftRevision.t()]
  def versions(%Hold{id: id}),
    do: Repo.all(from r in DraftRevision, where: r.hold_id == ^id, order_by: r.n)

  @doc """
  The version Undo goes back to, or nil when the text is the agent's own. An Undo is a version
  too, so a text that was there right before counts as one step back.
  """
  @spec before([DraftRevision.t()]) :: DraftRevision.t() | nil
  def before(versions) do
    versions
    |> Enum.reduce([], fn
      %{fields: fields}, [_undone, %{fields: fields} | _] = [_ | rest] -> rest
      version, steps -> [version | steps]
    end)
    |> Enum.at(1)
  end

  @doc """
  Whether mcpd's `card` shows this draft: its mount and tool, and byte for byte every text the
  owner can change.
  """
  @spec shown?(Hold.t(), map()) :: boolean()
  def shown?(%Hold{} = hold, card) do
    {mount, tool, _arguments} = mcpd_call(hold)

    values =
      for %{"name" => name, "value" => value} <- card["editor"] || [],
          into: %{},
          do: {name, value}

    {card["mount"], card["tool"]} == {mount, tool} and
      Enum.all?(texts(hold), fn {field, text} ->
        (values[card_field(hold.payload["kind"], field)] || "") == (text || "")
      end)
  end

  # mcpd's name for a field in its editor. Its Jira comment reads the argument `body` and
  # shows it as `comment`.
  defp card_field("slack_" <> _, "body"), do: "text"
  defp card_field("jira_comment", "body"), do: "comment"
  defp card_field(_kind, field), do: field

  ## Withdrawing

  @doc """
  The calling agent withdraws its own pending draft: status withdrawn, the
  Sign-off item settled, in one change. Its live card ends through
  `Ontic.Holds.Sender.end_cards/2`. A draft already sent, denied, failed or
  withdrawn changes nothing and answers `{:already, hold}`.
  """
  @spec withdraw(Context.t(), String.t()) ::
          {:ok, Hold.t()} | {:already, Hold.t()} | {:error, String.t()}
  def withdraw(%Context{} = ctx, ref) do
    case ref && Ontic.Holds.get(ref) do
      %Hold{kind: :draft, agent_id: agent_id} = hold when agent_id == ctx.agent.id ->
        if hold.status == :pending, do: write_withdraw(ctx, hold), else: {:already, hold}

      %Hold{kind: :draft} ->
        {:error, "#{ref} is another agent's draft, so only it can withdraw it."}

      %Hold{} ->
        # copy: agent. The agent that called the tool reads this.
        {:error, "#{ref} is not a draft; outbox.withdraw takes only drafts."}

      nil ->
        {:error, "No draft is named #{inspect(ref)}. Give its ref, such as h-31."}
    end
  end

  defp write_withdraw(ctx, hold) do
    receipt = "Withdrawn by #{ctx.agent.name}. Nothing was sent."

    # Ontic's own words, as for a draft: the reason is not screened.
    ctx.actor
    |> Ledger.transact(
      "Withdrew #{hold.ref}",
      fn change ->
        with {:ok, hold} <- update(hold, status: :withdrawn, result: receipt) do
          settle_items!(change, hold, receipt)
          {:ok, hold}
        end
      end,
      screen_reason: false
    )
    |> case do
      {:ok, {_change, hold}} -> {:ok, hold}
      {:error, :decided} -> {:already, Repo.get!(Hold, hold.id)}
    end
  end

  ## Settling on mcpd's word

  @doc """
  Marks a pending draft sent from mcpd's approved result or its recorded
  outcome, in one change: the final text in `result`, `decided_via` as mcpd
  reports it, the card ended, the Sign-off item settled with a receipt, and
  the cited unreviewed facts confirmed when they approved in Ontic or mcpd's
  inbox and the final text is the agent's own, changed neither here nor in mcpd. `sent` takes `:final` (nil
  when mcpd's outcome lacks it), `:via`, `:at` and `:modified?`.
  """
  @spec sent!(Hold.t(), map(), keyword()) :: {:ok, Hold.t()} | :decided
  def sent!(%Hold{kind: :draft} = hold, sent, opts \\ []) do
    body = hold.payload["body"]
    modified? = sent[:modified?] == true
    autonomy? = sent[:autonomy?] == true or hold.payload["auto_approved"] == true
    final = sent[:final] || if(modified?, do: nil, else: body)
    unchanged? = not modified? and final == body and hold.payload["edited"] != true

    confirm? =
      unchanged? and not autonomy? and hold.status == :pending and
        sent[:via] in [:ontic, :mcpd_inbox]

    result = final || "Sent with your edits from mcpd."
    actor = if autonomy?, do: {:system, :autonomy}, else: :owner

    ledger_reason =
      if autonomy?, do: "Auto-sent #{hold.ref} via autonomy", else: "Sent #{hold.ref}"

    decide(actor, ledger_reason, fn change ->
      with {:ok, sent_hold} <-
             update(hold,
               status: :sent,
               card_state: :gone,
               decided_via: sent[:via],
               result: result
             ) do
        if intent = sent[:intent] do
          intent |> Ecto.Changeset.change(receipt: sent.receipt) |> Repo.update!()
        end

        confirmed = if confirm?, do: confirm_cites!(change, hold), else: 0

        settle_items!(
          change,
          hold,
          receipt(hold, Map.put(sent, :autonomy?, autonomy?), unchanged?, confirmed)
        )

        {:ok, sent_hold}
      end
    end)
    |> tap(fn
      {:ok, sent_hold} ->
        if Keyword.get(opts, :notify, true),
          do: notify_sent(sent_hold, Map.put(sent, :denied?, hold.status == :denied))

      :decided ->
        :ok
    end)
  end

  @doc false
  def notify_sent(%Hold{kind: :draft} = hold, sent) do
    text =
      cond do
        sent[:denied?] -> "#{hold.ref} was sent after all, approved in mcpd before the No."
        sent[:modified?] == true -> "#{hold.ref} sent with edits."
        hold.payload["edited"] == true -> sent_edited(hold)
        true -> "#{hold.ref} sent."
      end

    deliver(hold, text, "draft-sent:" <> hold.id)
  end

  # Only what went out: the agent never hears of a version nobody sent. A field with a possible
  # secret is named and not repeated, as in the answer to `outbox.draft`.
  defp sent_edited(hold) do
    [first, last] = [first_version(hold).fields, texts(hold)]
    flagged = for %{"field" => field} <- hold.payload["screen"]["flagged"] || [], do: field

    changed =
      for {field, _rule} <- @editable[hold.payload["kind"]], first[field] != last[field] do
        cond do
          last[field] == nil ->
            "They took out #{field_words(field)}."

          field in flagged ->
            "They changed #{field_words(field)}. It may hold a secret, so it is not repeated here."

          true ->
            "They changed #{field_words(field)}. It went out as:\n\n#{last[field]}"
        end
      end

    Enum.join(
      [
        "#{hold.ref} sent. #{Ontic.Identity.display_name()} edited your draft before it went out."
        | changed
      ],
      "\n\n"
    )
  end

  @doc """
  Marks a pending draft failed with the sentence that says what failed
  ("You approved it, but mcpd could not send it: ..."), which the hold and
  its item keep as they are; no cited fact changes.
  """
  @spec failed!(Hold.t(), String.t()) :: {:ok, Hold.t()} | :decided
  def failed!(%Hold{kind: :draft} = hold, text) do
    decide(:owner, "#{hold.ref} failed in mcpd", fn change ->
      with {:ok, failed} <- update(hold, status: :failed, card_state: :gone, result: text) do
        settle_items!(change, hold, text)
        {:ok, failed}
      end
    end)
    |> tap(fn
      {:ok, failed} ->
        deliver(failed, "#{failed.ref} failed: #{text}", "draft-failed:" <> failed.id)

      :decided ->
        :ok
    end)
  end

  @doc """
  Marks a pending draft denied, from Ontic (with their note) or from mcpd's
  inbox or the Slack DM, and tells the drafting session "h-<n> denied:
  <note>" at its next turn. Nothing is sent and no cited fact changes.
  With `card: :live` mcpd has not been told, so its card stays live.
  """
  @spec denied!(Hold.t(), atom() | nil, String.t() | nil, Ledger.actor(), keyword()) ::
          {:ok, Hold.t()} | :decided
  def denied!(%Hold{kind: :draft} = hold, via, note, actor \\ :owner, opts \\ []) do
    told? = opts[:card] != :live
    rest = if told?, do: "Nothing was sent.", else: "mcpd closes its card once it is back."
    text = message(hold, Words.for_agent(note))

    decide(actor, "Denied #{hold.ref}", fn change ->
      with {:ok, denied} <-
             update(hold,
               status: :denied,
               card_state: if(told?, do: ended(hold.card_state), else: :live),
               decided_via: via,
               result:
                 if(note,
                   do: "Denied (#{note |> Words.shown() |> String.trim_trailing(".")}).",
                   else: "Denied."
                 )
             ) do
        settle_items!(change, hold, "Denied#{where(via)}. #{rest}")
        {:ok, denied}
      end
    end)
    |> tap(fn
      {:ok, denied} -> deliver(denied, text, "draft-denied:" <> denied.id)
      :decided -> :ok
    end)
  end

  defp ended(:live), do: :gone
  defp ended(state), do: state

  defp decide(actor, reason, fun) do
    case Ledger.transact(actor, reason, fun) do
      {:ok, {_change, hold}} -> {:ok, hold}
      {:error, :decided} -> :decided
    end
  end

  # A conditional update, so a hold decided elsewhere first stays as it is.
  defp update(hold, set) do
    set = Keyword.put(set, :updated_at, DateTime.utc_now())

    expected =
      cond do
        set[:status] == :sent and hold.backend != "mcpd" -> dynamic([h], h.status == :approved)
        # mcpd ran it before a No that Ontic could not pass on (Sender.deny/4).
        set[:status] == :sent and hold.status == :denied -> dynamic([h], h.status == :denied)
        true -> Hold.waiting()
      end

    # What mcpd ran or failed to run was this version of the text.
    expected =
      if set[:status] in [:sent, :failed],
        do: dynamic([h], ^expected and h.revision == ^hold.revision),
        else: expected

    case Repo.update_all(
           from(h in Hold, where: h.id == ^hold.id, where: ^expected, select: h),
           set: set
         ) do
      {1, [hold]} -> {:ok, hold}
      {0, []} -> {:error, :decided}
    end
  end

  defp settle_items!(change, hold, receipt) do
    for item <- clear_offers!(hold), do: Pending.settle!(change, item, receipt)
  end

  def clear_offers!(hold) do
    for item <- Pending.open_for(:hold, "hold_id", hold.id) do
      item
      |> Ecto.Changeset.change(offers: [])
      |> Repo.update!()
    end
  end

  defp confirm_cites!(change, hold) do
    facts =
      Repo.all(
        from f in Fact,
          where:
            f.id in ^hold.cites and f.predicate != "agreement" and f.review == :unreviewed and
              is_nil(f.retired_at)
      )

    for fact <- facts do
      fact |> Ecto.Changeset.change(review: :confirmed) |> Repo.update!()

      for item <- Pending.open_for(:agent_changed, "fact_id", fact.id),
          do: Pending.settle!(change, item, "Confirmed #{fact.ref}.")
    end

    length(facts)
  end

  defp receipt(hold, sent, unchanged?, confirmed) do
    count = length(hold.cites)

    sent_line =
      if sent[:autonomy?] == true,
        do: "Auto-sent at #{clock(sent[:at])} to #{target(hold)} via Ontic autonomy.",
        else: "Sent at #{clock(sent[:at])} to #{target(hold)}."

    facts =
      cond do
        count == 0 ->
          nil

        confirmed > 0 ->
          "#{facts(confirmed)} now confirmed."

        sent[:autonomy?] == true ->
          "Auto-sent via autonomy, so the #{facts(count)} stay unreviewed."

        sent[:via] == :slack ->
          "Approved in the Slack DM, which never shows the facts, so the #{facts(count)} stay unreviewed."

        not unchanged? ->
          "Approved with edits, so the #{facts(count)} stay unreviewed."

        sent[:via] in [:ontic, :mcpd_inbox] ->
          "No cited facts changed. Draft approval leaves agreements unchanged."

        true ->
          "mcpd did not say where you approved, so the #{facts(count)} stay unreviewed."
      end

    Enum.join(Enum.reject([sent_line, facts], &is_nil/1), " ")
  end

  defp facts(1), do: "1 cited fact"
  defp facts(n), do: "#{n} cited facts"

  defp where(:ontic), do: " in Ontic"
  defp where(:mcpd_inbox), do: " in mcpd's inbox"
  defp where(:slack), do: " in the Slack DM"
  defp where(_via), do: ""

  defp clock(at), do: Ontic.Stamp.clock(at || DateTime.utc_now())

  ## Card state

  @doc """
  Records where a pending hold's card is: `card_state`, and in the payload
  the refusal it got (`"drain"`, `"cap"`, `"duplicate"`) or the error that
  ended it, nil to clear. A hold decided meanwhile keeps its status.
  """
  @spec card_state!(Hold.t(), atom(), keyword()) :: :ok
  def card_state!(%Hold{} = hold, state, notes \\ []) do
    hold = Repo.get!(Hold, hold.id)

    marks =
      if hold.kind == :draft,
        do: %{"refusal" => notes[:refusal], "card_error" => notes[:error]},
        else: %{}

    now = DateTime.utc_now()

    # The marks merge into the payload in the update itself, so a key
    # another writer set meanwhile (the poll's card_risk) stays.
    query =
      from h in Hold,
        where: h.id == ^hold.id,
        update: [
          set: [
            card_state: ^state,
            updated_at: ^now,
            payload: json_merge(h.payload, type(^marks, :map))
          ]
        ]

    if hold.card_state != state or
         Enum.any?(marks, fn {key, value} -> hold.payload[key] != value end) do
      {:ok, _} =
        Ledger.transact({:system, :outbox}, "Card of #{hold.ref}: #{state}", fn _change ->
          {_, _} = Repo.update_all(query, [])
          {:ok, :ok}
        end)
    end

    :ok
  end

  ## What mcpd gets

  @doc "The mount, tool and arguments of a draft's card."
  @spec mcpd_call(Hold.t()) :: {String.t(), String.t(), map()}
  def mcpd_call(%Hold{kind: :draft, payload: payload} = hold) do
    {_kind, spec} = List.keyfind(@kinds, payload["kind"], 0)
    reason = "Draft #{hold.ref} from the #{agent_name(hold)}"

    arguments =
      case payload["kind"] do
        "slack_" <> _ ->
          %{"channel_id" => payload["to"], "text" => payload["body"]}
          |> put_present("thread_ts", payload["thread_ts"])

        "jira_comment" ->
          %{"issue_key" => payload["to"], "body" => payload["body"], "reason" => reason}

        "jira_create" ->
          %{
            "project_key" => payload["to"],
            "issue_type" => payload["issue_type"],
            "summary" => payload["summary"],
            "reason" => payload["reason"] || reason
          }
          |> put_present("description", payload["description"])
          |> put_present("parent_key", payload["parent_key"])
          |> put_present("assignee", payload["assignee"])
          |> put_present("labels", payload["labels"])
          |> put_present("components", payload["components"])
          |> put_present("fields", payload["fields"])

        "jira_update" ->
          %{"issue_key" => payload["to"], "reason" => payload["reason"] || reason}
          |> put_present("summary", payload["summary"])
          |> put_present("description", payload["description"])
          |> put_present("assignee", payload["assignee"])
          |> put_present("labels", payload["labels"])
          |> put_present("components", payload["components"])
          |> put_present("fields", payload["fields"])

        "jira_transition" ->
          %{
            "issue_key" => payload["to"],
            "transition" => payload["transition"],
            "reason" => payload["reason"] || reason
          }
          |> put_present("comment", payload["comment"])

        "selftest" ->
          %{"text" => payload["body"], "reason" => reason}
      end

    {spec.mount, spec.tool, arguments}
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  @doc """
  A hold's `_meta.ontic` block: its Sign-off item URL, ref, agent, cited
  fact refs and how many of them are unreviewed. mcpd shows it in the card's
  context and takes no other key.
  """
  @spec meta(Hold.t()) :: map()
  def meta(%Hold{} = hold) do
    facts =
      Repo.all(from f in Fact, where: f.id in ^hold.cites, select: {f.id, f.ref, f.review})

    by_id = Map.new(facts, fn {id, ref, review} -> {id, {ref, review}} end)
    cited = for id <- hold.cites, {ref, review} <- [by_id[id]], do: {ref, review}

    base = %{
      "hold" => hold.ref,
      "item_url" => item_url(hold.ref),
      "agent" => agent_name(hold),
      "facts" => Enum.map(cited, &elem(&1, 0)),
      "unconfirmed" => Enum.count(cited, &(elem(&1, 1) == :unreviewed))
    }

    if hold.payload["auto_approved"] == true do
      effective = Autonomy.for_session(%{project_id: hold.project_id, agent_id: hold.agent_id})
      project_slug = project_slug(hold.project_id)

      base
      |> Map.put("auto", Autonomy.to_mcpd_grants(effective))
      |> put_present("project", project_slug)
    else
      base
    end
  end

  defp project_slug(nil), do: nil

  defp project_slug(id) when is_binary(id),
    do: Repo.one(from p in Project, where: p.id == ^id, select: p.slug)

  @doc """
  Where a hold opens in Ontic: the tailnet URL when the release has one,
  else the browser endpoint's own.
  """
  @spec item_url(String.t()) :: String.t()
  def item_url(ref) do
    config = Ontic.Env.get(OnticWeb.Endpoint, [])

    base =
      config[:check_origin]
      |> List.wrap()
      |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "https://")))
      |> List.last()

    String.trim_trailing(base || browser_origin(config), "/") <> "/holds/" <> ref
  end

  # Delivery reconciles before Phoenix caches the endpoint URL.
  defp browser_origin(config) do
    url = config[:url] || []

    {scheme, port} =
      if https = config[:https] do
        {"https", https[:port] || 443}
      else
        {"http", (config[:http] || [])[:port] || 80}
      end

    port = url[:port] || port

    URI.to_string(%URI{
      scheme: url[:scheme] || scheme,
      host: url[:host] || "localhost",
      port: if(is_binary(port), do: String.to_integer(port), else: port)
    })
  end

  @doc "The agent's name, as cards and messages read it."
  @spec agent_name(Hold.t()) :: String.t()
  def agent_name(%Hold{agent_id: nil}), do: "Ontic"

  def agent_name(%Hold{agent_id: id}),
    do: Repo.one(from a in Agent, where: a.id == ^id, select: a.name) || "An agent"

  @doc "Whether a hold's project is in the work domain."
  @spec work?(Hold.t()) :: boolean()
  def work?(%Hold{project_id: nil}), do: false
  def work?(hold), do: domain(hold) == :work

  def domain(%{project_id: nil}),
    do: if(Ontic.Instances.work_default?(), do: :work, else: :personal)

  def domain(%{project_id: id}),
    do: Repo.one(from p in Project, where: p.id == ^id, select: p.domain)

  ## Reading mcpd's answer

  @doc """
  The final text in mcpd's approved result: the edited value when the
  result says they edited the card (`text` for Slack, `body` for Jira), else
  the draft's own body.
  """
  @spec final_text(Hold.t(), String.t()) :: {String.t(), boolean()}
  def final_text(%Hold{payload: payload}, result_text) do
    with [_, rest] <- String.split(result_text, @edited, parts: 2),
         [json | _] <- String.split(rest, "\n\n", parts: 2),
         {:ok, %{} = values} <- Jason.decode(json),
         value when is_binary(value) <-
           values["text"] || values["body"] || values["description"] || values["comment"] ||
             values["summary"] do
      {value, value != payload["body"]}
    else
      _ -> {payload["body"], false}
    end
  end

  ## What the owner reads

  @doc """
  Who a draft goes to, in one line: the name and the id it is sent to, such as
  "#support-triage (C0123)". A draft whose recipient was flagged as a possible secret keeps
  the name of its kind here. Its card shows the recipient (`recipient/2`).
  """
  @spec target(Hold.t()) :: String.t() | nil
  def target(%Hold{kind: :draft, target: target, payload: payload} = hold) do
    if target in [nil, label(payload["kind"])], do: target, else: recipient(hold)
  end

  @doc """
  The recipient as the card shows it, always with the id it is sent to. mcpd's own name for
  that id, from its `card`, stands in for the name the agent wrote.
  """
  @spec recipient(Hold.t(), map() | nil) :: String.t() | nil
  def recipient(%Hold{payload: payload, target: target}, card \\ nil) do
    to = payload["to"]
    theirs = if to && card["target"] == to, do: card["target_label"]
    own = if target != label(payload["kind"]), do: target

    named(theirs || payload["to_label"] || own, to) || target
  end

  # The name is an agent's text, so it is one short line that cannot reorder or push away the id.
  defp named(name, to) when is_binary(name) do
    name =
      name
      |> String.replace(~r/[\x{061C}\x{200E}\x{200F}\x{202A}-\x{202E}\x{2066}-\x{2069}]/u, "")
      |> String.replace(~r/[\p{Cc}\s]+/u, " ")
      |> String.trim()

    cond do
      not is_binary(to) -> name
      name in ["", to] -> to
      String.ends_with?(name, "(#{to})") and String.length(name) <= @name_limit -> name
      true -> "#{clip(name)} (#{to})"
    end
  end

  defp named(_name, to) when is_binary(to), do: to
  defp named(_name, _to), do: nil

  defp clip(name) do
    if String.length(name) > @name_limit,
      do: String.slice(name, 0, @name_limit - 1) <> "…",
      else: name
  end

  @doc """
  What a Jira draft sends beside the text on its card, as names and values: every field of a
  new issue that its preview leaves out, and the reason the agent gave.
  """
  @spec sent_fields(Hold.t()) :: [{String.t(), String.t()}]
  def sent_fields(%Hold{payload: %{"kind" => "jira_create"} = payload}) do
    named = for {field, name} <- @issue_fields, value = payload[field], do: {name, value}
    custom = if is_map(payload["fields"]), do: Enum.sort(payload["fields"]), else: []

    for {name, value} <- named ++ custom ++ reason(payload), do: {name, field_text(value)}
  end

  def sent_fields(%Hold{payload: %{"kind" => "jira_" <> _} = payload}),
    do: for({name, value} <- reason(payload), do: {name, field_text(value)})

  def sent_fields(%Hold{}), do: []

  defp reason(%{"reason" => reason}) when is_binary(reason), do: [{"Reason", reason}]
  defp reason(_payload), do: []

  defp field_text(value) when is_binary(value), do: value

  defp field_text(value) when is_list(value) do
    if Enum.all?(value, &is_binary/1), do: Enum.join(value, ", "), else: Jason.encode!(value)
  end

  defp field_text(value), do: Jason.encode!(value)

  @doc """
  The lines the sign-off object shows above Approve: a possible secret by
  field, an unscreened draft, the refusal the card got, or the card's error.
  """
  @spec notices(Hold.t()) :: [String.t()]
  def notices(%Hold{kind: :draft, payload: payload}) do
    screen = payload["screen"] || %{}

    secrets =
      for %{"field" => field} <- screen["flagged"] || [],
          do: "Possible secret in #{field_words(field)}. Read it before you approve."

    unscreened = if screen["unscreened"], do: ["Not screened for secrets."], else: []
    refusal = if line = @refusals[payload["refusal"]], do: [line], else: []

    error =
      if e = payload["card_error"], do: ["mcpd could not open the sign-off card: #{e}"], else: []

    secrets ++ unscreened ++ refusal ++ error
  end

  def notices(%Hold{}), do: []

  @doc "The line each mcpd refusal gives the sign-off object."
  @spec refusal_line(String.t()) :: String.t() | nil
  def refusal_line(refusal), do: @refusals[refusal]

  @doc "The message a denied draft sends its session: \"h-30 denied: <note>\"."
  @spec message(Hold.t(), String.t() | nil) :: String.t()
  def message(hold, note) when is_binary(note) and note != "",
    do: "#{hold.ref} denied: #{String.trim(note)}"

  def message(hold, _note), do: "#{hold.ref} denied."

  # A live session takes the message at its next turn boundary. A resumed
  # session runs under a new id and reads only its own inbox, so an ended
  # chat or worker session goes through start_session, which answers the
  # agent's live session or resumes one, in the same project thread for a
  # thread's chat, and that session takes it. One that cannot start (an
  # archived thread's) keeps it in its inbox.
  defp deliver(%Hold{session_id: nil}, _text, _message_id), do: :ok

  defp deliver(hold, text, message_id) do
    Ontic.Holds.Notify.deliver_or_enqueue(hold.session_id, text, "draft decision", message_id)
  end

  # A payload field as the sign-off object names it.
  defp field_words("body"), do: "the message"
  defp field_words("to"), do: "the recipient"
  defp field_words("to_label"), do: "the recipient's name"
  defp field_words("thread_ts"), do: "the thread link"
  defp field_words("summary"), do: "the issue title"
  defp field_words("description"), do: "the description"
  defp field_words("comment"), do: "the comment"
  defp field_words("transition"), do: "the transition"
  defp field_words(field), do: field
end
