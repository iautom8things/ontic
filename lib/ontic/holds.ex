defmodule Ontic.Holds do
  @moduledoc """
  Tool holds wait for the owner and never expire
  (ontic.runtime.floor.hold_lifecycle). No timer, idle end, session end or
  restart changes a hold's status, and an expired mcpd card leaves it
  pending. Only the owner decides one, once.

  Kinds this module opens and decides:

    * `:tool` (`open_tool/4`): a call the gate held. The row keeps the
      exact command (for an MCP call, its tool and canonical input), its cwd
      and resolved paths, its class and its canonical digest, and a hold
      pending item opens in the same ledger change.
      The gate answers at once with `held_text/1`. Approval stores a one-time
      allowance: the next call with the same digest, from the same agent,
      runs once (`use_allowance/2`, an atomic `UPDATE ... WHERE used_at IS
      NULL`). The decision reaches the session as one system message in its
      inbox, at its next turn boundary; a session that ended resumes by id or
      starts with the handoff through `Ontic.Runtime.start_session/2`.
    * `:ask` (`open_ask/5`): a harness permission request in ask-first mode,
      behind the approval object. Allow once and Allow for this session answer
      the harness's request with a single-use allow; Allow for this session
      also records a session allowance in Ontic. Deny answers a reject. The
      answer reaches the harness before the decision is written, and only
      while the session still waits on the request; otherwise the decision is
      refused. An ask whose turn ends unanswered is withdrawn
      (`withdraw_asks/2`), and `Ontic.Runtime.Asks` settles open asks when
      their session ends.
    * `:question` (`open_question/3`): a question an agent put to the owner
      (Claude's AskUserQuestion, Codex's requestUserInput), with its
      questions in the payload. `answer_question/3` sends their answers to
      the harness's request and `dismiss_question/2` refuses it; nothing
      else answers one, so no path that allows a call can answer it empty.
      Answers to a secret question reach the harness and are never stored.
      It is withdrawn and settled as an ask is.
    * `:field_change`: an agent's change that would widen the domain rule
      (stage B1). Approval applies the held change through the ledger with
      the owner as the actor; denial leaves the stored value as it was.
    * `:cross_domain` (`open_cross_domain/4`): an agent message from one
      domain to the other (stage DF1a). Allow once and Allow for this
      session deliver the held message at once through
      `Ontic.Messages.deliver_approved/1`; Allow for this session also lets
      the sender's later messages to that domain through with no notice
      until its session ends. Deny delivers nothing and tells the sender.
      Ending either session withdraws the pending request.

  `approve/3` and `deny/4` refuse any actor but the owner and a hold already
  decided, and then write nothing.
  """
  import Ecto.Query, only: [from: 2, dynamic: 2]
  import Ontic.Repo.Dialect, only: [clock_now: 0, json_text: 2]
  require Logger

  alias Ontic.{
    Agents,
    Attachments,
    CommandRoutines,
    Ledger,
    Messages,
    Pending,
    Projects,
    Repo,
    Runtime,
    Schedules
  }

  alias Ontic.Cards.Act
  alias Ontic.Holds.{About, Hold, Tickets, Words}
  alias Ontic.Jobs.HoldDecided
  alias Ontic.Ontology.{DecisionAsk, Impact}
  alias Ontic.OwnServers.Allowances
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Gate.{Normalize, Rows}
  alias Ontic.Runtime.{Asks, Inbox}
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.ThreadLive.{Delivery, Thread}

  @classes %{
    delete: "a delete outside its working folders",
    external_message: "a call that sends a message out of Ontic",
    remote_delete: "a remote delete",
    sql_delete: "an SQL delete",
    spending: "a command that spends money",
    unreadable: "a command Ontic cannot read",
    outside_agent: "an agent started outside Ontic"
  }

  @deletes [:delete, :remote_delete, :sql_delete]

  @turn_receipt "The turn ended before you answered; nothing ran."
  @in_thread "Allowed in this thread."
  @terminal_over "Its terminal ended. Nothing ran."
  @session_over "Its session has ended. Choose Allow once, and the agent asks again in a new one."
  @ended "Approved, but it did not run. It asks again now."
  # The receipt of a hold that Run free let run (`Ontic.Runtime.Asks.run_free/1`).
  @let_run "Run free let it run."

  @doc "The deny text the gate answers a held call with."
  @spec held_text(Hold.t()) :: String.t()
  def held_text(%Hold{ref: ref}),
    do:
      "Held for #{Ontic.Identity.display_name()} as hold #{ref}. You will get their answer as a message. Do not retry before then."

  @doc "How a hold's class reads: \"a remote delete\". None is a call to one of the program's own servers."
  @spec class_label(atom()) :: String.t()
  def class_label(nil), do: "a call to one of your MCP servers"
  def class_label(class), do: Map.fetch!(@classes, class)

  @doc "What a hold is about, in words. A command in a terminal that Ask first holds has no class."
  @spec label(%{:class => atom(), :tool => String.t() | nil, optional(any()) => any()}) ::
          String.t()
  def label(%{class: nil, tool: "terminal.run"}), do: "a command in a terminal"
  def label(%{class: class}), do: class_label(class)

  @doc "Whether the gate read the call as a delete, so its card leads with Deny."
  @spec delete?(Hold.t()) :: boolean()
  def delete?(%Hold{class: class}), do: class in @deletes

  @doc """
  What a held field change would do, in words: "make Claude work a
  personal profile", "make Support triage a work project", from its payload.
  """
  @spec change_words(Hold.t()) :: String.t()
  def change_words(%Hold{target: target, payload: %{"field" => "domain", "to" => to} = payload}) do
    noun = if payload["table"] == "projects", do: "project", else: "profile"
    "make #{target} a #{to} #{noun}"
  end

  def change_words(%Hold{target: target}), do: "change #{target}"

  @doc ~s(Words with a capital first letter, the rest as written: "Make Claude work ...".)
  @spec sentence(String.t()) :: String.t()
  def sentence(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  def sentence(""), do: ""

  @doc "A hold by ref (h-31) or id, or nil."
  @spec get(String.t() | Hold.t()) :: Hold.t() | nil
  def get(%Hold{id: id}), do: Hold.current(Repo.get(Hold, id))
  def get("h-" <> _ = ref), do: Hold.current(Repo.get_by(Hold, ref: ref))

  def get(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Hold.current(Repo.get(Hold, id))
      :error -> nil
    end
  end

  ## Opening

  @doc """
  Opens a tool hold for a call the gate held, from the session's gate row:
  one `holds` row and one hold pending item in one ledger change by the
  session's agent, which screens the command. A screen cut short twice
  opens nothing and answers `{:error, {:screen_unfinished, fields, why}}`.
  With `thread?` the owner can also allow the call's server for the whole thread, and
  the hold keeps its name (`thread_server/1`), where it is from and how it is set up.
  """
  @spec open_tool(map(), Ontic.Runtime.Gate.Call.t(), atom() | nil, String.t(), boolean()) ::
          {:ok, Hold.t()} | {:error, {:screen_unfinished, [String.t()], String.t()}}
  def open_tool(row, call, class, digest, thread? \\ false) do
    actor = actor(row)
    command = command(call)
    label = label(%{class: class, tool: call.tool})

    open(actor, "Held #{label}", %{
      kind: :tool,
      class: class,
      tool: call.tool,
      digest: digest,
      target: clip(command),
      payload:
        Map.merge(
          %{
            "command" => command,
            "cwd" => call.cwd,
            "paths" => call.paths,
            "tool_use_id" => call.tool_use_id
          },
          cond do
            thread? -> %{"own_server" => call.server}
            call.tool == "terminal.run" -> %{"terminal_title" => call.input["title"]}
            true -> %{}
          end
        ),
      # Ontic's own words, so the secret screen never takes the digest for a key.
      bound:
        cond do
          thread? -> Allowances.bound(row, call)
          call.tool == "terminal.run" -> Map.take(call.input, ["terminal"])
          true -> %{}
        end,
      summary: "#{Pending.who(actor)} wants to run #{clip(command)}: #{label}.",
      offers: if(thread?, do: ~w(approve allow_session deny), else: ~w(approve deny)),
      row: row
    })
  end

  @doc """
  The server a tool hold offers to allow for the whole thread, or nil. Only a local one
  of the program's own servers has it (ontic.runtime.own_servers.thread_allow).
  """
  @spec thread_server(Hold.t()) :: String.t() | nil
  def thread_server(%Hold{kind: :tool, payload: %{"own_server" => "" <> server}}), do: server
  def thread_server(_hold), do: nil

  @doc "The terminal whose command `hold` holds (`Ontic.Runtime.Gate.terminal/5`), or nil."
  @spec terminal(Hold.t()) :: %{id: String.t(), title: String.t()} | nil
  def terminal(%Hold{kind: :tool, payload: %{"terminal" => "" <> id} = payload}),
    do: %{id: id, title: with(t when not is_binary(t) <- payload["terminal_title"], do: "shell")}

  def terminal(_hold), do: nil

  @doc "The holds that ask for the owner about commands in the terminal `id`, the oldest first."
  @spec in_terminal(Ecto.UUID.t()) :: [Hold.t()]
  def in_terminal(id) do
    Repo.all(
      from h in Hold,
        where: h.kind == :tool and json_text(h.payload, "terminal") == ^id,
        where: ^Hold.asking(),
        order_by: h.n
    )
  end

  @doc "The ids of the terminals with a command that asks for the owner."
  @spec asking_terminals() :: MapSet.t(Ecto.UUID.t())
  def asking_terminals do
    asked =
      from h in Hold,
        where: h.kind == :tool and not is_nil(json_text(h.payload, "terminal")),
        where: ^Hold.asking(),
        select: json_text(h.payload, "terminal")

    asked |> Repo.all() |> MapSet.new()
  end

  @doc """
  Withdraws the holds on commands in the terminal `id`, which has ended, and tells their agents.
  An approval that none used is over as well, since its digest names that terminal.
  """
  @spec end_terminal(Ecto.UUID.t()) :: :ok
  def end_terminal(id) do
    for hold <- Asks.withdraw_terminal(id, @terminal_over),
        do: deliver(hold, "Hold #{hold.ref} withdrawn. #{@terminal_over}")

    :ok
  end

  @doc "Requests a one-time decision exception without storing the patch."
  def open_patch(row, summary, digest, receipt) do
    actor = actor(row)

    open(actor, "Held a worker patch", %{
      kind: :tool,
      class: nil,
      tool: "patch.apply",
      digest: digest,
      target: clip(summary),
      payload: %{"command" => summary, "cwd" => row.worktree},
      summary: "#{Pending.who(actor)} requests a decision exception. #{clip(summary)}",
      offers: ~w(approve deny),
      row: row,
      receipt: receipt
    })
  end

  @doc """
  Opens an ask hold for a harness permission request: its pending item offers
  `offers`, and the row keeps the request id the answer goes back to and the
  session key Allow for this session records. A screen cut short twice
  opens nothing, as for `open_tool/4`. `class` is what the gate would hold the
  call as, nil for one it allows.
  """
  @spec open_ask(
          map(),
          Ontic.Runtime.Gate.Call.t(),
          term(),
          [String.t()],
          String.t() | nil,
          atom()
        ) ::
          {:ok, Hold.t()} | {:error, :not_live | {:screen_unfinished, [String.t()], String.t()}}
  def open_ask(row, call, request_id, offers, session_key, class \\ nil) do
    actor = actor(row)
    shown = clip(call.command || Normalize.canonical(call.input))

    open(actor, "Asked #{Ontic.Identity.display_name()} about #{call.tool}", %{
      kind: :ask,
      class: class,
      tool: call.tool,
      digest: nil,
      target: shown,
      payload: %{
        "request_id" => request_id,
        "tool_use_id" => call.tool_use_id,
        "command" => call.command,
        "input" => call.input,
        "description" => description(call.input),
        "cwd" => call.cwd,
        "session_key" => session_key,
        "offers" => offers
      },
      summary: "#{Pending.who(actor)} asks to run #{call.tool}: #{shown}",
      offers: offers,
      row: row
    })
  end

  @doc """
  Check one more thread or watch while the caller holds its creation lock.
  Soft limits are advisory only: exceeding the cap logs a warning and returns `:ok`.
  """
  def check_limit(session, tool, _args, key, label, running, limit) do
    advisory_limit(session, tool, key, label, running, running + 1, limit)
  end

  @doc "Advisory-only soft limit check under the caller's lock."
  def reserve_limit(session, tool, _args, key, label, running, limit) do
    advisory_limit(session, tool, key, label, running, running + 1, limit)
  end

  @doc """
  Advisory-only workspace soft-limit check under the caller's launch lock.
  Logs a warning when `needed` exceeds `limit` instead of opening a blocking hold.
  """
  def soft_limit(session, tool, _args, %{"setting" => key} = limit) do
    advisory_limit(
      session,
      tool,
      key,
      limit["label"] || key,
      limit["running"] || 0,
      limit["needed"] || (limit["running"] || 0) + 1,
      limit["limit"] || 0
    )
  end

  defp advisory_limit(session, tool, key, label, running, needed, limit) do
    if is_integer(limit) and needed > limit do
      Logger.warning(
        "Ontic.Holds: soft limit #{key} exceeded in #{tool} " <>
          "(session=#{session && session.id}, running=#{running}, needed=#{needed}, cap=#{limit} #{label})"
      )

      :telemetry.execute(
        [:ontic, :limits, :soft_cap_exceeded],
        %{running: running, needed: needed, limit: limit},
        %{setting: key, tool: tool, session_id: session && session.id}
      )
    end

    # Return dynamically typed :ok so callers that still pattern-match legacy
    # limit hold tuples (e.g. Watches/Helpers) compile without dead-clause warnings.
    apply(Function, :identity, [:ok])
  end

  def open_limit(session, tool, limit, digest) do
    row = %{agent_id: session.agent_id, session_id: session.id, project_id: session.project_id}

    offers = ~w(deny allow_once allow_session raise_limit)

    target =
      "#{limit["running"]} running. This request brings the total to #{limit["needed"]} #{limit["label"]}. The limit is #{limit["limit"]}."

    case open(actor(row), "Asked to exceed a workspace limit", %{
           kind: :ask,
           class: nil,
           tool: tool,
           digest: digest,
           target: target,
           payload: %{"soft_limit" => limit, "offers" => offers},
           summary: target,
           offers: offers,
           row: row
         }) do
      {:ok, hold} -> waiting(hold)
      {:error, _} -> {:error, "Ontic could not ask the owner to exceed the limit."}
    end
  end

  defp waiting(hold) do
    {:ok,
     %{
       hold: hold.ref,
       delivery: "waiting for #{Ontic.Identity.display_name()}",
       message: "#{hold.target} Nothing started. Wait for the owner’s decision before retrying."
     }}
  end

  @doc """
  Opens a cross-domain hold for an agent message from session `sender` to
  a recipient in the other domain: one `holds` row and one hold pending
  item, "<Sender> wants to message <target>", in one
  ledger change by the sender's agent. `target` names the recipient
  (`:to`, what the delivery resolves again, `:sender`, `:target`, both
  domains and the recipient's session and agent ids when known). The
  message's text waits screened in the payload until the owner decides.
  """
  @spec open_cross_domain(Session.t(), map(), String.t(), String.t()) ::
          {:ok, Hold.t()} | {:error, term()}
  def open_cross_domain(%Session{} = sender, target, text, via) do
    row = %{agent_id: sender.agent_id, session_id: sender.id, project_id: sender.project_id}
    # Handoff and status read the shared pair. Only the owner card reads the full target.
    pair = "#{target.sender} to #{target.target}"

    offers = ~w(allow_once allow_session deny)

    open(actor(row), "Held a cross-domain message", %{
      kind: :cross_domain,
      class: nil,
      tool: via,
      digest: target[:digest],
      target: pair,
      payload: %{
        "text" => text,
        "via" => via,
        "to" => target.to,
        "message_id" => Map.get(target, :message_id),
        "sender" => target.sender,
        "sender_session_id" => sender.id,
        "sender_agent_id" => sender.agent_id,
        "sender_domain" => to_string(target.sender_domain),
        "target" => target.target,
        "owner_target" => Map.get(target, :owner_target, target.target),
        "target_project" => Map.get(target, :target_project),
        "crosses_project" => target[:crosses_project] == true,
        "target_session_id" => target.target_session_id,
        "target_agent_id" => target.target_agent_id,
        "target_domain" => to_string(target.target_domain),
        "offers" => offers
      },
      summary: cross_domain_question(target.sender, target.target),
      offers: offers,
      row: row
    })
  end

  @doc """
  Opens a question hold for an agent's question to the owner: one `holds` row
  and one hold pending item in one ledger change by the session's agent.
  `call` carries the harness's `tool`, `tool_use_id`, and `questions`, each
  `%{"id", "header", "question", "options", "multiple", "other",
  "secret"}`, `options` a list of `%{"label", "description"}` (empty for a
  free-text question). The row keeps `request_id`, the harness request the
  answer goes back to. A screen cut short twice opens nothing, as for
  `open_tool/4`.
  """
  @spec open_question(map(), map(), term()) ::
          {:ok, Hold.t()} | {:error, :not_live | {:screen_unfinished, [String.t()], String.t()}}
  def open_question(row, call, request_id) do
    actor = actor(row)

    open(actor, "Asked #{Ontic.Identity.display_name()} a question", %{
      kind: :question,
      class: nil,
      tool: call.tool,
      digest: nil,
      # Update triggers retain the old target and summary, but exclude the payload.
      target: "A question",
      payload:
        %{
          "request_id" => request_id,
          "tool_use_id" => call[:tool_use_id],
          "questions" => call.questions
        }
        |> put_about(row, call.questions),
      summary: "#{Pending.who(actor)} has a question.",
      offers: ~w(answer dismiss),
      row: row
    })
  end

  # The session of the program waits meanwhile, for paths that are only guessed from the words.
  @about_ms to_timeout(second: 2)

  # A path in a question that leads nowhere is only a word of it.
  defp put_about(payload, row, questions) do
    with [_ | _] = named <- About.named(questions),
         %Session{} = session <- Repo.get(Session, row.session_id),
         {about, _missing} = About.attach(session, named, @about_ms),
         [_ | _] = about <- Enum.reject(about, &About.gone?/1) do
      Map.put(payload, "about", about)
    else
      _none -> payload
    end
  end

  @doc "A question hold's questions, in the order the agent asked them."
  @spec questions(Hold.t()) :: [map()]
  def questions(%Hold{kind: :question, payload: payload}),
    do: Enum.filter(List.wrap(payload["questions"]), &is_map/1)

  def questions(_hold), do: []

  @doc """
  Opens a durable, non-blocking `:decision_ask` hold for `decisions.ask`.
  Never expires and never blocks the agent's turn. `answer_decision/4` keeps the
  owner's answer, and `send_answer/2` resolves the hold with a confirmed ontology
  `decision` + `agreement` fact and wakes the asking session/thread.
  """
  @spec open_decision_ask(Ontic.Tools.Context.t() | map(), map()) ::
          {:ok, Hold.t()} | {:error, term()}
  def open_decision_ask(ctx_or_row, attrs) when is_map(attrs) do
    {row, turn} = extract_row_and_turn(ctx_or_row)
    project = attrs[:project]
    project_id = (project && project.id) || row.project_id
    project_slug = project && project.slug
    row = %{row | project_id: project_id}
    actor = {:agent, row.agent_id, row.session_id, turn}

    topic = attrs.topic
    question = attrs.question
    options = attrs.options
    recommendation = attrs[:recommendation]
    impact = attrs[:impact]

    payload =
      %{
        "topic" => topic,
        "question" => question,
        "options" => options,
        "recommendation" => recommendation,
        "impact" => impact,
        "about" => if(attrs[:about] not in [nil, []], do: attrs.about),
        "ticket" => attrs[:ticket],
        "project_id" => project_id,
        "project_slug" => project_slug,
        "turn" => turn
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    open(actor, "Asked #{Ontic.Identity.display_name()} to decide: #{clip(topic, 100)}", %{
      kind: :decision_ask,
      class: nil,
      tool: "decisions.ask",
      digest: nil,
      target: clip("#{topic}: #{question}"),
      payload: payload,
      summary: "#{Pending.who(actor)} asks for a decision on #{clip(topic, 120)}.",
      offers: ~w(decide dismiss),
      row: row
    })
  end

  @doc """
  Opens a durable `:routine_proposal` hold for `routines.propose`.
  One-tap approval via `approve/3` creates the real `Ontic.Schedules.Schedule`
  and wakes the proposing session/thread.

  A map with `"runs" => "command"` is the payload of `routines.propose_command`,
  kept as it is, and its approval creates an `Ontic.CommandRoutines.Routine`. When
  the screen finds a secret in it, no hold opens and the answer is
  `{:error, :secret}`: with the secret replaced, the owner would approve another
  script than the one proposed. Without a verdict the hold opens and says so to the owner.
  """
  @spec open_routine_proposal(Ontic.Tools.Context.t() | map(), map()) ::
          {:ok, Hold.t()} | {:error, term()}
  def open_routine_proposal(ctx_or_row, %{"runs" => "command"} = payload) do
    {row, turn} = extract_row_and_turn(ctx_or_row)
    listener = payload["agent_id"] && Agents.get(payload["agent_id"])
    row = %{row | project_id: (listener && listener.project_id) || row.project_id}
    actor = {:agent, row.agent_id, row.session_id, turn}
    %{"name" => name, "cadence" => cadence} = payload

    open(actor, "Proposed command #{clip(name, 100)}", %{
      kind: :routine_proposal,
      class: nil,
      tool: "routines.propose_command",
      digest: nil,
      target: clip("#{name} (#{cadence})"),
      payload: Map.put(payload, "turn", turn),
      as_given?: true,
      summary: "#{Pending.who(actor)} proposes command #{clip(name, 120)} (#{cadence}).",
      offers: ~w(approve deny),
      row: row
    })
  end

  def open_routine_proposal(ctx_or_row, attrs) when is_map(attrs) do
    {row, turn} = extract_row_and_turn(ctx_or_row)
    target_agent = attrs.target_agent
    project_id = target_agent.project_id || row.project_id
    row = %{row | project_id: project_id}
    actor = {:agent, row.agent_id, row.session_id, turn}

    payload =
      %{
        "name" => attrs.name,
        "prompt" => attrs.prompt,
        "cron" => attrs.cron,
        "cadence" => attrs.cadence,
        "delivery" => attrs.delivery,
        "agent_id" => target_agent.id,
        "agent_slug" => target_agent.slug,
        "agent_name" => target_agent.name,
        "reason" => attrs[:reason],
        "turn" => turn
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    open(actor, "Proposed routine #{clip(attrs.name, 100)}", %{
      kind: :routine_proposal,
      class: nil,
      tool: "routines.propose",
      digest: nil,
      target: clip("#{attrs.name} (#{attrs.cadence})"),
      payload: payload,
      summary:
        "#{Pending.who(actor)} proposes routine #{clip(attrs.name, 120)} (#{attrs.cadence}).",
      offers: ~w(approve deny),
      row: row
    })
  end

  defp extract_row_and_turn(%Ontic.Tools.Context{session: s, agent: a, turn: turn}) do
    {%{agent_id: a.id, session_id: s.id, project_id: s.project_id}, turn}
  end

  defp extract_row_and_turn(%{agent_id: _, session_id: _} = row) do
    turn =
      Map.get_lazy(row, :turn, fn ->
        Repo.one(from t in Turn, where: t.session_id == ^row.session_id, select: max(t.seq)) || 1
      end)

    {Map.put_new(row, :project_id, nil), turn}
  end

  @doc ~s(The question a cross-domain hold asks: "Chief of staff wants to message Triage PM")
  @spec cross_domain_question(Hold.t()) :: String.t()
  def cross_domain_question(%Hold{payload: payload}),
    do: cross_domain_question(payload["sender"], payload["owner_target"] || payload["target"])

  @spec cross_domain_question(String.t(), String.t()) :: String.t()
  def cross_domain_question(sender, target), do: sentence("#{sender} wants to message #{target}")

  @doc """
  What an ask is for, in words: a shell call's program and subcommand ("git
  push"), an MCP call's service and tool words ("Slack post message"), a
  built-in tool's name. The ask object's tray and Home's rows read it.
  """
  @spec ask_words(Hold.t()) :: String.t()
  def ask_words(%Hold{payload: %{"soft_limit" => limit}}),
    do: "#{limit["needed"]} #{limit["label"]} at once"

  def ask_words(%Hold{tool: tool, payload: payload}) do
    input =
      payload["input"] ||
        if(payload["command"], do: %{"command" => payload["command"]}, else: %{})

    Ontic.Activity.call(tool, input).ask
  end

  @hidden_part "A part is hidden because it looks like a secret. It still runs. Open the call in the thread to read it."

  @doc "The line under a held call whose shown text lacks what the secret screen took out, or nil."
  @spec hidden_part(Hold.t()) :: String.t() | nil
  def hidden_part(%Hold{target: target, payload: payload}) do
    shown = Jason.encode!([target, payload["command"], payload["input"]])
    if String.contains?(shown, "[redacted]"), do: @hidden_part
  end

  # An MCP call has no command, so its tool and canonical input stand in:
  # the card, the relay and the approval message then name what it acts on,
  # such as the artifact an exoterm-artifacts delete removes.
  # What a call to one of the program's own servers would send: the tool, then a
  # line for each argument: whom it goes to, the subject, the text, then every other.
  @first ~w(to cc bcc recipient recipients channel channel_id chat_id user attendees
            subject title body text message content)
  defp command(%{own?: true, server: server, mcp_tool: tool, input: input}) do
    lines =
      input
      |> Enum.sort_by(fn {name, _} -> {Enum.find_index(@first, &(&1 == name)) || 99, name} end)
      |> Enum.map(fn
        {name, "" <> text} -> "#{name}: #{text}"
        {name, value} -> "#{name}: #{Normalize.canonical(value)}"
      end)

    Enum.join(["#{tool} on #{server}" | lines], "\n")
  end

  defp command(%{command: nil, tool: tool, input: input}) when map_size(input) == 0, do: tool

  defp command(%{command: nil, tool: tool, input: input}),
    do: "#{tool} #{Normalize.canonical(input)}"

  defp command(%{command: command}), do: command

  defp description(%{"description" => text}) when is_binary(text) and text != "", do: text
  defp description(_input), do: nil

  defp open(actor, reason, attrs) do
    texts = %{
      target: {Hold, :target, attrs.target},
      payload: {Hold, :payload, attrs.payload},
      summary: {Pending.Item, :summary, attrs.summary}
    }

    actor
    |> Ledger.transact(
      reason,
      fn change ->
        row = attrs.row

        if attrs[:as_given?] && change.texts.payload != attrs.payload,
          do: Repo.rollback(:secret)

        unscreened =
          if attrs[:as_given?] && change.unscreened_fields != [],
            do: %{"unscreened" => true},
            else: %{}

        if attrs.kind in [:ask, :question] and
             is_nil(Runtime.Records.lock_live_session(row.session_id)),
           do: Repo.rollback(:not_live)

        if attrs.kind == :cross_domain and not live_participants?(row.session_id, attrs.payload),
          do: Repo.rollback(:not_live)

        Repo.advisory_lock!("holds")
        # Two watch requests can finish screening the same ask concurrently.
        if limit = attrs.payload["soft_limit"] do
          pending =
            from h in Hold,
              where:
                h.status == :pending and h.session_id == ^row.session_id and
                  h.tool == ^attrs.tool and h.digest == ^attrs.digest and
                  h.payload["soft_limit"]["needed"] == ^limit["needed"],
              limit: 1

          if existing = Repo.one(pending), do: Repo.rollback({:pending, existing})
        end

        n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0)) + 1

        hold =
          Repo.insert!(%Hold{
            n: n,
            ref: Hold.ref(n),
            kind: attrs.kind,
            class: attrs.class,
            agent_id: row.agent_id,
            session_id: row.session_id,
            project_id: row.project_id,
            tool: attrs.tool,
            digest: attrs.digest,
            target: change.texts.target,
            payload:
              change.texts.payload |> Map.merge(attrs[:bound] || %{}) |> Map.merge(unscreened)
          })

        Impact.bind_session(:hold, hold.id, hold.session_id)

        Pending.open!(actor, %{
          kind: :hold,
          summary: change.texts.summary,
          refs: %{"hold_id" => hold.id, "hold" => hold.ref, "session_id" => row.session_id},
          offers: attrs.offers,
          project_id: row.project_id,
          agent_id: row.agent_id
        })

        if receipt = attrs[:receipt], do: receipt.(hold)

        {:ok, hold}
      end,
      texts: texts,
      unfinished: if(attrs[:as_given?], do: :flag, else: :refuse)
    )
    |> case do
      {:ok, {_change, hold}} ->
        :ok = stir(hold)
        :ok = Ontic.Attention.LeftWaiting.over_in(hold.session_id, :card)
        {:ok, hold}

      {:error, {:pending, hold}} ->
        {:ok, hold}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Brings back the canonical chat a new hold shows on, the one
  `Ontic.Agents.Presence` counts it toward: a helper's hold is its parent's.
  Whoever opens a hold calls it once the hold commits.
  """
  @spec stir(Hold.t()) :: :ok
  def stir(%Hold{session_id: nil, agent_id: id}),
    do: Agents.stir(%{kind: :chat, thread_id: nil, agent_id: id})

  def stir(%Hold{session_id: id}) do
    case Repo.get(Session, id) do
      %Session{kind: :helper, parent_session_id: parent} = helper when is_binary(parent) ->
        Agents.stir(Repo.get(Session, Session.shown_in(helper)))

      session ->
        Agents.stir(session)
    end
  end

  defp actor(row) do
    turn =
      Repo.one(from t in Turn, where: t.session_id == ^row.session_id, select: max(t.seq)) || 1

    {:agent, row.agent_id, row.session_id, turn}
  end

  defp clip(text, limit \\ 200) do
    text = text |> String.replace(~r/[\s\p{Z}\x{0085}]+/u, " ") |> String.trim()
    if String.length(text) > limit, do: String.slice(text, 0, limit - 1) <> "…", else: text
  end

  ## The one-time allowance

  @doc """
  Uses an approved, unspent allowance with `digest` that the gate `row`'s
  session may spend: `{:ok, hold}` with its use time recorded, or `:none`.
  Of concurrent calls for one allowance exactly one gets it.

  Workers share the worker template and helpers the helper template, so the
  agent alone never says whose approval it was. A worker spends one held on
  its own ticket, a later session on that ticket included. A helper, an
  extractor or an eval spends only its own session's. A project thread's
  chat spends only its thread's, a later session of that thread included.
  The PM's canonical chat spends its agent's canonical chat allowances, and
  the legacy rows that name no session, never a thread's.

  With `own?`, for a call to a server the program has set up itself, only the session that
  asked spends it (ontic.runtime.own_servers.asks).
  """
  @spec use_allowance(map(), String.t(), boolean()) :: {:ok, Hold.t()} | :none
  def use_allowance(row, digest, own? \\ false) do
    whose = if own?, do: {:session, row.session_id}, else: allowance_scope(row)

    unspent =
      from h in Hold,
        left_join: s in Session,
        on: s.id == h.session_id,
        where:
          h.kind == :tool and h.status == :approved and h.digest == ^digest and
            is_nil(h.used_at),
        where: ^spender(whose)

    spend_one(unspent, row.session_id)
  end

  @doc """
  Ends the one-time allowances of the sessions `ids` for the local own server `server`,
  or for all of them, that no call used yet. Those of any other tool stay.
  """
  @spec end_allowances(String.t() | [String.t()], String.t() | :all) :: :ok
  def end_allowances(ids, server \\ :all) do
    whose =
      if server == :all,
        do: dynamic([h], not is_nil(json_text(h.payload, "own_server"))),
        else: dynamic([h], json_text(h.payload, "own_server") == ^server)

    unused =
      from h in Hold,
        where:
          h.session_id in ^List.wrap(ids) and h.kind == :tool and h.status == :approved and
            is_nil(h.used_at),
        where: ^whose

    if Repo.exists?(unused) do
      now = DateTime.utc_now()

      {:ok, _} =
        Ledger.transact({:system, :gate}, "Ended one-time allowances nobody used", fn _change ->
          {:ok, Repo.update_all(unused, set: [used_at: now, result: @ended, updated_at: now])}
        end)
    end

    :ok
  end

  defp spend_one(unspent, session_id) do
    if Repo.exists?(unspent) do
      first =
        from h in unspent,
          order_by: [asc: h.n],
          limit: 1,
          select: h.id

      now = DateTime.utc_now()

      Ledger.transact({:system, :gate}, "Used a one-time allowance", fn _change ->
        if Impact.session(session_id) != :ok, do: Repo.rollback(:spent)

        case Repo.update_all(
               from(h in Hold, where: h.id in subquery(first) and is_nil(h.used_at), select: h),
               set: [used_at: now, updated_at: now]
             ) do
          {1, [hold]} -> {:ok, hold}
          {0, []} -> {:error, :spent}
        end
      end)
      |> case do
        {:ok, {_change, hold}} -> {:ok, hold}
        {:error, :spent} -> :none
      end
    else
      :none
    end
  end

  @doc "Whether a patch approval could be spent now."
  def patch_approved?(check, digest), do: Repo.exists?(patch_approval(check, digest))

  @doc "Spend exactly one patch approval while its receipt is still valid."
  def spend_patch(check, digest) do
    Ledger.transact({:system, :gate}, "Used a patch exception", fn _ ->
      hold = Repo.one(from h in Hold, where: h.id == ^check.hold_id, lock: "FOR UPDATE")
      now = DateTime.utc_now()

      case Repo.update_all(patch_approval(check, digest), set: [used_at: now, updated_at: now]) do
        {1, _} -> {:ok, hold.id}
        _ -> {:error, :invalid_approval}
      end
    end)
  end

  defp patch_approval(check, digest) do
    from h in Hold,
      join: receipt in Ontic.Workers.TruthCheck,
      on: receipt.hold_id == h.id,
      where:
        receipt.id == ^check.id and receipt.expires_at == ^check.expires_at and
          is_nil(receipt.published_at) and h.id == ^check.hold_id and
          h.session_id == ^check.session_id and
          h.agent_id == ^check.agent_id and h.kind == :tool and h.tool == "patch.apply" and
          h.digest == ^digest and h.status == :approved and is_nil(h.used_at) and
          receipt.expires_at > clock_now()
  end

  defp allowance_scope(%{kind: :worker, ticket: "" <> _ = ticket} = row),
    do: {:worker, row.agent_id, ticket}

  defp allowance_scope(%{kind: :chat, thread_id: "" <> thread_id}), do: {:thread, thread_id}
  defp allowance_scope(%{kind: :chat} = row), do: {:chat, row.agent_id}
  defp allowance_scope(row), do: {:session, row.session_id}

  defp spender({:worker, agent_id, ticket}),
    do:
      dynamic(
        [h, s],
        h.agent_id == ^agent_id and s.kind == :worker and s.ticket_ref == ^ticket
      )

  defp spender({:chat, agent_id}),
    do:
      dynamic(
        [h, s],
        h.agent_id == ^agent_id and
          (is_nil(h.session_id) or (s.kind == :chat and is_nil(s.thread_id)))
      )

  defp spender({:thread, thread_id}),
    do: dynamic([h, s], s.kind == :chat and s.thread_id == ^thread_id)

  defp spender({:session, session_id}), do: dynamic([h], h.session_id == ^session_id)

  ## Deciding

  @doc """
  The owner approves a hold. Options: `:via` (`:ontic`, `:mcpd_inbox` or `:slack`)
  and, for an ask or a cross-domain message, `scope: :once` (Allow once,
  the default) or `scope: :session` (Allow for this session, only where an
  ask offers it). On a tool hold that offers it (`thread_server/1`), `scope: :session`
  is Allow in this thread: the server runs without asking until the owner takes it back
  (`Ontic.OwnServers.Allowances`). A workspace limit also offers `scope: :permanent`.
  An ordinary ask
  whose request no longer waits answers `{:error, :decided}`, and one whose
  live session did not answer in time `{:error, :not_live}`, writing nothing.
  During an update, chats and workers return `{:error, :draining}` and keep the hold pending.

  A proposed command also takes `run_now: true` (Approve and run now), which starts
  it once in the proposer's name, so the proposer hears how that run ended. A
  routine that can't be saved any more answers with its changeset or
  `{:refused, text}` and keeps the hold pending.

  A `:note` in `opts` reaches the agent (`tell_note/2`). No program takes words with an
  allow, so for a call that runs now it is the owner's own message right after.
  """
  @spec approve(Ledger.actor(), Hold.t() | String.t(), keyword()) ::
          {:ok, Hold.t()}
          | {:error,
             Ecto.Changeset.t()
             | {:refused, String.t()}
             | :owner_only
             | :not_found
             | :decided
             | :not_offered
             | :not_live
             | :draining}
  def approve(actor, hold, opts \\ []) do
    {note, opts} = Keyword.pop(opts, :note)
    decide(actor, hold, :approved, Words.clean(note), opts)
  end

  @doc "The owner denies a hold, with an optional note the agent reads."
  @spec deny(Ledger.actor(), Hold.t() | String.t(), String.t() | nil, keyword()) ::
          {:ok, Hold.t()} | {:error, :owner_only | :not_found | :decided | :not_live | :draining}
  def deny(actor, hold, note \\ nil, opts \\ []),
    do: decide(actor, hold, :denied, Words.clean(note), opts)

  @doc """
  Sends the agent of `hold` the `note` the owner wrote with their yes, as their own message:
  a running turn takes it at its next step. An agent that is not live gets it as a notice.
  """
  @spec tell_note(Hold.t(), String.t() | nil) :: :ok
  def tell_note(%Hold{session_id: "" <> sid} = hold, "" <> _ = note) do
    session = Repo.get!(Session, sid)
    said = Words.said(note)
    about = "(My note with my yes to #{asked(hold)}, #{hold.ref}.)"
    text = Enum.map_join(Enum.reject([said, about], &is_nil/1), "\n\n", & &1)
    id = "hold-note:" <> hold.id
    files = Attachments.taken(Words.refs(note), Attachments.scope(session))

    with %Thread{} = thread <- Thread.load(thread_slug(session)),
         {:ok, _outcome, _session} <- Delivery.send(thread, id, text, files) do
      :ok
    else
      _no_thread ->
        words = "#{Ontic.Identity.display_name()} writes: #{Words.for_agent(note)}\n\n#{about}"
        Ontic.Holds.Notify.deliver_or_enqueue(sid, words, "hold decision", id)
    end
  end

  def tell_note(_hold, _none), do: :ok

  @doc "The slug of the thread that a session writes in, as /chat/:slug takes it, or nil."
  @spec thread_slug(Session.t()) :: String.t() | nil
  def thread_slug(%Session{kind: :helper, id: id}), do: id
  def thread_slug(%Session{thread_id: "" <> id}), do: id
  def thread_slug(%Session{kind: :worker, ticket_ref: "" <> ticket}), do: ticket

  def thread_slug(%Session{agent_id: id}),
    do: with(%{slug: slug} <- Agents.get(id), do: slug)

  # It stands in the owner's own message, so it holds only what Ontic knows by itself: no word of
  # the command, the change or the target, which the agent wrote.
  defp asked(%Hold{kind: :draft}), do: "your draft"
  defp asked(%Hold{kind: :field_change}), do: "the settings change"
  defp asked(%Hold{kind: :cross_domain}), do: "your message to the other domain"

  defp asked(%Hold{tool: tool}) do
    if is_binary(tool) and tool =~ ~r/\A[\w.:-]{1,80}\z/,
      do: "your #{tool} call",
      else: "your call"
  end

  @doc """
  The owner answers a question hold: `answers` maps each question's id to
  the answers they gave, a list of strings (one for a single choice or a
  typed answer, any number for a pick-any question). The answers reach the
  harness's request first, then the hold settles as answered, keeping the
  answers to every question that is not secret. An answer missing for any
  question is `{:error, :unanswered}`, and a hold that is not a question
  `{:error, :not_offered}`; both write nothing. Options: `:via`.
  """
  @spec answer_question(
          Ledger.actor(),
          Hold.t() | String.t(),
          %{String.t() => [String.t()]},
          keyword()
        ) ::
          {:ok, Hold.t()}
          | {:error,
             :owner_only
             | :not_found
             | :decided
             | :not_offered
             | :not_live
             | :draining
             | :unanswered}
  def answer_question(actor, hold, answers, opts \\ []) when is_map(answers),
    do: decide(actor, hold, :approved, nil, Keyword.put(opts, :answers, clean(answers)))

  @undo_seconds 6

  @doc "How long the owner can take back an answer to a decision, in milliseconds."
  @spec undo_ms() :: pos_integer()
  def undo_ms, do: to_timeout(second: @undo_seconds)

  @doc """
  The owner answers a `:decision_ask` hold (its id, its `"h-..."` ref or the hold).
  The answer is kept with the hold for #{@undo_seconds} seconds, in which
  `take_back_answer/2` opens it again, and then `Ontic.Jobs.DecisionAnswer` sends it
  (ontic.attention.decision_undo). Until then the hold is pending, asks for
  nobody, and its agent hears nothing. The first answer counts: a second one is
  `{:error, :decided}`.

  A `note` goes with the choice. With a blank choice the note is the answer
  (`Ontic.Holds.Words`), and `answer` says so with `"own"`. `:runs` in `opts` names the tap of a
  linked machine that does the steps of the answer itself (`Ontic.Jobs.ThreadAway`).
  """
  @spec answer_decision(Hold.t() | String.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, Hold.t()} | {:error, term()}
  def answer_decision(hold_id, choice, note \\ nil, opts \\ []) do
    actor = Keyword.get(opts, :actor, :owner)

    with :ok <- owner_only(actor),
         %Hold{} = hold <- get(hold_id) || {:error, :not_found},
         :ok <- decision_ask_kind(hold),
         :ok <- pending(hold),
         {choice, note, own?} = Words.answer(choice, note),
         :ok <- DecisionAsk.check(hold, choice || "", note),
         by = with({:owner, id} <- actor, do: id, else: (_owner -> nil)),
         answer =
           compact(%{
             "choice" => choice,
             "note" => note,
             "own" => if(own?, do: true),
             "by" => by,
             "runs" => opts[:runs]
           }),
         :ok <- can_act(actor, hold, answer) do
      open = from h in Hold, where: h.id == ^hold.id, where: ^unanswered(), select: h

      change_answer(actor, "Answered #{hold.ref}", open, answer, from_now(@undo_seconds))
    end
  end

  # An answer that acts is checked at the tap, and the card says why it cannot
  # (ontic.attention.answer_acts). A tap on the wrong machine is told there and not kept, since
  # the card shows on the right one too.
  defp can_act(actor, hold, answer) do
    with %{} = act <- Act.of(hold, answer),
         :ok <- with({:error, why} <- Act.tapped(act, answer), do: {:elsewhere, why}),
         {:error, why} <- Act.check(act) do
      open = from h in Hold, where: h.id == ^hold.id, where: ^unanswered(), select: h
      refuse(actor, hold, open, answer["note"], why)
      {:error, {:refused, why}}
    else
      {:elsewhere, why} -> {:error, {:refused, why}}
      _none_or_ok -> :ok
    end
  end

  defp refuse(actor, hold, query, note, why) do
    answer = compact(%{"note" => note, "why" => why})
    change_answer(actor, "Could not do #{hold.ref}", query, answer, nil)
  end

  # As long as nobody types for this time, the answer goes out.
  @typing_seconds 30

  @doc """
  Adds `words` to the answer the owner gave `hold`, without taking it back. While it can still
  be taken back they go with it, in place of an earlier note, and it waits #{@typing_seconds}
  seconds for more, since the card saves them as they type. With `done?: true` they are finished,
  and only the usual seconds to take it back remain. After that the agent gets what they add as
  one message of its own, once they pause for as long, so none are lost.
  """
  @spec add_words(Ledger.actor(), Hold.t() | String.t(), String.t(), keyword()) ::
          {:ok, Hold.t()} | {:error, term()}
  def add_words(actor, hold_id, words, opts \\ []) do
    note = Words.clean(words)

    with {:ok, hold} <- answered(actor, hold_id),
         :ok <- DecisionAsk.check(hold, hold.answer["choice"], note) do
      answer = compact(Map.put(hold.answer, "note", note))
      at = from_now(if(opts[:done?], do: @undo_seconds, else: @typing_seconds))
      change_answer(actor, "Added a note to #{hold.ref}", kept(hold), answer, at)
    end
    |> case do
      {:error, :decided} -> tell_later(actor, hold_id, note, opts)
      result -> result
    end
  end

  defp answered(actor, hold_id) do
    with :ok <- owner_only(actor),
         %Hold{} = hold <- get(hold_id) || {:error, :not_found},
         :ok <- decision_ask_kind(hold),
         do: if(Hold.answered?(hold), do: {:ok, hold}, else: {:error, :decided})
  end

  # An act that began in the meantime moved the time (`act/3`), and nothing written over it may
  # take that back.
  defp kept(hold) do
    query =
      from h in Hold,
        where: h.id == ^hold.id and h.status == :pending and not is_nil(h.answer_at),
        select: h

    if Act.of(hold, hold.answer),
      do: from(h in query, where: h.answer_at == ^hold.answer_at),
      else: query
  end

  defp from_now(seconds), do: DateTime.add(DateTime.utc_now(), seconds)

  defp tell_later(_actor, _hold_id, nil, _opts), do: {:error, :decided}

  # The card saves the whole field at each pause, so each save takes the place of the last one
  # until they stopped for a while.
  defp tell_later(actor, hold_id, note, opts) do
    with :ok <- owner_only(actor),
         %Hold{status: :approved, session_id: "" <> sid} = hold <- get(hold_id),
         :ok <- DecisionAsk.check(hold, "note", note) do
      if more = Words.later(note, get_in(hold.payload, ["decision", "note"])) do
        topic = hold.payload["topic"] || hold.target || hold.ref
        owner = Ontic.Identity.display_name()

        {:ok, _job} =
          %{
            "hold_note" => hold.id,
            "session_id" => sid,
            "text" =>
              "#{owner} adds to the answer to #{hold.ref} (\"#{topic}\"): #{Words.for_agent(more)}",
            "via" => "decision note",
            "message_id" => "decision-note:" <> Ecto.UUID.generate()
          }
          |> Ontic.Holds.Notify.new(
            schedule_in: if(opts[:done?], do: 1, else: @typing_seconds),
            unique: [period: :infinity, keys: [:hold_note], states: [:scheduled]],
            replace: [scheduled: [:args, :scheduled_at]]
          )
          |> Oban.insert()
      end

      {:ok, hold}
    else
      {:error, _reason} = error -> error
      _none -> {:error, :decided}
    end
  end

  @doc """
  The owner takes back the answer they gave `hold` before it went out: it asks them
  again, with their note still in `answer`, and its agent never hears of it. One
  that is open already stays as it is. After the answer went out it is
  `{:error, :decided}`.
  """
  @spec take_back_answer(Ledger.actor(), Hold.t() | String.t()) ::
          {:ok, Hold.t()} | {:error, term()}
  def take_back_answer(actor, hold_id) do
    with :ok <- owner_only(actor),
         %Hold{} = hold <- get(hold_id) || {:error, :not_found},
         :ok <- decision_ask_kind(hold) do
      cond do
        hold.answer["acts"] ->
          {:error, :decided}

        Hold.answered?(hold) ->
          note = Words.typed(hold.answer)

          change_answer(
            actor,
            "Took back #{hold.ref}",
            kept(hold),
            note && %{"note" => note},
            nil
          )

        hold.status == :pending ->
          {:ok, hold}

        true ->
          {:error, :decided}
      end
    end
  end

  defp change_answer(actor, reason, query, answer, at, send? \\ true) do
    actor
    |> Ledger.transact(reason, fn _change ->
      # An answer ends a snooze, so one that is taken back waits on them at once.
      set = [answer: answer, answer_at: at, snoozed_until: nil, updated_at: DateTime.utc_now()]

      case Repo.update_all(query, set: set) do
        {1, [hold]} ->
          if at && send? do
            {:ok, _job} =
              Oban.insert(Ontic.Jobs.DecisionAnswer.new(%{hold_id: hold.id}, scheduled_at: at))
          end

          {:ok, hold}

        {0, []} ->
          {:error, :decided}
      end
    end)
    |> case do
      {:ok, {_change, hold}} -> {:ok, hold}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Sends the answer kept with decision `id` once its time has come by `now`. In one
  transaction it

    1. writes a confirmed `decision` node and `agreement` fact in `Ontic.Ontology`,
       citing the asking session, turn and question,
    2. approves the hold and settles its pending item with the chosen option,
    3. inserts the `Ontic.Holds.Notify` job that wakes the asking session with the
       confirmed `[[f-...]]` ref.

  So a restart neither loses the answer nor sends it twice. One that was taken back
  or sent is `{:error, :decided}`, and one whose time is still ahead `{:error, :early}`.

  An answer that acts (`Ontic.Cards.Act`) starts first, and is `{:error, :acting}` until it ended.
  One that failed is `{:error, {:refused, why}}`: the card is open again and says why.
  """
  @spec send_answer(String.t(), DateTime.t()) ::
          {:ok, %{hold: Hold.t(), fact: Ontic.Ontology.Fact.t(), node: Ontic.Ontology.Node.t()}}
          | {:error, term()}
  def send_answer(id, now \\ DateTime.utc_now()) do
    with %Hold{} = hold <- get(id) || {:error, :decided},
         true <- Hold.answered?(hold) || {:error, :decided},
         false <- DateTime.after?(hold.answer_at, now) && {:error, :early},
         actor = if(by = hold.answer["by"], do: {:owner, by}, else: :owner),
         {:ok, did} <- act(actor, hold, Act.of(hold, hold.answer)) do
      topic = hold.payload["topic"] || hold.target || hold.ref

      actor
      |> Ledger.transact("Decided #{hold.ref}: #{clip(topic, 100)}", fn change ->
        due =
          from h in Hold,
            where: h.id == ^hold.id and h.status == :pending and h.answer_at <= ^now,
            lock: "FOR UPDATE"

        case Repo.one(due) do
          nil ->
            {:error, :decided}

          locked ->
            settle_answer(change, actor, %{locked | answer: Map.merge(locked.answer, did)})
        end
      end)
      |> case do
        {:ok, {_change, sent}} -> {:ok, sent}
        {:error, _reason} = error -> error
      end
    end
  end

  defp act(_actor, _hold, nil), do: {:ok, %{}}

  # What began is written first, so from here on it cannot be taken back.
  defp act(actor, %Hold{answer: %{"acts" => true}} = hold, act) do
    case Act.stand(act, hold.answer) do
      :going -> {:error, :acting}
      {:done, words, path} -> {:ok, %{"did" => words, "path" => path}}
      {:error, why} -> did_not(actor, hold, why)
    end
  end

  defp act(actor, hold, act) do
    answer = Map.put(hold.answer, "acts", true)
    # The machine that does it has a minute from here to say something.
    answer = if answer["runs"], do: Map.put(answer, "heard", stamp()), else: answer

    with {:ok, begun} <-
           change_answer(
             actor,
             "Began #{hold.ref}",
             kept(hold),
             answer,
             DateTime.utc_now(),
             false
           ) do
      case Act.start(act) do
        :ok -> {:error, :acting}
        {:error, why} -> did_not(actor, begun, why)
      end
    end
  end

  @doc """
  What stands of the tap `run` on `hold`, for the linked machine that does its steps: `:soon` as
  long as it can be taken back, `:go` once it began, and `:none` when it does not count. `told`
  is what that machine says: that it `began`, and the words with which it `ended` or `failed`.
  Only what is new is written, since that machine asks every few seconds.
  """
  @spec act_elsewhere(Hold.t(), String.t(), map()) :: :soon | :go | :none
  def act_elsewhere(%Hold{status: :pending, answer: %{"runs" => run} = answer} = hold, run, told) do
    said =
      for {key, value} <- Map.take(told, ~w(began ended failed)),
          value == true or is_binary(value),
          into: %{},
          do: {key, if(is_binary(value), do: String.slice(value, 0, 500), else: value)}

    more = Map.merge(answer, said)

    cond do
      answer["acts"] != true -> :soon
      more == answer or keep_said(hold, Map.put(more, "heard", stamp())) -> :go
      # It changed in this moment, so that machine asks again.
      true -> :soon
    end
  end

  def act_elsewhere(_hold, _run, _told), do: :none

  defp keep_said(hold, answer) do
    actor = if(by = answer["by"], do: {:owner, by}, else: :owner)
    reason = "Went on with #{hold.ref}"
    match?({:ok, _}, change_answer(actor, reason, kept(hold), answer, hold.answer_at, false))
  end

  defp stamp, do: DateTime.to_iso8601(DateTime.utc_now())

  defp did_not(actor, hold, why) do
    with {:ok, _open} <- refuse(actor, hold, kept(hold), hold.answer["note"], why),
         do: {:error, {:refused, why}}
  end

  defp settle_answer(change, actor, %Hold{answer: %{"choice" => choice} = answer} = hold) do
    note = answer["note"]

    with {:ok, %{node: node, fact: fact}} <-
           DecisionAsk.record_in_tx!(change, actor, hold, choice, note) do
      decision =
        compact(%{
          "choice" => choice,
          "note" => note,
          "own" => answer["own"],
          "did" => answer["did"],
          "path" => answer["path"],
          "fact_ref" => fact.ref,
          "fact_id" => fact.id,
          "node_id" => node.id
        })

      said = Words.said(note)

      decided =
        if said,
          do: "#{String.trim_trailing(choice, ".")}. Note: #{String.trim_trailing(said, ".")}",
          else: choice

      summary = "Decided: #{decided} ([[#{fact.ref}]])."

      decided =
        hold
        |> Ecto.Changeset.change(
          status: :approved,
          decided_via: :ontic,
          result: summary,
          payload: Map.put(hold.payload || %{}, "decision", decision),
          answer: nil,
          answer_at: nil,
          updated_at: DateTime.utc_now()
        )
        |> Repo.update!()

      for item <- Pending.open_for(:hold, "hold_id", hold.id),
          do: Pending.settle!(change, item, summary)

      Tickets.decided!(decided)
      tell_asker(decided, answer, fact.ref)
      {:ok, %{hold: decided, fact: fact, node: node}}
    end
  end

  # Open, with no answer on its way out.
  defp unanswered, do: dynamic([h], h.status == :pending and is_nil(h.answer_at))

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  @doc """
  The agent of `ctx` takes back a decision ask of its own: the hold reads
  withdrawn, its pending item settles in the same change, and nothing wakes
  the agent. Its own is one its thread asked, in this session or an earlier
  one; an ask of another thread is not, even of the same agent. A hold already
  decided, or whose answer is on its way out, stays as it is and answers
  `{:already, hold}`.
  """
  @spec withdraw_decision(Ontic.Tools.Context.t(), String.t()) ::
          {:ok, Hold.t()} | {:already, Hold.t()} | {:error, :not_found}
  def withdraw_decision(%Ontic.Tools.Context{session: session, agent: agent} = ctx, ref) do
    asker =
      allowance_scope(%{
        kind: session.kind,
        ticket: session.ticket_ref,
        thread_id: session.thread_id,
        agent_id: agent.id,
        session_id: session.id
      })

    own =
      from h in Hold,
        left_join: s in Session,
        on: s.id == h.session_id,
        where: h.ref == ^ref and h.kind == :decision_ask,
        where: ^spender(asker)

    case Repo.one(own) do
      nil -> {:error, :not_found}
      %Hold{status: :pending, answer_at: nil} = hold -> write_withdraw(ctx, hold)
      hold -> {:already, hold}
    end
  end

  @doc """
  Settles each open decision whose answers would only do what came about some other way, such as
  an update of machines that run that build by now (`Ontic.Cards.Act.done/1`). It counts as no
  answer of the owner: nothing is recorded as agreed, and its agent hears who settled it.
  """
  @spec settle_done() :: [Hold.t()]
  def settle_done do
    open = from h in Hold, where: h.kind == :decision_ask, where: ^unanswered()

    for hold <- Repo.all(open),
        {:done, words} <- [Act.done(hold)],
        receipt = Hold.by_ontic(words),
        tell = &tell_settled(&1, words),
        {:ok, settled} <- [close(hold, {:system, :updates}, "Settled", receipt, tell)],
        do: settled
  end

  defp tell_settled(%Hold{session_id: nil}, _words), do: :ok

  defp tell_settled(hold, words) do
    owner = Ontic.Identity.display_name()

    text =
      "Decision #{hold.ref} for \"#{hold.payload["topic"] || hold.target || hold.ref}\" was settled by Ontic, " <>
        "not by #{owner}: #{words} The card is gone. #{owner} picked none of the options and said nothing."

    {:ok, _job} =
      Oban.insert(
        Ontic.Holds.Notify.new(%{
          "session_id" => hold.session_id,
          "text" => text,
          "via" => "decision settled",
          "message_id" => "decision-settled:" <> hold.id
        })
      )

    :ok
  end

  defp write_withdraw(ctx, hold),
    do: close(hold, ctx.actor, "Withdrew", "Withdrawn by #{ctx.agent.name}.")

  defp close(hold, actor, did, receipt, tell \\ fn _hold -> :ok end) do
    # Ontic's own words, as for a draft: the reason is not screened.
    actor
    |> Ledger.transact(
      "#{did} #{hold.ref}",
      fn change ->
        pending = from h in Hold, where: h.id == ^hold.id, where: ^unanswered(), select: h

        case Repo.update_all(pending,
               set: [status: :withdrawn, result: receipt, updated_at: DateTime.utc_now()]
             ) do
          {1, [withdrawn]} ->
            for item <- Pending.open_for(:hold, "hold_id", hold.id),
                do: Pending.settle!(change, item, receipt)

            :ok = tell.(withdrawn)
            {:ok, withdrawn}

          {0, []} ->
            {:error, :decided}
        end
      end,
      screen_reason: false
    )
    |> case do
      {:ok, {_change, withdrawn}} -> {:ok, withdrawn}
      {:error, :decided} -> {:already, Repo.get!(Hold, hold.id)}
    end
  end

  defp decision_ask_kind(%Hold{kind: :decision_ask}), do: :ok
  defp decision_ask_kind(_hold), do: {:error, :not_offered}

  defp tell_asker(%Hold{session_id: nil}, _answer, _ref), do: :ok

  defp tell_asker(%Hold{} = hold, %{"choice" => choice} = answer, fact_ref) do
    topic = hold.payload["topic"] || hold.target || hold.ref
    owner = Ontic.Identity.display_name()
    note = Words.for_agent(answer["note"])

    said =
      cond do
        answer["own"] && note -> "in their own words, none of your options: #{choice}\n#{note}\n"
        answer["own"] -> "in their own words, none of your options: #{choice}\n"
        note -> "#{choice}. Note: #{note} "
        true -> "#{choice}. "
      end

    text =
      "Decision #{hold.ref} answered by #{owner} for \"#{topic}\": #{said}" <>
        if(answer["did"], do: "Ontic did it: #{answer["did"]} ", else: "") <>
        "Recorded as confirmed agreement [[#{fact_ref}]]." <> still_open(answer, owner)

    {:ok, _job} =
      Oban.insert(
        Ontic.Holds.Notify.new(%{
          "session_id" => hold.session_id,
          "text" => text,
          "via" => "decision answered",
          "message_id" => "decision-answer:" <> hold.id
        })
      )

    :ok
  end

  # Own words can be a question back, and the card is gone with them.
  # copy: agent
  defp still_open(%{"own" => true}, owner) do
    " This closed the card. If your question is still open, for example because #{owner} asked " <>
      "something back, answer that and open a new card with `decisions_ask`."
  end

  defp still_open(_answer, _owner), do: ""

  @doc """
  The owner dismisses a question hold: the harness's request is refused with
  "the owner dismissed the question." and the hold settles as dismissed. A `:note` in
  `opts` goes with it. Codex takes no words with a dismissal, so there it goes as a message
  right after.
  """
  @spec dismiss_question(Ledger.actor(), Hold.t() | String.t(), keyword()) ::
          {:ok, Hold.t()} | {:error, :owner_only | :not_found | :decided | :not_live | :draining}
  def dismiss_question(actor, hold, opts \\ []),
    do: decide(actor, hold, :denied, Words.clean(opts[:note]), Keyword.delete(opts, :note))

  defp dismissed_text, do: "#{Ontic.Identity.display_name()} dismissed the question."

  # Each answer trimmed, blanks dropped.
  defp clean(answers) do
    Map.new(answers, fn {id, given} ->
      {to_string(id),
       given
       |> List.wrap()
       |> Enum.map(&(&1 |> to_string() |> String.trim() |> Words.for_agent()))
       |> Enum.reject(&(&1 == ""))}
    end)
  end

  defp decide(actor, hold, status, note, opts) do
    with :ok <- owner_only(actor),
         %Hold{} = hold <- get(hold) || {:error, :not_found},
         :ok <- pending(hold),
         :ok <- offered(hold, status, opts),
         :ok <- permanent_scope(hold, status, opts[:scope]),
         persist = fn ->
           Ledger.transact(actor, reason(hold, status), &write(&1, hold, status, note, opts))
         end,
         {:ok, {_change, hold}} <-
           reach_harness(hold, status, Words.for_agent(note), opts, persist) do
      # Outside the transaction, since it starts agents and waits for them. Its job was written
      # inside, so a stop in between loses nothing.
      if tell(hold, status, note, opts) == :ok, do: HoldDecided.told(hold.id)
      {:ok, hold}
    end
  end

  defp tell(hold, status, note, opts) do
    told = after_decision(hold, status, Words.for_agent(note), opts)
    if status == :approved and not in_notice?(hold), do: tell_note(hold, note)
    if match?({:error, _why}, told), do: told, else: :ok
  end

  @doc "Tells the agent of hold `id` the decision that it may not have heard (`Ontic.Jobs.HoldDecided`)."
  @spec tell_again(String.t(), :approved | :denied, String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def tell_again(id, status, note, opts) do
    case get(id) do
      %Hold{} = hold -> tell(hold, status, note, opts)
      nil -> :ok
    end
  end

  # Whose decision reaches the agent as a message anyway, which then holds the note.
  defp in_notice?(%Hold{kind: kind}) when kind in [:tool, :routine_proposal], do: true
  defp in_notice?(%Hold{payload: %{"soft_limit" => _}}), do: true
  defp in_notice?(_hold), do: false

  ## Snooze (ontic.attention.req.snooze)

  @doc """
  The owner puts the open holds `refs` away until `until`: they leave every list
  and count, and `Ontic.Jobs.SnoozeWake` brings them back. They stay open and
  their agents hear nothing. Answers how many it put away.
  """
  @spec snooze(Ledger.actor(), [String.t()], DateTime.t()) ::
          {:ok, pos_integer()} | {:error, :owner_only | :past | :decided}
  def snooze(actor, refs, %DateTime{} = until) do
    # A pick at 9 AM carries whole seconds; the column keeps microseconds.
    until = %{until | microsecond: {elem(until.microsecond, 0), 6}}

    with :ok <- owner_only(actor),
         true <- DateTime.after?(until, DateTime.utc_now()) || {:error, :past} do
      put_snooze(actor, "Snoozed", from(h in Hold, where: h.ref in ^refs), until)
    end
  end

  @doc "The owner brings the snoozed holds `refs` back now."
  @spec unsnooze(Ledger.actor(), [String.t()]) ::
          {:ok, pos_integer()} | {:error, :owner_only | :decided}
  def unsnooze(actor, refs) do
    with :ok <- owner_only(actor) do
      snoozed = from h in Hold, where: h.ref in ^refs and not is_nil(h.snoozed_until)
      put_snooze(actor, "Brought back", snoozed, nil)
    end
  end

  @doc "Brings hold `id` back when its snooze is over by `now`. One snoozed again stays away."
  @spec wake_due(String.t(), DateTime.t()) :: :ok | {:error, term()}
  def wake_due(id, now \\ DateTime.utc_now()) do
    due = from h in Hold, where: h.id == ^id and h.snoozed_until <= ^now

    case put_snooze({:system, :snooze}, "Brought back", due, nil) do
      {:ok, _woken} -> :ok
      {:error, :decided} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp put_snooze(actor, verb, query, until) do
    open = from h in query, where: ^Hold.waiting(), where: is_nil(h.answer_at), select: h

    actor
    |> Ledger.transact(verb <> " what waits", fn _change ->
      case Repo.update_all(open, set: [snoozed_until: until]) do
        {0, []} ->
          {:error, :decided}

        {n, holds} ->
          for %{id: id} <- holds, until != nil do
            {:ok, _job} =
              Oban.insert(Ontic.Jobs.SnoozeWake.new(%{hold_id: id}, scheduled_at: until))
          end

          {:ok, n}
      end
    end)
    |> case do
      {:ok, {_change, n}} -> {:ok, n}
      {:error, _reason} = error -> error
    end
  end

  defp owner_only(:owner), do: :ok
  defp owner_only({:owner, _id}), do: :ok
  defp owner_only(_actor), do: {:error, :owner_only}

  defp pending(%Hold{status: :pending, answer_at: nil}), do: :ok
  defp pending(_hold), do: {:error, :decided}

  defp permanent_scope(
         %Hold{kind: :ask, payload: %{"soft_limit" => _, "offers" => offers}},
         :approved,
         :permanent
       ),
       do: if("raise_limit" in offers, do: :ok, else: {:error, :not_offered})

  defp permanent_scope(_, _, :permanent), do: {:error, :not_offered}
  defp permanent_scope(_, _, _), do: :ok

  defp offered(%Hold{kind: :ask, payload: payload}, :approved, opts) do
    if opts[:scope] == :session and "allow_session" not in (payload["offers"] || []),
      do: {:error, :not_offered},
      else: :ok
  end

  defp offered(%Hold{kind: :question} = hold, :approved, opts) do
    case opts[:answers] do
      %{} = answers ->
        if Enum.all?(questions(hold), &(Map.get(answers, &1["id"], []) != [])),
          do: :ok,
          else: {:error, :unanswered}

      nil ->
        {:error, :not_offered}
    end
  end

  defp offered(%Hold{kind: :decision_ask}, :approved, _opts), do: {:error, :not_offered}

  defp offered(%Hold{kind: :tool} = hold, :approved, opts) do
    cond do
      opts[:answers] -> {:error, :not_offered}
      opts[:scope] != :session -> :ok
      is_nil(thread_server(hold)) -> {:error, :not_offered}
      is_nil(Rows.get(hold.session_id)) -> {:error, {:refused, @session_over}}
      true -> :ok
    end
  end

  defp offered(_hold, _status, opts),
    do: if(opts[:answers], do: {:error, :not_offered}, else: :ok)

  defp reach_harness(%Hold{kind: :ask, payload: %{"soft_limit" => _}}, _, _, _, persist),
    do: persist.()

  # An ask's answer goes to the harness request first, so a hold never reads
  # allowed for a call nothing was told to run. A request whose turn ended
  # was withdrawn then; one whose session is gone settles now.
  defp reach_harness(%Hold{kind: :ask} = hold, status, note, opts, persist) do
    {decision, words} = if status == :approved, do: {:allow, nil}, else: {:deny, note}

    answer_waiting(hold, decision, words, fn ->
      with {:ok, _} = result <- persist.() do
        if status == :approved and opts[:scope] == :session,
          do: Rows.allow_session!(hold.session_id, hold.payload["session_key"])

        result
      end
    end)
  end

  # A question's answers, or its dismissal, go to the harness request the
  # same way, before anything is written.
  defp reach_harness(%Hold{kind: :question} = hold, :approved, _note, opts, persist),
    do: answer_waiting(hold, {:answers, opts[:answers]}, nil, persist)

  defp reach_harness(%Hold{kind: :question} = hold, :denied, note, _opts, persist) do
    words = if note, do: " They wrote: #{note}", else: ""
    answer_waiting(hold, :deny, dismissed_text() <> words, persist)
  end

  # Allow in this thread is written with the decision (`write/5`), and the gate hears of it
  # once both stand.
  defp reach_harness(%Hold{kind: :tool} = hold, status, _note, opts, persist) do
    with {:ok, _} = result <- persist.() do
      if in_thread?(hold, status, opts), do: Allowances.granted(hold)
      result
    end
  end

  defp reach_harness(_hold, _status, _note, _opts, persist), do: persist.()

  defp answer_waiting(hold, decision, note, persist) do
    case Runtime.answer_waiting(
           hold.session_id,
           hold.payload["request_id"],
           decision,
           note,
           persist
         ) do
      {:error, :not_live} ->
        if Runtime.whereis(hold.session_id) == nil do
          Asks.settle([hold.session_id])
          {:error, :decided}
        else
          {:error, :not_live}
        end

      {:error, :not_pending} ->
        {:error, :decided}

      result ->
        result
    end
  end

  defp reason(%Hold{kind: :question} = hold, :approved), do: "Answered #{hold.ref}"
  defp reason(%Hold{kind: :question} = hold, :denied), do: "Dismissed #{hold.ref}"
  defp reason(%Hold{kind: :decision_ask} = hold, :denied), do: "Dismissed decision #{hold.ref}"

  defp reason(%Hold{kind: :routine_proposal} = hold, :approved),
    do: "Approved routine #{hold.ref}"

  defp reason(%Hold{kind: :routine_proposal} = hold, :denied), do: "Denied routine #{hold.ref}"
  defp reason(hold, :approved), do: "Approved #{hold.ref}"
  defp reason(hold, :denied), do: "Denied #{hold.ref}"

  # The caller holds the session row. Follow the spend order of receipt,
  # then hold, and read the clock after any lock wait.
  @doc false
  def lock_patch_notice!(session_id, hold_id) do
    with {:ok, id} <- Ecto.UUID.cast(hold_id),
         %{} <-
           Repo.one(
             from t in Ontic.Workers.TruthCheck,
               where: t.hold_id == ^id and t.session_id == ^session_id,
               lock: "FOR UPDATE"
           ),
         %Hold{tool: "patch.apply", status: :approved, used_at: nil} = hold <-
           Repo.one(
             from h in Hold,
               where: h.id == ^id and h.session_id == ^session_id,
               lock: "FOR UPDATE"
           ) do
      if patch_notice_live?(hold), do: hold
    else
      _ -> nil
    end
  end

  @doc false
  def patch_notice_live?(hold), do: Repo.exists?(live_patch(hold))

  defp live_patch(hold) do
    from t in Ontic.Workers.TruthCheck,
      join: s in Session,
      on: s.id == t.session_id,
      where:
        t.hold_id == ^hold.id and t.session_id == ^hold.session_id and
          t.agent_id == ^hold.agent_id and s.agent_id == t.agent_id and
          s.kind == :worker and s.status != :ended and s.worktree == t.worktree and
          is_nil(t.published_at) and t.expires_at > clock_now(),
      select: t.hold_id
  end

  # Include the requester's decision key before Impact rechecks the session.
  defp lock_change!(
         %Hold{kind: :field_change, payload: payload, session_id: session_id},
         :approved
       ) do
    case payload do
      %{"table" => "profile_domains", "harness" => h, "profile" => name} ->
        Ontic.Domains.lock_mapping!(h, name)

      %{"table" => "projects", "id" => id} ->
        requester =
          session_id &&
            Repo.one(from s in Session, where: s.id == ^session_id, select: s.project_id)

        Ontic.Ontology.lock_decision_domains!(id, [requester])
    end
  end

  defp lock_change!(_, _), do: :ok

  defp write(change, hold, status, note, opts) do
    lock_change!(hold, status)
    pending = from h in Hold, where: h.id == ^hold.id, where: ^unanswered(), select: h

    with :ok <-
           if(status == :approved, do: Impact.session(hold.session_id), else: :ok),
         {:ok, eligible} <- eligible_hold(hold, status, pending),
         {:ok, decided} <- persist_decision(change, hold, status, note, opts, eligible),
         :ok <- apply_limit(change, decided, opts[:scope]),
         :ok <- if(in_thread?(hold, status, opts), do: Allowances.grant(hold), else: :ok) do
      # Session end must still wait on the participant locks from eligible_hold.
      if decided.kind == :cross_domain and status == :approved and opts[:scope] == :session,
        do: Rows.allow_cross_domain!(decided.session_id, target_domain(decided))

      if decided.session_id, do: HoldDecided.enqueue(decided, status, note, opts)
      {:ok, decided}
    end
  end

  defp in_thread?(%Hold{kind: :tool}, :approved, opts), do: opts[:scope] == :session
  defp in_thread?(_hold, _status, _opts), do: false

  defp apply_limit(
         change,
         %Hold{status: :approved, payload: %{"soft_limit" => limit}},
         :permanent
       ),
       do: Ontic.Settings.raise_limit(change, limit["setting"], limit["needed"])

  defp apply_limit(_, _, _), do: :ok

  defp live_participants?(sender, payload) do
    [sender, payload["target_session_id"]]
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
    |> Enum.all?(&Runtime.Records.lock_live_session/1)
  end

  defp eligible_hold(%Hold{kind: :cross_domain} = hold, _, pending) do
    if live_participants?(hold.session_id, hold.payload),
      do: {:ok, pending},
      else: {:error, :not_live}
  end

  defp eligible_hold(%Hold{tool: "patch.apply"} = hold, :approved, pending) do
    cond do
      is_nil(Runtime.Records.lock_live_session(hold.session_id)) -> {:error, :not_live}
      is_nil(Repo.one(from h in pending, lock: "FOR UPDATE")) -> {:error, :decided}
      true -> {:ok, from(h in pending, where: h.id in subquery(live_patch(hold)))}
    end
  end

  defp eligible_hold(_, _, pending), do: {:ok, pending}

  defp persist_decision(change, hold, status, note, opts, eligible) do
    now = DateTime.utc_now()

    with {:ok, extra_sets, summary} <- maybe_create_routine(hold, status, note, opts) do
      case Repo.update_all(
             eligible,
             set:
               [
                 status: status,
                 decided_via: Keyword.get(opts, :via, :ontic),
                 result: summary,
                 updated_at: now
               ] ++
                 kept_answers(hold, opts) ++
                 kept_note(status, note) ++ spent(hold, status, opts, now) ++ extra_sets
           ) do
        {1, [decided]} ->
          if status == :approved and decided.kind == :field_change,
            do: apply_change!(decided.payload, change.id)

          for item <- Pending.open_for(:hold, "hold_id", hold.id),
              do: Pending.settle!(change, item, summary)

          Tickets.decided!(decided, note)
          {:ok, decided}

        {0, []} when hold.tool == "patch.apply" and status == :approved ->
          {:error, :not_live}

        {0, []} ->
          {:error, :decided}
      end
    end
  end

  # The proposal was screened when its hold opened. A scan here would hold the
  # ledger's write transaction, and SQLite has one writer.
  defp maybe_create_routine(
         %Hold{kind: :routine_proposal, payload: %{"runs" => "command"} = payload} = hold,
         :approved,
         _note,
         _opts
       ) do
    attrs =
      Map.take(
        payload,
        ~w(name script folder environment cron time_limit_minutes retries retry_minutes
           agent_id instruction delivery domain)
      )

    with {:ok, routine} <-
           CommandRoutines.create(attrs, proposed_by: hold.agent_id, allow_secret: true) do
      {:ok, [payload: created(payload, "routine_id", routine)],
       "Approved. Created routine \"#{routine.name}\"."}
    end
  end

  defp maybe_create_routine(
         %Hold{kind: :routine_proposal, payload: payload},
         :approved,
         _note,
         _opts
       ) do
    attrs = %{
      "name" => payload["name"],
      "prompt" => payload["prompt"],
      "agent_id" => payload["agent_id"],
      "cron" => payload["cron"],
      "delivery" => payload["delivery"] || "own_thread"
    }

    case Schedules.create(attrs, DateTime.utc_now(), allow_secret: true) do
      {:ok, schedule} ->
        summary = "Approved. Created routine \"#{schedule.name}\"."
        {:ok, [payload: created(payload, "schedule_id", schedule)], summary}

      {:error, _reason} = error ->
        error
    end
  end

  defp maybe_create_routine(hold, status, note, opts),
    do: {:ok, [], result(hold, status, note, opts)}

  defp created(payload, key, %{id: id, next_run_at: next}) do
    Map.merge(payload, %{key => id, "next_run_at" => next && DateTime.to_iso8601(next)})
  end

  defp kept_answers(%Hold{kind: :ask, payload: %{"soft_limit" => _} = payload}, opts),
    do: [payload: Map.put(payload, "scope", to_string(opts[:scope] || :once))]

  # A question keeps the answers to its questions that are not secret.
  defp kept_answers(%Hold{kind: :question} = hold, opts) do
    case opts[:answers] do
      %{} = answers ->
        secret = for %{"secret" => true, "id" => id} <- questions(hold), do: id
        [payload: Map.put(hold.payload, "answers", Map.drop(answers, secret))]

      nil ->
        []
    end
  end

  defp kept_answers(_hold, _opts), do: []

  # The receipt shows what they wrote with their yes. A No has it in its result.
  defp kept_note(:approved, "" <> _ = note), do: [answer: %{"note" => note}]
  defp kept_note(_status, _note), do: []

  # Allow in this thread lets the call run by itself. A one-time allowance beside it
  # would still count after the owner took that back.
  defp spent(%Hold{kind: :tool}, :approved, opts, now),
    do: if(opts[:scope] == :session, do: [used_at: now], else: [])

  defp spent(_hold, _status, _opts, _now), do: []

  defp result(%Hold{kind: :question}, :approved, _note, _opts), do: "Answered."
  defp result(%Hold{kind: :question}, :denied, nil, _opts), do: "Dismissed."

  defp result(%Hold{kind: :question}, :denied, note, _opts),
    do: "Dismissed: #{Words.said(note) || "with an attachment"}"

  defp result(%Hold{payload: %{"soft_limit" => _}}, :approved, _, opts) do
    case opts[:scope] do
      :permanent -> "Allowed and saved the workspace limit."
      :session -> "Allowed for this session."
      _ -> "Allowed once."
    end
  end

  defp result(%Hold{kind: kind}, :approved, _note, opts) when kind in [:ask, :cross_domain],
    do: if(opts[:scope] == :session, do: "Allowed for this session.", else: "Allowed once.")

  # The receipt adds the decision's time after the last sentence, so the
  # approval comes last: "The agent can run it once. Approved at 09:12."
  defp result(%Hold{kind: :tool}, :approved, _note, opts),
    do:
      if(opts[:scope] == :session,
        do: @in_thread,
        else: "The agent can run it once. Approved."
      )

  defp result(_hold, :approved, _note, _opts), do: "Approved."
  defp result(_hold, :denied, nil, _opts), do: "Denied."

  defp result(_hold, :denied, note, _opts),
    do: "Denied (#{note |> Words.shown() |> String.trim_trailing(".")})."

  # The held field change, applied in the decision's ledger change.
  defp apply_change!(
         %{
           "table" => "profile_domains",
           "harness" => harness,
           "profile" => name,
           "to" => to
         },
         _change_id
       ) do
    Ontic.Domains.apply_mapping!(
      String.to_existing_atom(harness),
      name,
      String.to_existing_atom(to)
    )
  end

  defp apply_change!(
         %{"table" => "projects", "id" => id, "field" => "domain", "to" => to},
         _change_id
       ) do
    domain = String.to_existing_atom(to)

    project =
      Project
      |> Repo.get!(id)
      |> Ecto.Changeset.change(domain: domain)
      |> Project.leave_space()
      |> Repo.update!()

    :ok = Projects.sync_node_domains(project)
    Impact.project_changed(project)
    project
  end

  defp after_decision(%Hold{kind: :ask, payload: %{"soft_limit" => _}} = hold, status, note, _) do
    text =
      if status == :approved,
        do:
          with_note(
            "Approved #{hold.tool} (#{hold.ref}). Retry once with the same arguments and approval set to #{hold.ref}.",
            note
          ),
        else: message(hold, :denied, note)

    id = "helper-limit:" <> hold.id

    case Runtime.send_system(hold.session_id, text, "hold decision", id) do
      :ok ->
        :ok

      {:error, :not_live} ->
        case Repo.get(Session, hold.session_id) do
          %Session{kind: kind} = session when kind in [:chat, :worker] ->
            Ontic.Holds.Notify.deliver_or_enqueue(session.id, text, "hold decision", id)

          %Session{status: sess_status} when sess_status != :ended ->
            Inbox.put(hold.session_id, %{
              message_id: id,
              by: :system,
              from: %{via: "hold decision"},
              text: text
            })

          _ended_or_missing ->
            :ok
        end
    end
  end

  # A patch exception is valid only for the original worker. Wake a dormant
  # worker row if needed, but never start a fresh replacement session.
  defp after_decision(%Hold{kind: :tool, tool: "patch.apply"} = hold, status, note, _) do
    if Repo.exists?(live_patch(hold)) do
      text = message(hold, status, note)
      msg_id = if status == :approved, do: "patch-approval:" <> hold.id, else: nil

      result =
        if msg_id,
          do: Runtime.send_system(hold.session_id, text, "hold decision", msg_id),
          else: Runtime.send_system(hold.session_id, text, "hold decision")

      case result do
        :ok ->
          :ok

        {:error, :not_live} ->
          case Repo.get(Session, hold.session_id) do
            %Session{status: sess_status} = session when sess_status != :ended ->
              case Runtime.wake_for_message(session) do
                {:ok, woken_id} when woken_id == session.id ->
                  send_patch_notice(woken_id, text, msg_id)

                _ ->
                  if Runtime.whereis(session.id) != nil do
                    send_patch_notice(session.id, text, msg_id)
                  else
                    queue_patch_notice_if_open(session.id, text, msg_id)
                  end
              end

            _ ->
              :ok
          end

        other ->
          other
      end
    end
  end

  defp after_decision(%Hold{kind: :tool} = hold, status, note, _opts),
    do: deliver(hold, message(hold, status, note))

  # A tool retry spends its approval itself. Its address is not a chat recipient.
  defp after_decision(%Hold{kind: :cross_domain, digest: digest} = hold, :approved, _, _opts)
       when is_binary(digest) do
    if session = Repo.get(Session, hold.session_id), do: Ontic.Domains.Crossing.agreed!(session)
    deliver(hold, "Approved #{hold.tool} (#{hold.ref}). Retry the same call.")
  end

  # An allowed message goes on now, so the sender never retries it; one
  # that cannot arrive any more, and a denied one, reach the sender instead.
  defp after_decision(%Hold{kind: :cross_domain} = hold, :approved, _note, _opts) do
    case Messages.deliver_approved(hold) do
      {:ok, _answer} ->
        :ok

      {:error, :sender_ended} ->
        :ok

      {:error, reason} ->
        deliver(
          hold,
          "#{Ontic.Identity.display_name()} allowed your message to #{hold.payload["target"]} (hold #{hold.ref}), " <>
            "but it could not be delivered: #{String.trim_trailing(reason, ".")}."
        )
    end
  end

  defp after_decision(%Hold{kind: :cross_domain} = hold, :denied, note, _opts) do
    :ok = Messages.deny_remote(hold)

    because =
      if is_binary(note) and String.trim(note) != "",
        do: ": #{String.trim_trailing(String.trim(note), ".")}.",
        else: "."

    deliver(
      hold,
      "#{Ontic.Identity.display_name()} denied your message to #{hold.payload["target"]} (hold #{hold.ref}), " <>
        "so it was not delivered#{because}"
    )
  end

  # A program that refuses a question without a reason hears the words as a message.
  defp after_decision(
         %Hold{kind: :question, session_id: "" <> sid} = hold,
         :denied,
         "" <> note,
         _
       ) do
    with %Session{harness: harness} when harness != :claude <- Repo.get(Session, sid) do
      owner = Ontic.Identity.display_name()
      deliver(hold, "#{owner} dismissed your question (#{hold.ref}): #{note}")
    end
  end

  defp after_decision(%Hold{kind: :decision_ask, session_id: sid} = hold, :denied, note, _opts)
       when is_binary(sid) do
    topic = hold.payload["topic"] || hold.target || hold.ref
    owner = Ontic.Identity.display_name()

    because =
      if is_binary(note) and String.trim(note) != "",
        do: ": #{note |> String.trim() |> String.trim_trailing(".")}.",
        else: "."

    text = "Decision ask #{hold.ref} (\"#{topic}\") was dismissed by #{owner}#{because}"

    Ontic.Holds.Notify.deliver_or_enqueue(
      sid,
      text,
      "decision dismissed",
      "decision-dismiss:" <> hold.id
    )
  end

  defp after_decision(
         %Hold{kind: :routine_proposal, session_id: sid, payload: payload} = hold,
         :approved,
         note,
         opts
       )
       when is_binary(sid) do
    owner = Ontic.Identity.display_name()
    name = payload["name"] || hold.target || hold.ref
    cadence = payload["cadence"] || payload["cron"] || ""
    schedule_id = payload["schedule_id"] || payload["routine_id"]
    next_run = payload["next_run_at"]

    next_clause = if is_binary(next_run), do: " Next run at #{next_run}.", else: ""
    id_clause = if is_binary(schedule_id), do: " (routine #{schedule_id})", else: ""

    text =
      "Routine proposal #{hold.ref} (\"#{name}\", #{cadence}) was approved by #{owner}#{id_clause}.#{next_clause}" <>
        first_run(hold, opts[:run_now])

    text = with_note(text, note)

    Ontic.Holds.Notify.deliver_or_enqueue(
      sid,
      text,
      "routine approved",
      "routine-approved:" <> hold.id
    )
  end

  defp after_decision(
         %Hold{kind: :routine_proposal, session_id: sid, payload: payload} = hold,
         :denied,
         note,
         _opts
       )
       when is_binary(sid) do
    owner = Ontic.Identity.display_name()
    name = payload["name"] || hold.target || hold.ref

    because =
      if is_binary(note) and String.trim(note) != "",
        do: ": #{String.trim_trailing(String.trim(note), ".")}.",
        else: "."

    text = "Routine proposal #{hold.ref} (\"#{name}\") was denied by #{owner}#{because}"

    Ontic.Holds.Notify.deliver_or_enqueue(
      sid,
      text,
      "routine denied",
      "routine-denied:" <> hold.id
    )
  end

  defp after_decision(_hold, _status, _note, _opts), do: :ok

  # What the approval of a command says of its first run, after starting it when
  # the owner asked for that.
  defp first_run(%Hold{payload: %{"runs" => "command", "routine_id" => id}} = hold, true) do
    by = {:agent, hold.agent_id, hold.session_id}

    # The approval made the routine, so a run that is there already came from it.
    case CommandRoutines.runs(id, 1) == [] &&
           id |> CommandRoutines.get() |> CommandRoutines.run_now(by) do
      {:ok, _run} -> " It is running now, and you get one message when it ends."
      {:error, {:running, _run}} -> " It is running now, on its schedule."
      {:error, {:refused, why}} -> " It could not start now: #{why}"
      false -> " It was started, and you get one message when it ends."
    end
  end

  defp first_run(%Hold{payload: %{"runs" => "command"}}, _later),
    do: " Start it once with routines_control to see that it works."

  defp first_run(_prompt, _run_now), do: ""

  defp target_domain(%Hold{payload: %{"target_domain" => "work"}}), do: :work
  defp target_domain(%Hold{payload: %{"target_domain" => "personal"}}), do: :personal

  ## Withdrawing asks

  @doc "The receipt an ask carries when its turn ended before the owner answered."
  @spec turn_receipt() :: String.t()
  def turn_receipt, do: @turn_receipt

  @doc """
  Withdraws the open asks and questions of session `session_id` for `request_ids`, whose
  turn ended (Stop, Send now, the turn's end) or whose request the harness
  withdrew before the owner answered. Each reads `turn_receipt/0`, its pending
  item settles with it and offers nothing more, and none of the held calls
  runs. One ledger change covers them all. Returns the holds it withdrew.
  """
  @spec withdraw_asks(String.t(), [term()]) :: [Hold.t()]
  def withdraw_asks(_session_id, []), do: []

  def withdraw_asks(session_id, request_ids),
    do: Asks.withdraw(session_id, request_ids, @turn_receipt)

  @doc """
  The system message a tool hold's decision sends its session: "Hold h-31
  approved. Run it now." with the exact command and its cwd quoted, or
  "Hold h-31 denied: <note>."
  """
  @spec message(Hold.t(), :approved | :denied, String.t() | nil) :: String.t()
  def message(hold, :approved, "" <> _ = note),
    do: hold |> message(:approved, nil) |> with_note(note)

  def message(%Hold{result: @in_thread} = hold, :approved, _note) do
    """
    Hold #{hold.ref} approved. Run it now.

    ```
    #{hold.payload["command"]}
    ```

    Calls to #{thread_server(hold)} run without asking until the owner takes that back or its settings change.\
    """
  end

  def message(%Hold{result: @let_run} = hold, :approved, _note) do
    """
    Hold #{hold.ref} no longer waits, since this session runs free now. Run it now.

    ```
    #{hold.payload["command"]}
    ```\
    """
  end

  # The shell tool would be held again, since the yes is for this terminal.
  def message(%Hold{payload: %{"terminal" => id}} = hold, :approved, _note) do
    """
    Hold #{hold.ref} approved. Run it now with terminal.run in the terminal "#{terminal(hold).title}" (#{id}).

    ```
    #{hold.payload["command"]}
    ```

    The approval covers that exact command once, in that terminal, while its shell stands in #{hold.payload["cwd"]}.\
    """
  end

  def message(hold, :approved, _note) do
    """
    Hold #{hold.ref} approved. Run it now.

    ```
    #{hold.payload["command"]}
    ```

    Run it from #{hold.payload["cwd"]}. The approval covers that exact call once.\
    """
  end

  def message(hold, :denied, note) when is_binary(note) and note != "",
    do: "Hold #{hold.ref} denied: #{String.trim_trailing(String.trim(note), ".")}."

  def message(hold, :denied, _note), do: "Hold #{hold.ref} denied."

  defp with_note(text, nil), do: text

  defp with_note(text, note),
    do: "#{text}\n\n#{Ontic.Identity.display_name()} adds: #{note}"

  # A live session takes the message into its inbox and sends it at its next
  # turn boundary. An ended chat or worker session resumes by id, or starts
  # with the handoff, and the new session takes it. A project thread's chat
  # goes back to its own thread.
  defp deliver(%Hold{session_id: nil}, _text), do: :ok

  defp deliver(hold, text) do
    case Runtime.send_system(hold.session_id, text, "hold decision", "hold-decision:" <> hold.id) do
      :ok ->
        :ok

      {:error, :not_live} ->
        session = Repo.get!(Session, hold.session_id)

        if session.status == :ended and hold.kind == :cross_domain,
          do: :ok,
          else: relaunch(hold, session, text)
    end
  end

  # Cross-domain holds must stay on their original session row and queue under
  # its launch lock when the saved profile or harness cannot resume
  # (ontic.domains.req.cross_domain_notice).
  defp relaunch(%Hold{kind: :cross_domain}, %Session{kind: kind} = session, text)
       when kind in [:chat, :worker] and session.status != :ended do
    Runtime.wake_for_system(session, text, "hold decision")
  end

  defp relaunch(hold, %Session{kind: kind} = session, text) when kind in [:chat, :worker] do
    Ontic.Holds.Notify.deliver_or_enqueue(
      session.id,
      text,
      "hold decision",
      "hold-decision:" <> hold.id
    )
  end

  # A helper that waited for this answer when Ontic restarted has no program.
  defp relaunch(_hold, %Session{kind: :helper, status: :idle} = session, text),
    do: Runtime.wake_for_system(session, text, "hold decision")

  defp relaunch(_hold, %Session{status: status} = session, text) when status != :ended,
    do: keep(session, text)

  defp relaunch(_hold, _ended_session, _text), do: :ok

  defp send_patch_notice(session_id, text, nil),
    do: Runtime.send_system(session_id, text, "hold decision")

  defp send_patch_notice(session_id, text, msg_id),
    do: Runtime.send_system(session_id, text, "hold decision", msg_id)

  defp queue_patch_notice_if_open(session_id, text, msg_id) do
    case Repo.get(Session, session_id) do
      %Session{status: status} when status != :ended ->
        message_id = msg_id || "sys-" <> Ecto.UUID.generate(version: 7)

        _ =
          Inbox.put(session_id, %{
            message_id: message_id,
            by: :system,
            from: %{via: "hold decision"},
            text: text
          })

        :ok

      _ ->
        :ok
    end
  end

  defp keep(session, text) do
    {:ok, _row} = Inbox.system(session.id, text, "hold decision")
    :ok
  end

  @doc "The target to display, including the first question from the screened payload."
  @spec display_target(Hold.t()) :: String.t() | nil
  def display_target(%Hold{kind: :question} = hold) do
    {text, suffix} = question_parts(hold)
    text <> suffix
  end

  def display_target(%Hold{kind: :decision_ask, payload: payload} = hold) do
    payload["topic"] || hold.target
  end

  def display_target(%Hold{kind: :routine_proposal, payload: payload} = hold) do
    name = payload["name"]
    cadence = payload["cadence"]

    cond do
      is_binary(name) and is_binary(cadence) -> "#{name} (#{cadence})"
      is_binary(name) -> name
      true -> hold.target
    end
  end

  def display_target(%Hold{} = hold), do: hold.target

  @doc "A single-line question preview for status and session handoff."
  def target_preview(%Hold{kind: :question} = hold) do
    {text, suffix} = question_parts(hold)
    clip(text, 200 - String.length(suffix)) <> suffix
  end

  def target_preview(%Hold{} = hold), do: hold.target

  defp question_parts(hold) do
    case questions(hold) do
      [%{"question" => text}] when is_binary(text) -> {text, ""}
      [%{"question" => text} | rest] when is_binary(text) -> {text, " (and #{length(rest)} more)"}
      _ -> {"A question", ""}
    end
  end
end
