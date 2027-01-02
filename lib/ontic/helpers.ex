defmodule Ontic.Helpers do
  @moduledoc """
  Helpers (ontic.helpers): another agent a session asks for a check, a
  review or a second opinion, on any harness, model and effort level, run as
  its own Ontic session inside the floor. `helpers.ask`
  (`Ontic.Tools.Helpers`) is the one way in.

  Any agent may ask, a helper too, at any depth. What a helper's parent reads
  is final only when everything that helper asked has answered
  (`Ontic.Helpers.Open`), and `Ontic.Runtime.Places` limits how many run at once.

  `ask/2` checks before it writes anything: the brief is present, the model and
  effort level are ones the harness takes (`Ontic.Harness.Models`), the
  profile is one the harness has (`Ontic.Runtime.Profiles`; Antigravity's
  are the ones the owner mapped) and may run the caller's project
  (`Ontic.Domains`), logging when the advisory workspace limit is exceeded. Any
  refusal answers an error and writes no session row. Then it starts a
  `:helper` session from the seeded `helper` template through
  `Ontic.Runtime.start_session/2`, the one launch path, on the caller's
  project with the caller as its parent, starts its
  `Ontic.Helpers.Watcher`, sends it the brief and opens a work item on
  the caller (`session:<helper id>`), so the caller's idle reap waits for
  the answer.

  The profile, when the call names none, is the caller's when the harness
  matches, else the harness's default for the caller's project
  (`Ontic.Domains.default_profile/2`).

  A helper runs in its parent's permission (`permission/1`): a run-free or
  gate-answered parent starts a run-free helper, an ask-first parent an
  ask-first one. While it runs, its watcher hands it each pick the owner makes
  on the parent's Run free switch.

  `finish/2` is the watcher's end: it sends the caller "<label>
  answered:" with the helper's last message, or "<label> ended without an
  answer: <why>.", and closes the work item. A caller that has ended gets
  it in the session that continues it, the way a hold's decision reaches
  an ended session (`deliver/2`). A helper is labelled by what it runs:
  "Gemini 4 Neon xhigh".

  The watcher closes an idle helper after delivering its answer or
  delivering its council's summary. The owner can resume it in the same thread,
  change its Run free switch and pick what it runs on (`switch/2`). Resume keeps its row and link.
  Only its first answer goes to its caller. While it owes that answer its
  watcher runs (`answering?/1`), and the limit counts those helpers.
  The message that tells the caller carries the helper's own message id
  (`answer_id/1`), so the record shows after a restart which helpers
  still owe theirs (`owed?/1`).

  `council/2` asks two or more helpers one brief at once (`helpers.council`).
  It checks every member before it writes anything, screens the topic and
  each role with secret-scan, and launches the members side by side under
  the parent's lock, each in its own workdir, with its seat on its row
  (`council_id`, `council_topic`, `council_role`, `council_position`,
  `council_outcome`). The parent gets no work item per member. Each
  member's watcher settles its seat through `finish_council_member/3`, and
  the last one to settle sends the parent one message with every answer
  (`council_message_id/1`). Watchers keep the original answers in memory
  until delivery. After a restart we read the answering turn from harness history.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Agents, Domains, Ledger, Pending, Repo, Runtime, Workers}
  alias Ontic.Agents.Version
  alias Ontic.Harness.Models
  alias Ontic.Helpers.{Away, Guest, Open, Watcher}
  alias Ontic.Projects.Project
  alias Ontic.Runtime.{Inbox, Places, Profiles, Records}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.{Lifecycle, Onward}
  alias Ontic.Tools.Tokens

  @council_min 2
  @template "helper"
  @id_in ~r/"session_id"\s*:\s*"([0-9a-f]{8}-[0-9a-f-]{27})"|\/(?:chat|sessions)\/([0-9a-f]{8}-[0-9a-f-]{27})/
  @efforts %{
    "low" => :low,
    "medium" => :medium,
    "high" => :high,
    "xhigh" => :xhigh,
    "max" => :max,
    "ultra" => :ultra,
    "persistent" => :persistent
  }

  @doc "How many live helpers one session may have before Ontic logs a note."
  @spec cap() :: pos_integer()
  def cap, do: Ontic.Settings.limit(:helper_cap)

  @doc "The most members one council takes, a workspace limit."
  @spec council_max() :: pos_integer()
  def council_max, do: Ontic.Settings.limit(:council_max)

  @doc "The slug of the seeded helper template."
  @spec template_slug() :: String.t()
  def template_slug, do: @template

  @doc "The work id a helper's work item carries on its parent."
  @spec work_id(String.t()) :: String.t()
  def work_id(helper_id), do: "session:" <> helper_id

  @doc "The message id of the message that tells a helper's caller how it ended."
  @spec answer_id(String.t()) :: String.t()
  def answer_id(helper_id), do: "helper-" <> helper_id

  @doc "The message id of the one message a council sends its parent."
  @spec council_message_id(String.t()) :: String.t()
  def council_message_id(council_id), do: "council-" <> council_id

  @doc ~s(A helper's label, from what it runs: "Gemini 4 Neon xhigh".)
  @spec label(String.t() | nil, String.t() | atom() | nil) :: String.t()
  def label(model, effort) do
    words = Models.label(model || "helper")
    if effort, do: "#{words} #{effort}", else: words
  end

  @doc "The label of a helper session row."
  @spec label(Session.t()) :: String.t()
  def label(%Session{model: model, effort: effort}), do: label(model, effort)

  @doc """
  What a helper is for in a few words, which is its name wherever it is listed: its role or the
  topic on a council, or its title. Nil for one that has none and goes by its `label/1`.
  """
  @spec title(Session.t()) :: String.t() | nil
  def title(%Session{} = helper),
    do: helper.council_role || helper.council_topic || helper.title

  @doc "Where a helper's thread reads, as a link the owner can open."
  @spec thread_url(String.t()) :: String.t()
  def thread_url(id), do: String.trim_trailing(OnticWeb.Endpoint.url(), "/") <> thread_path(id)

  @doc "The path of a helper's thread: /chat/<id>, live while it runs and its record after."
  @spec thread_path(String.t()) :: String.t()
  def thread_path(id), do: "/chat/" <> id

  @doc """
  The helper id a `helpers.ask` call's output names, from its `session_id`
  or its thread link (/chat/<id>, or /sessions/<id> before helpers had a
  thread of their own), or nil.
  """
  @spec id_in(term()) :: String.t() | nil
  def id_in(text) when is_binary(text) do
    case Regex.run(@id_in, text, capture: :all_but_first) do
      nil -> nil
      ids -> Enum.find(ids, &(&1 != ""))
    end
  end

  def id_in(_text), do: nil

  @doc """
  The permission a helper of `parent` starts in: the parent's mode as its
  record holds it once the floor or the owner moved it, else its definition's.
  Gate-answered runs free, since the gate still checks each call.
  """
  @spec permission(Session.t()) :: :run_free | :ask
  def permission(%Session{} = parent) do
    mode =
      Repo.one(from s in Session, where: s.id == ^parent.id, select: s.mode) ||
        Repo.one(from v in Version, where: v.id == ^parent.agent_version_id, select: v.permission)

    follow(mode)
  end

  @doc "The pick a helper takes for its parent's mode: Ask me stays, anything else runs free."
  @spec follow(atom() | nil) :: :run_free | :ask
  def follow(:ask), do: :ask
  def follow(_mode), do: :run_free

  ## Asking

  @doc """
  Starts a helper for `parent`, the calling session, from the tool's
  arguments: `:brief` and `:harness`, and optionally `:topic`, `:model`, `:effort`,
  `:profile` and `:daybreak`. Answers `{:ok, answer}` with the helper's label, session
  id, harness, model, effort, profile, whether Daybreak is on and thread link, or
  `{:error, message}`.
  """
  @spec ask(Session.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def ask(%Session{} = parent, args) do
    project = project(parent)

    with {:ok, run} <- checked(parent, project, args),
         {:ok, template} <- template() do
      locked(parent, fn ->
        with :ok <- room(parent, "helpers.ask", 1, args),
             do: start(parent, template, project, run)
      end)
    end
  end

  @doc """
  What a helper for `args` would run, checked and with nothing written. Without a `parent` it is
  for an agent on another machine (`Ontic.Helpers.Guest`), and `project` can be its domain.
  """
  @spec checked(Session.t() | nil, Project.t() | Domains.domain() | nil, map()) ::
          {:ok, map()} | {:error, String.t()}
  def checked(parent, project, args) do
    with {:ok, brief} <- brief(args[:brief]),
         {:ok, title} <- helper_title(args[:topic]),
         {:ok, harness} <- harness(args[:harness]),
         {:ok, profile} <- profile(parent, project, harness, args[:profile]),
         {:ok, model, program} <- daybreak(harness, profile, args[:model], args[:daybreak]),
         {:ok, model, effort} <- Models.check(harness, profile, model, args[:effort]) do
      {:ok,
       %{
         harness: harness,
         model: model,
         effort: effort,
         access_program: program,
         profile: profile,
         brief: brief,
         title: title
       }}
    end
  end

  # Ask and council reserve capacity under this lock. Settlement takes it
  # before the session lock so a starting row has time to register its process.
  defp locked(parent, fun),
    do: :global.trans({{__MODULE__, parent.id}, self()}, fun, [node()], :infinity)

  defp brief(text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:error, "brief is required."}
      text -> {:ok, text}
    end
  end

  defp brief(_text), do: {:error, "brief is required."}

  defp harness(name) when is_binary(name) do
    case Enum.find(
           Models.harnesses(),
           &(Atom.to_string(&1) == String.downcase(String.trim(name)))
         ) do
      nil -> {:error, "harness must be claude, codex, antigravity or grok."}
      harness -> {:ok, harness}
    end
  end

  defp harness(_name), do: {:error, "harness is required: claude, codex, antigravity or grok."}

  defp project(%Session{project_id: nil}), do: nil
  defp project(%Session{project_id: id}), do: Repo.get(Project, id)

  defp profile(parent, project, harness, named) when is_binary(named) do
    cond do
      not known?(harness, named) -> {:error, unknown_profile(harness, named)}
      reason = refusal(parent, project, {harness, named}) -> {:error, reason}
      true -> {:ok, named}
    end
  end

  # On the parent's own harness a helper runs on its login, which the owner picked.
  defp profile(%Session{harness: harness, profile: profile} = parent, project, harness, nil)
       when is_binary(profile) do
    if Domains.enabled?({harness, profile}),
      do: {:ok, profile},
      else: default_profile(parent, project, harness)
  end

  defp profile(parent, project, harness, nil), do: default_profile(parent, project, harness)

  defp default_profile(parent, project, harness) do
    name = Domains.default_profile(harness, project)

    cond do
      off = Ontic.Instances.Harnesses.refusal(harness) -> {:error, off}
      name == nil -> {:error, "This machine has no #{Models.name(harness)} login."}
      reason = refusal(parent, project, {harness, name}) -> {:error, reason}
      true -> {:ok, name}
    end
  end

  defp refusal(parent, project, profile),
    do: Domains.Crossing.login(parent, project, profile)

  # A profile the harness can launch: one in its registry, or for
  # Antigravity, which has one home and no registry, one the owner mapped.
  defp known?(:antigravity, name),
    do:
      Enum.any?(
        Domains.names(:antigravity),
        &Ontic.Runtime.Profiles.same_login?(:antigravity, &1, name)
      )

  defp known?(harness, name), do: match?({:ok, _}, Profiles.fetch(harness, name))

  defp unknown_profile(harness, name) do
    case Domains.names(harness) do
      [] ->
        "#{Models.name(harness)} has no profile #{name}."

      names ->
        "#{Models.name(harness)} has no profile #{name}. It takes #{Models.sentence(names)}."
    end
  end

  # The model to run and the access program Daybreak asks for with it, nil while it is off.
  # Without a model named, Daybreak takes the newest that has it.
  defp daybreak(_harness, _profile, model, off) when off in [nil, false], do: {:ok, model, nil}

  defp daybreak(:codex, profile, model, true) do
    having = Models.with_daybreak(:codex, profile)
    model = model || List.first(having)

    case {Models.daybreak(:codex, profile, model), having} do
      {nil, []} ->
        {:error, "The Codex login #{profile} has no Daybreak for any model."}

      {nil, having} ->
        {:error,
         "The Codex login #{profile} has no Daybreak for #{model}, but it has it for these, newest first: #{Enum.join(having, ", ")}."}

      {program, _having} ->
        {:ok, model, program}
    end
  end

  defp daybreak(harness, profile, _model, true),
    do:
      {:error,
       "Only Codex has Daybreak, so the #{Models.name(harness)} login #{profile} has it for no model."}

  defp daybreak(_harness, _profile, _model, _other),
    do: {:error, "daybreak must be true or false."}

  defp template do
    case Agents.get(@template) do
      nil -> {:error, "The helper template is missing, so no helper can start."}
      template -> {:ok, template}
    end
  end

  @doc "The most live helpers one session may have, a workspace limit."
  @spec max_helpers() :: pos_integer()
  def max_helpers, do: Ontic.Settings.limit(:helper_max)

  defp room(parent, tool, wanted, _args) do
    running = length(answering(parent.id)) + length(Away.open([parent.id]))
    needed = running + wanted
    limit = cap()
    hard_cap = max_helpers()

    cond do
      needed > hard_cap ->
        {:error,
         "A session can run at most #{hard_cap} helpers. Wait for an answer or ask fewer members."}

      needed <= limit ->
        :ok

      true ->
        Logger.info(
          "Advisory soft limit exceeded for #{tool}: session=#{parent.id} running=#{running} needed=#{needed} limit=#{limit}"
        )

        :ok
    end
  end

  @doc """
  Runs `fun`, which keeps the place, when session `parent` may have one helper more. One on
  another machine counts as one here.
  """
  @spec reserve(Session.t(), (-> result)) :: {:ok, result} | {:error, String.t()}
        when result: term()
  def reserve(parent, fun) do
    locked(parent, fn ->
      with :ok <- room(parent, "helpers.ask", 1, %{}), do: {:ok, fun.()}
    end)
  end

  @doc "Ends a direct helper of the calling session without deleting its transcript."
  def settle(%{session: parent, actor: actor}, given) do
    with {:ok, id} <- Ecto.UUID.cast(given),
         %Session{kind: :helper} = helper <- Repo.get(Session, id),
         true <- owned?(parent, helper) do
      locked(parent, fn ->
        Runtime.with_launch_lock({:session, id}, fn ->
          case Runtime.whereis(id) do
            nil -> settle_offline(parent, actor, id)
            pid -> settle_live(pid, parent, actor, id)
          end
        end)
      end)
      |> settlement_result(id)
    else
      _ -> missing_helper()
    end
  end

  @doc """
  Stops helper `id` with what it owes: it ends, or leaves the line, and its parent
  gets no answer from it (`Ontic.Family.stop/2`).
  """
  @spec stop(String.t()) :: :ok
  def stop(id) do
    Runtime.with_launch_lock({:session, id}, fn ->
      row = Repo.get!(Session, id)
      _ = Watcher.stop(id)
      mark_seat(id, :ended)

      with {:error, :not_live} <- Runtime.end_session(id),
           do: Runtime.reap_crashed_session(id, :ended_by_owner)

      :ok = Ontic.OwnServers.Allowances.forget({:helper, id})
      Places.give(id)

      _ =
        Runtime.work(
          row.parent_session_id,
          {:work_done, %{work_id: work_id(id), status: :cancelled}}
        )

      # No answer says that it is over, so each page of its parent hears it here.
      told(row.parent_session_id, {:helper_stopped, id})
      if row.council_id, do: council_changed([row], row.council_id)
      :ok
    end)
  end

  defp owned?(parent, helper),
    do: helper.parent_session_id == parent.id and helper.project_id == parent.project_id

  defp missing_helper, do: {:error, "No helper of this session has that id."}

  defp settlement_result({:ok, {change, _}}, id),
    do: {:ok, %{session_id: id, status: "ended", change_id: change.id}}

  defp settlement_result({:error, :ended}, id),
    do: {:ok, %{session_id: id, status: "ended", change_id: nil}}

  defp settlement_result({:error, :missing}, _), do: missing_helper()
  defp settlement_result(_, _), do: {:error, "Could not end the helper. Try again."}

  defp settle_live(pid, parent, actor, id) do
    timeout = to_timeout(second: 15)
    deadline = System.monotonic_time(:millisecond) + timeout
    GenServer.call(pid, {:settle_helper, parent, actor, deadline}, timeout)
  catch
    :exit, _ ->
      # Cleanup can outlast the call. Wait for any pending end transaction
      # and check its result under the same access rules as a retry.
      Repo.transact(fn ->
        case lock_helper(parent, id) do
          %Session{status: :ended} -> {:error, :ended}
          _ -> {:error, :busy}
        end
      end)
  end

  defp lock_helper(parent, id) do
    helper =
      Lifecycle.lock_target(from s in Session, where: s.id == ^id and s.kind == :helper)

    if match?(%Session{}, helper) and owned?(parent, helper), do: helper
  end

  @doc false
  def commit_settlement(parent, actor, id, finish) do
    Ledger.transact(
      actor,
      "helpers.settle " <> id,
      fn change ->
        row = lock_helper(parent, id)

        cond do
          is_nil(row) ->
            {:error, :missing}

          Session.ended?(row) ->
            {:error, :ended}

          true ->
            finish_settlement(finish, row)
            ended = Repo.reload!(row)

            if Session.ended?(ended) do
              Runtime.Asks.settle([id], within: change)
              Runtime.Asks.withdraw_messages(id, within: change)
              refuse_lone_side_chats(id)

              metadata =
                if is_nil(row.council_id) and owed?(row),
                  do: %{answer_message_id: answer_id(id)},
                  else: %{}

              Tokens.revoke(id)
              Lifecycle.audit!(change, row, ended, [:status, :ended_at, :end_reason], metadata)
              {:ok, ended}
            else
              {:error, :busy}
            end
        end
      end,
      screen_reason: false
    )
  end

  @doc false
  def refuse_lone_side_chats(id) do
    # A mixed queue drains in session order. Side chats alone start no turn.
    waiting = Inbox.waiting(id)

    if Enum.all?(waiting, &Ontic.Commands.side_chat(&1.text)) do
      Enum.each(waiting, &Inbox.refuse_side_chat!(&1.id))
    end
  end

  defp finish_settlement(:offline, row) do
    now = DateTime.utc_now()
    Records.end_open_turn!(row, "finished", now)
    Records.apply!(row, {:status, :ended, %{end_reason: :finished, ended_at: now}})
  end

  defp finish_settlement(finish, row), do: finish.(row)

  defp settle_offline(parent, actor, id) do
    result = commit_settlement(parent, actor, id, :offline)

    case result do
      {:ok, {_, row}} -> complete_settlement(row)
      {:error, :ended} -> resume_settlement(id)
      _ -> :ok
    end

    result
  end

  # The end transaction records the expected receipt. Its inbox row survives
  # delivery, including when a continuation took the answer for the parent.
  defp pending_answers do
    from s in Session,
      join: audit in "change_rows",
      on: audit.table_name == "sessions" and audit.row_id == type(s.id, :string),
      left_join: receipt in Inbox.Row,
      on: receipt.message_id == fragment("?->>'answer_message_id'", audit.old),
      where:
        s.kind == :helper and s.status == :ended and s.end_reason == :finished and
          is_nil(s.council_id) and is_nil(receipt.id) and
          not is_nil(fragment("?->>'answer_message_id'", audit.old))
  end

  @doc false
  def recover_settled_answers do
    ids = Repo.all(from s in pending_answers(), select: s.id)

    for id <- ids,
        :settled == Runtime.with_launch_lock({:session, id}, fn -> resume_settlement(id) end),
        do: {id, :settled}
  end

  defp resume_settlement(id) do
    if row = Repo.get(pending_answers(), id) do
      # Older settlements committed before refusing queued side chats.
      refuse_lone_side_chats(id)
      complete_settlement(row)
      :settled
    end
  end

  defp complete_settlement(%Session{id: id, parent_session_id: parent_id} = row) do
    Watcher.stop(id)
    Ontic.Runtime.Gate.Rows.close(id)
    Ontic.Runtime.Launch.delete_mcp_config(row)
    Ontic.Runtime.Reaper.reap(id, row.cwd)

    cond do
      not owed?(row) ->
        if parent_id,
          do: Runtime.work(parent_id, {:work_done, %{work_id: work_id(id), status: :completed}})

      row.council_id ->
        settle_completed(row)

      true ->
        # Keep a completed answer if settlement beat boot recovery to it.
        if settle_completed(row) == :pending,
          do: finish(watched(row, parent_id), {:ended, :finished})
    end

    Phoenix.PubSub.broadcast(Ontic.PubSub, Runtime.topic(id), {:session, id, {:status, :ended}})
    Ontic.Agents.Presence.announce(row)
  end

  @doc "The helper sessions of `parent_id` still live in the record."
  @spec live(String.t()) :: [Session.t()]
  def live(parent_id) do
    Repo.all(
      from s in Session,
        where: s.kind == :helper and s.parent_session_id == ^parent_id and s.status != :ended,
        order_by: [asc: s.inserted_at]
    )
  end

  @doc "The ids of the live helpers whose thread is session `id`'s, at any depth."
  @spec live_below(String.t()) :: [String.t()]
  def live_below(id) do
    Repo.all(
      from s in Session,
        where: s.kind == :helper and s.status != :ended,
        where: coalesce(s.root_session_id, s.parent_session_id) == type(^id, :binary_id),
        order_by: [asc: s.inserted_at],
        select: s.id
    )
  end

  @doc """
  The session whose thread shows an agent that `parent_id` starts, when that is
  a helper: the one at the top of its line. Nil when it is no helper.
  """
  @spec root(String.t() | nil) :: String.t() | nil
  def root(nil), do: nil

  def root(parent_id) do
    case Repo.get(Session, parent_id) do
      %Session{kind: :helper} = parent -> Session.shown_in(parent)
      _asker -> nil
    end
  end

  @doc "The live helpers of `parent_id` that still owe it their answer."
  @spec answering(String.t()) :: [Session.t()]
  def answering(parent_id), do: parent_id |> live() |> Enum.filter(&answering?(&1.id))

  @doc "Whether helper `id` still owes its caller its answer: its watcher runs."
  @spec answering?(String.t()) :: boolean()
  def answering?(id), do: Registry.lookup(Ontic.Runtime.Registry, Watcher.key(id)) != []

  @doc """
  Whether helper `row` still owed its caller an answer when Ontic stopped,
  read from the record at boot: no session took the message that tells
  its caller how it ended (`answer_id/1`). A turn that ended is no
  answer by itself, since a message the owner sent mid-turn makes the turn
  after it the one that answers. A council member owes its answer while
  its seat still runs (`council_outcome` running), so a seat that settled
  never comes back as owed. A flow's step owes its answer to the flow
  (`Ontic.Flows.step_session?/1`), never to its caller.
  """
  @spec owed?(Session.t()) :: boolean()
  def owed?(%Session{kind: :helper, council_id: cid, council_outcome: outcome})
      when is_binary(cid),
      do: outcome == :running

  # Without a parent here, an agent on another machine may have asked it.
  def owed?(%Session{kind: :helper, parent_session_id: nil, id: id}) do
    if Guest.asked?(id), do: Guest.owed?(id), else: unanswered?(id)
  end

  def owed?(%Session{kind: :helper, id: id}), do: unanswered?(id)

  def owed?(_row), do: false

  defp unanswered?(id) do
    not Repo.exists?(from r in Inbox.Row, where: r.message_id == ^answer_id(id)) and
      not Ontic.Flows.step_session?(id)
  end

  @answer_stops ~w(end_turn max_tokens max_turn_requests refusal)
  @unanswered_stops %{
    "no_text" => :no_text,
    "turn_error" => :turn_error,
    "context_exhausted" => :context_exhausted,
    "hung" => :hung,
    "cancelled" => :cancelled,
    "cancelled_before_send" => :cancelled
  }
  @completed_stops @answer_stops ++ Map.keys(@unanswered_stops)

  @doc "Recovers a completed helper turn before checking whether the harness can resume."
  @spec settle_completed(Session.t()) :: :settled | :pending
  def settle_completed(%Session{council_id: cid} = row) when is_binary(cid) do
    turn = council_turn(row.id)

    cond do
      row.status != :ended and Open.list(row.id) != [] ->
        :pending

      turn == nil and row.status == :ended ->
        finish_council_member(cid, row.id, {:ended, row.end_reason})
        :settled

      turn == nil ->
        :pending

      true ->
        finish_council_member(cid, row.id, recovered_outcome(row, turn))
        :settled
    end
  end

  def settle_completed(%Session{kind: :helper, parent_session_id: parent} = row) do
    with true <- asked?(row),
         %{ended_at: %DateTime{}} = turn <- Records.last_turn(row.id),
         nil <- Records.open_turn(row.id),
         [] <- Inbox.waiting(row.id),
         true <- row.status == :ended or Open.list(row.id) == [] do
      finish(watched(row, parent), recovered_outcome(row, turn))
      :settled
    else
      _ -> :pending
    end
  end

  def settle_completed(_row), do: :pending

  @doc """
  How helper `row` ended, in the words an agent on another machine reads
  (`Ontic.Helpers.Guest`), or nil while it goes on.
  """
  @spec guest_end(Session.t()) :: String.t() | nil
  def guest_end(%Session{id: id} = row) do
    turn = Records.last_turn(id)

    outcome =
      cond do
        match?(%{ended_at: %DateTime{}}, turn) and Records.open_turn(id) == nil and
          Inbox.waiting(id) == [] and (row.status == :ended or Open.list(id) == []) ->
          recovered_outcome(row, turn)

        row.status == :ended ->
          {:ended, row.end_reason}

        true ->
          nil
      end

    if outcome, do: guest_words("#{label(row)} on #{Ontic.Instances.name()}", outcome)
  end

  defp recovered_outcome(%Session{end_reason: :finished}, %{stop_reason: "finished"}),
    do: {:ended, :finished}

  defp recovered_outcome(_row, %{stop_reason: stop}) when is_map_key(@unanswered_stops, stop),
    do: {:ended, Map.fetch!(@unanswered_stops, stop)}

  defp recovered_outcome(row, %{stop_reason: stop} = turn) when stop in @answer_stops do
    case stored_answer(row, turn) do
      nil -> {:ended, :host_restarted}
      text -> {:answered, text}
    end
  end

  defp recovered_outcome(_row, _turn), do: {:ended, :host_restarted}

  @doc """
  Follows helper `row` again when its last turn ended and it waited for an
  agent it started: nothing to continue, so it starts with that agent's answer.
  """
  @spec watch_waiting(Session.t()) :: :ok | :none
  def watch_waiting(%Session{kind: :helper} = row) do
    with true <- asked?(row),
         %{ended_at: %DateTime{}} = turn <- Records.last_turn(row.id),
         nil <- Records.open_turn(row.id),
         [] <- Inbox.waiting(row.id),
         [_ | _] <- Open.list(row.id) do
      open_work_item(row)
      text = if turn.stop_reason in @answer_stops, do: stored_answer(row, turn)
      start_watcher(row, awaiting_launch: true, held: {turn.seq, text})
    else
      _ -> :none
    end
  end

  def watch_waiting(_row), do: :none

  # A session here asked it, or one on another machine.
  defp asked?(%Session{parent_session_id: parent} = row),
    do: is_binary(parent) or Guest.owed?(row.id)

  defp open_work_item(%Session{parent_session_id: nil}), do: :ok

  defp open_work_item(%Session{council_id: nil} = row),
    do:
      Runtime.work(
        row.parent_session_id,
        {:work_started, %{work_id: work_id(row.id), kind: :helper}}
      )

  defp open_work_item(_seat), do: :ok

  @doc "Restores the watcher and the caller's work item before relaunch."
  @spec watch(Session.t()) :: :ok
  def watch(%Session{kind: :helper} = row) do
    if asked?(row) do
      open_work_item(row)
      start_watcher(row, awaiting_launch: true)
    else
      :ok
    end
  end

  def watch(_row), do: :ok

  defp start_watcher(row, opts) do
    args =
      Map.put(
        watched(row, row.parent_session_id),
        :awaiting_launch,
        opts[:awaiting_launch] == true
      )

    args = if opts[:held], do: Map.put(args, :held, opts[:held]), else: args

    case Watcher.start(args) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  defp watched(%Session{} = row, parent_id) do
    %{
      helper_id: row.id,
      parent_id: parent_id,
      label: label(row),
      harness: row.harness,
      council: row.council_id && %{id: row.council_id, position: row.council_position}
    }
  end

  @doc """
  The owner's pick on the Run free switch of the helper, worker or chat session `id`:
  its live session takes it at once (`Ontic.Runtime.Session.set_permission/2`),
  and one with none keeps it on its record for its next start, as a live session takes
  it: Run free on a session that did not run free already is gate-answered,
  so its next start checks each call.
  Answers the mode it runs in.
  """
  @spec set_permission(String.t(), :run_free | :ask) :: {:ok, atom()} | {:error, term()}
  def set_permission(id, permission) when permission in [:run_free, :ask] do
    case Runtime.Session.set_permission(id, permission) do
      {:ok, mode} ->
        {:ok, mode}

      {:error, :not_live} ->
        case Repo.get(Session, id) do
          %Session{kind: kind} = row when kind in [:helper, :worker, :chat] ->
            mode = picked(row.mode, permission)
            Records.apply!(row, {:mode, mode})
            {:ok, mode}

          _other ->
            {:error, :not_found}
        end

      other ->
        other
    end
  end

  defp picked(:run_free, :run_free), do: :run_free
  defp picked(_mode, :run_free), do: :gate_answered
  defp picked(_mode, :ask), do: :ask

  @typedoc "What a helper runs on, on its own login."
  @type runs :: %{
          model: String.t() | nil,
          effort: atom() | nil,
          access_program: String.t() | nil
        }

  @doc """
  The owner's pick of what helper `id` runs on. Its login stays, since its conversation is
  kept there. A running turn finishes first, and the next turn goes on in the same
  conversation on the pick. An ended helper takes it with the owner's next message.
  """
  @spec switch(String.t(), runs()) :: :ok | {:error, :not_found}
  def switch(id, runs) do
    runs = Map.take(runs, [:model, :effort, :access_program])

    with {:error, :not_live} <- Runtime.Session.pick_runs(id, runs) do
      # One that starts just now has read its row already.
      Runtime.with_launch_lock({:session, id}, fn ->
        with {:error, :not_live} <- Runtime.Session.pick_runs(id, runs) do
          case Repo.get(Session, id) do
            %Session{kind: :helper} = row -> Records.apply!(row, {:runs, runs})
            _other -> {:error, :not_found}
          end
        end
      end)
    end
  end

  @doc """
  Whether helper `row` starts again by itself: its program ended for the owner's pick and a
  message waits for the next one (`go_on/1`), or that one is up already.
  """
  @spec goes_on?(Session.t()) :: boolean()
  def goes_on?(%Session{status: :ended, end_reason: :harness_switched, id: id}),
    do: Inbox.waiting(id) != []

  def goes_on?(%Session{status: status}), do: status != :ended

  @doc "Starts helper `id` again on the owner's pick, for the messages that wait."
  @spec go_on(String.t()) :: :ok
  def go_on(id) do
    row = Repo.get!(Session, id)

    case Runtime.start_session(row.agent_id, resume: row) do
      {:ok, id} ->
        topic = thread_topic(row)
        Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, {:session, id}})

      {:error, :live} ->
        :ok

      {:error, reason} ->
        if Runtime.updating?(reason),
          do: wait_for_boot(row),
          else: could_not_go_on(row, reason)
    end
  end

  # Recovery starts a live row whose messages wait.
  defp wait_for_boot(row) do
    row |> Ecto.Changeset.change(status: :idle, end_reason: nil, ended_at: nil) |> Repo.update!()
    :ok
  end

  defp could_not_go_on(row, reason) do
    Logger.warning("Helper #{row.id} did not start again on the owner's pick: #{inspect(reason)}")
    Records.end_row!(row, :error, DateTime.utc_now())

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Runtime.topic(row.id),
      {:session, row.id, {:status, :ended}}
    )
  end

  defp start(parent, template, project, run) do
    opts = [
      kind: :helper,
      project: project,
      parent_session_id: parent.id,
      harness: run.harness,
      profile: run.profile,
      title: run.title,
      model: run.model,
      effort: run.effort,
      access_program: run.access_program,
      permission: permission(parent)
    ]

    case open(template, opts) do
      {:ok, id, place} ->
        label = label(run.model, run.effort)
        # The work item opens before the watcher starts, so a helper that
        # ends at once closes an item that is already there.
        _ = Runtime.work(parent.id, {:work_started, %{work_id: work_id(id), kind: :helper}})

        {:ok, _pid} =
          Watcher.start(%{
            helper_id: id,
            parent_id: parent.id,
            label: label,
            harness: run.harness,
            awaiting_launch: place == :in_line
          })

        from = %{session_id: parent.id, via: "helpers.ask"}

        case give_brief(id, kickoff(run.brief, parent), from, place) do
          :ok ->
            if is_nil(run.title) do
              domain = if project, do: project.domain, else: parent.domain
              Ontic.House.queue_title(id, domain, nil, run.brief)
            end

            {:ok,
             %{
               helper: label,
               session_id: id,
               harness: Atom.to_string(run.harness),
               model: run.model,
               effort: run.effort,
               profile: run.profile,
               daybreak: run.access_program != nil,
               thread: thread_url(id),
               message:
                 "Asked #{label}.#{waits(if place == :in_line, do: 1, else: 0)} Its answer comes to you as a message when it finishes, so you can end your turn now.#{own_answer(parent)}"
             }}

          {:error, reason} ->
            _ = Watcher.stop(id)
            _ = Runtime.work(parent.id, {:work_done, %{work_id: work_id(id), status: :failed}})
            _ = Runtime.end_session(id)

            {:error,
             "The helper started, but did not take its brief. " <>
               Ontic.Reason.words(reason, "A helper's brief")}
        end

      {:error, {:refused, why}} ->
        {:error, why}

      {:error, reason} ->
        {:error,
         "The helper did not start. " <> Ontic.Reason.words(reason, "The start of a helper")}
    end
  end

  @doc """
  Starts the checked `run` for an agent on another machine (`Ontic.Helpers.Guest`). `asked` has
  the `:permission`, the `:brief` with who asked, the message's `:from`, and `:opened`, which
  keeps who asked once the session is there. With no free place it starts nothing.
  """
  @spec start_guest(map(), Project.t() | nil, map()) :: {:ok, map()} | {:error, String.t()}
  def start_guest(run, project, asked) do
    opts = [
      kind: :helper,
      project: project,
      harness: run.harness,
      profile: run.profile,
      title: run.title,
      model: run.model,
      effort: run.effort,
      access_program: run.access_program,
      permission: asked.permission
    ]

    with {:ok, template} <- template(),
         {:ok, ref} <- Places.book(),
         {:ok, id} <- booked(template, opts, ref) do
      asked.opened.(id)
      row = Repo.get!(Session, id)
      :ok = start_watcher(row, [])

      case Runtime.send_peer(id, asked.brief, asked.from) do
        :ok ->
          if is_nil(run.title), do: Ontic.House.queue_title(id, row.domain, nil, run.brief)
          label = label(row)

          {:ok,
           %{
             helper: label,
             title: run.title,
             session_id: id,
             harness: Atom.to_string(run.harness),
             model: run.model,
             effort: run.effort,
             profile: run.profile,
             daybreak: run.access_program != nil,
             message:
               "Asked #{label} on #{Ontic.Instances.name()}. It runs there on the #{Models.name(run.harness)} login #{run.profile}. Its answer comes to you as a message when it finishes, so you can end your turn now."
           }}

        {:error, reason} ->
          _ = Watcher.stop(id)
          _ = Runtime.end_session(id)

          {:error,
           "The helper started, but did not take its brief. " <>
             Ontic.Reason.words(reason, "A helper's brief")}
      end
    else
      :full ->
        {:error,
         "all #{Places.limit()} places for agents are taken, so nothing was started. Try again later, or ask one here."}

      {:error, {:refused, why}} ->
        {:error, why}

      {:error, why} when is_binary(why) ->
        {:error, why}

      {:error, reason} ->
        {:error,
         "The helper did not start. " <> Ontic.Reason.words(reason, "The start of a helper")}
    end
  end

  defp booked(template, opts, ref) do
    case Runtime.start_session(template, opts) do
      {:ok, id} ->
        Places.assign(ref, id)
        {:ok, id}

      error ->
        Places.give(ref)
        error
    end
  end

  @doc """
  Opens a helper's session, with its program when the machine has a place for
  one more turn. Without one the session waits in line (`:in_line`), and its
  program starts when its place comes (`Ontic.Runtime.Places`). Either way it
  gets its brief through `give_brief/4`.
  """
  @spec open(term(), keyword()) :: {:ok, String.t(), :placed | :in_line} | {:error, term()}
  def open(template, opts) do
    case Places.book() do
      {:ok, ref} ->
        with {:ok, id} <- booked(template, opts, ref), do: {:ok, id, :placed}

      :full ->
        with {:ok, id} <- Runtime.start_session(template, [in_line: true] ++ opts),
             do: {:ok, id, :in_line}
    end
  end

  @doc "Sends an opened helper its brief, or keeps it for the start and lines the helper up."
  @spec give_brief(String.t(), String.t(), map(), :placed | :in_line) :: :ok | {:error, term()}
  def give_brief(id, text, from, :placed), do: Runtime.send_peer(id, text, from)

  def give_brief(id, text, from, :in_line) do
    message_id = "peer-" <> Ecto.UUID.generate(version: 7)
    {:ok, _} = Inbox.put(id, %{message_id: message_id, by: :peer, from: from, text: text})
    Places.line_up(id)
    :ok
  end

  @doc "Starts the program of a helper whose place in line came."
  @spec start_waiting(String.t()) :: :ok
  def start_waiting(id) do
    row = Repo.get(Session, id)

    cond do
      row == nil or Session.ended?(row) ->
        Places.give(id)

      # An update waits. The helper lines up again, and after the restart too. Preparing for
      # teardown can take hours, so then it asks less often.
      Ontic.Ops.Quiet.draining?() ->
        Process.sleep(to_timeout(second: if(Ontic.Ops.Quiet.updating?(), do: 1, else: 10)))
        Places.give(id)
        Places.line_up(id)
        :ok

      true ->
        case Runtime.wake_for_message(row) do
          {:error, reason} -> never_started(row, reason)
          _started -> :ok
        end
    end
  end

  defp never_started(row, reason) do
    Logger.warning("helper #{row.id} did not start from the line: #{inspect(reason)}")
    Places.give(row.id)

    if not Session.ended?(Repo.reload!(row)),
      do: Records.end_row!(row, :error, DateTime.utc_now())

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Runtime.topic(row.id),
      {:session, row.id, {:status, :ended}}
    )

    Ontic.Agents.Presence.announce(row)
  end

  @doc """
  Puts a helper back in line that had not begun when Ontic stopped: `:ok`, or
  `:none` for one that had.
  """
  @spec line_up_again(Session.t()) :: :ok | :none
  def line_up_again(%Session{} = row) do
    if Runtime.not_begun?(row) and Inbox.waiting(row.id) != [] do
      if owed?(row), do: watch(row), else: Ontic.Flows.watch_step(row.id)
      Places.line_up(row.id)
      :ok
    else
      :none
    end
  end

  @doc """
  Whether helper `row` only waits, for a place in line or for an agent it
  started. An update need not wait for it: after the restart it waits again.
  """
  @spec only_waits?(Session.t()) :: boolean()
  def only_waits?(%Session{kind: :helper, status: :starting} = row), do: Runtime.not_begun?(row)

  def only_waits?(%Session{kind: :helper, status: :idle, id: id}) do
    Records.open_turn(id) == nil and Inbox.waiting(id) == [] and Open.recorded(id) != [] and
      not match?(%{work: [_ | _]}, Runtime.info(id))
  end

  def only_waits?(_row), do: false

  # What the agent that asked reads when some of its helpers wait in line.
  defp waits(0), do: ""

  defp waits(1),
    do:
      " All #{Places.limit()} places for agents on this machine are taken, so it waits in line and starts by itself."

  defp waits(n),
    do:
      " All #{Places.limit()} places for agents on this machine are taken, so #{n} wait in line and start by themselves."

  defp own_answer(%Session{kind: :helper}),
    do: " Your own answer goes to your parent after that, from the turn that reads it."

  defp own_answer(_parent), do: ""

  defp kickoff(brief, parent), do: brief <> parent_line(parent)

  defp parent_line(parent) do
    name =
      case Repo.get(Ontic.Agents.Agent, parent.agent_id) do
        nil -> "an agent"
        agent -> agent.name
      end

    "\n\nYour parent is #{name}, session #{parent.id}. conversations_read reads its thread."
  end

  ## Councils

  @doc """
  Asks a council for `parent`, the calling session, from the tool's
  arguments: `:topic` (one line), `:brief` (the
  one brief every member answers) and `:members`, two or more maps of
  `"harness"` and optionally `"model"`, `"effort"`, `"profile"`,
  `"daybreak"` and `"role"`. Every member is checked as `ask/2` checks a helper, and the
  topic and each role are screened by secret-scan, before anything is
  written. Then, holding the parent's lock, it checks room for every
  member, launches them side by side, records a seat that failed to
  launch as ended, and starts each launched member's watcher; only then
  does each member get its brief. Answers `{:ok, answer}` with the
  council's id, topic and members, or `{:error, message}`.
  """
  @spec council(Session.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def council(%Session{} = parent, args) do
    with {:ok, topic} <- council_label(args[:topic], "topic"),
         {:ok, brief} <- brief(args[:brief]),
         {:ok, members} <- members(args[:members]),
         project = project(parent),
         {:ok, runs} <- council_runs(parent, project, members, brief),
         {:ok, template} <- template() do
      council = %{id: Ecto.UUID.generate(), topic: topic, size: length(runs)}

      seated =
        locked(parent, fn ->
          with :ok <- room(parent, "helpers.council", length(runs), args),
               do: seat(parent, template, project, council, runs)
        end)

      with {:ok, seats} when is_list(seats) <- seated, do: convene(parent, council, seats)
    end
  end

  defp members(members) do
    most = council_max()

    if is_list(members) and length(members) in @council_min..most,
      do: {:ok, members},
      else: {:error, "members must name #{@council_min} to #{most} agents."}
  end

  defp council_runs(parent, project, members, brief) do
    members
    |> Enum.with_index()
    |> Enum.reduce_while([], fn {member, position}, runs ->
      case council_run(parent, project, member) do
        {:ok, run} ->
          {:cont, [Map.merge(run, %{position: position, brief: brief}) | runs]}

        {:error, why} ->
          {:halt, {:error, "Member #{position + 1}: #{why}"}}
      end
    end)
    |> case do
      {:error, why} -> {:error, why}
      runs -> {:ok, Enum.reverse(runs)}
    end
  end

  defp council_run(parent, project, %{} = member) do
    with {:ok, harness} <- harness(member["harness"]),
         {:ok, profile} <- profile(parent, project, harness, text(member["profile"])),
         {:ok, model, program} <-
           daybreak(harness, profile, text(member["model"]), member["daybreak"]),
         {:ok, model, effort} <-
           Models.check(harness, profile, model, text(member["effort"])),
         {:ok, role} <- council_label(member["role"], "role") do
      {:ok,
       %{
         harness: harness,
         model: model,
         effort: effort,
         access_program: program,
         profile: profile,
         role: role
       }}
    end
  end

  defp council_run(_parent, _project, _member), do: harness(nil)

  defp helper_title(nil), do: {:ok, nil}

  defp helper_title(raw) when is_binary(raw) do
    title = String.trim(raw)

    cond do
      title == "" ->
        {:error, "topic cannot be blank. Omit it or give a short label."}

      String.contains?(raw, ["\n", "\r"]) ->
        {:error, "The topic takes one line."}

      true ->
        with {:ok, _} <- screened(raw, "topic"),
             do: {:ok, Ontic.Threads.Thread.display_title(title)}
    end
  end

  defp helper_title(_other), do: {:error, "topic must be a string."}

  # A topic or role is a short label, screened before it is stored. A role
  # is optional; the topic is not.
  defp council_label(text, what) when is_binary(text) do
    text = String.trim(text)

    cond do
      text == "" and what == "role" ->
        {:ok, nil}

      text == "" ->
        {:error, "#{what} is required."}

      String.contains?(text, ["\n", "\r"]) ->
        {:error, "The #{what} takes one line."}

      true ->
        screened(text, what)
    end
  end

  defp council_label(nil, "role"), do: {:ok, nil}
  defp council_label(_text, what), do: {:error, "#{what} is required."}

  defp screened(text, what) do
    case Ontic.Secrets.screen(text) do
      :clean ->
        {:ok, text}

      {:found, _findings} ->
        {:error, "The #{what} looks like it holds a secret. Leave it out."}

      {:error, _reason} ->
        {:error, "Ontic could not check the #{what} for secrets, so nothing started. Try again."}
    end
  end

  # Launches every member at once, each in its own workdir. A seat that
  # failed to launch is recorded as ended before any watcher starts, so
  # the barrier always counts every seat.
  defp seat(parent, template, project, council, runs) do
    permission = permission(parent)

    seats =
      runs
      |> Task.async_stream(
        &launch_member(parent, template, project, council, permission, &1),
        timeout: :infinity,
        max_concurrency: length(runs),
        on_timeout: :kill_task
      )
      |> Enum.zip(runs)
      |> Enum.map(fn
        {{:ok, seat}, _run} ->
          seat

        {{:exit, reason}, run} ->
          why = "#{label(run.model, run.effort)} crashed while it started: #{council_why(reason)}"
          %{run: run, result: {:error, why}, id: nil}
      end)

    for %{result: {:error, _why}} = seat <- seats,
        do: failed_seat!(parent, template, project, council, seat.run)

    if Enum.any?(seats, & &1.id) do
      for %{id: id} = seat when is_binary(id) <- seats do
        {:ok, _pid} =
          Watcher.start(%{
            helper_id: id,
            parent_id: parent.id,
            label: label(seat.run.model, seat.run.effort),
            harness: seat.run.harness,
            awaiting_launch: seat[:place] == :in_line,
            council: %{id: council.id, position: seat.run.position}
          })
      end

      {:ok, seats}
    else
      {:error,
       "No member of the council started: " <> Enum.map_join(seats, "; ", &seat_error/1) <> "."}
    end
  end

  # The seats' reasons are joined, so each comes without its period.
  defp council_why(reason),
    do: reason |> Ontic.Reason.words("A council member") |> String.trim_trailing(".")

  defp seat_error(%{result: {:error, why}}), do: why
  defp seat_error(_seat), do: nil

  defp launch_member(parent, template, project, council, permission, run) do
    opts = [
      kind: :helper,
      project: project,
      parent_session_id: parent.id,
      harness: run.harness,
      profile: run.profile,
      model: run.model,
      effort: run.effort,
      access_program: run.access_program,
      permission: permission,
      council: %{id: council.id, topic: council.topic, role: run.role, position: run.position}
    ]

    case open(template, opts) do
      {:ok, id, place} ->
        %{run: run, result: {:ok, id}, id: id, place: place}

      {:error, {:refused, why}} ->
        %{run: run, result: {:error, String.trim_trailing(why, ".")}, id: nil}

      {:error, reason} ->
        why = "#{label(run.model, run.effort)} did not start: #{council_why(reason)}"
        %{run: run, result: {:error, why}, id: nil}
    end
  end

  # The launch path ends a row it wrote as error; one it never wrote gets
  # an ended row here, so the seat still shows and the barrier counts it.
  defp failed_seat!(parent, template, project, council, run) do
    query =
      from s in Session,
        where: s.council_id == ^council.id and s.council_position == ^run.position

    case Repo.update_all(query, set: [council_outcome: :ended, updated_at: DateTime.utc_now()]) do
      {0, _} ->
        now = DateTime.utc_now()

        Records.create!(%{
          agent_id: template.id,
          agent_version_id: Agents.current_version(template).id,
          kind: :helper,
          harness: run.harness,
          model: run.model,
          effort: effort(run.effort),
          profile: run.profile,
          domain:
            Domains.reads(%{
              kind: :helper,
              parent_session_id: parent.id,
              harness: run.harness,
              profile: run.profile
            }),
          project_id: project && project.id,
          parent_session_id: parent.id,
          root_session_id: root(parent.id),
          status: :ended,
          end_reason: :error,
          started_at: now,
          ended_at: now,
          council_id: council.id,
          council_topic: council.topic,
          council_role: run.role,
          council_position: run.position,
          council_outcome: :ended
        })

      _updated ->
        :ok
    end
  end

  defp convene(parent, council, seats) do
    seats =
      Enum.map(seats, fn
        %{id: id} = seat when is_binary(id) ->
          from = %{session_id: parent.id, via: "helpers.council"}

          case give_brief(id, council_kickoff(seat.run, council, parent), from, seat.place) do
            :ok ->
              seat

            {:error, reason} ->
              _ = Watcher.stop(id)
              _ = Runtime.end_session(id)
              finish_council_member(council.id, id, {:ended, :error})

              why =
                "#{label(seat.run.model, seat.run.effort)} did not take the brief: #{council_why(reason)}"

              %{seat | id: nil, result: {:error, why}}
          end

        seat ->
          seat
      end)

    started = Enum.count(seats, & &1.id)

    if started == 0 do
      {:error,
       "No member of the council started: " <> Enum.map_join(seats, "; ", &seat_error/1) <> "."}
    else
      {:ok,
       %{
         council_id: council.id,
         topic: council.topic,
         members:
           for seat <- seats do
             %{
               helper: label(seat.run.model, seat.run.effort),
               role: seat.run.role,
               session_id: seat.id,
               harness: Atom.to_string(seat.run.harness),
               model: seat.run.model,
               effort: seat.run.effort,
               profile: seat.run.profile,
               daybreak: seat.run.access_program != nil,
               thread: seat.id && thread_url(seat.id),
               error: seat_error(seat)
             }
           end,
         message:
           "Asked a council of #{started} on #{council.topic}.#{waits(Enum.count(seats, &(&1.id && &1.place == :in_line)))} One message with every answer comes to you when all of them finish, so you can end your turn now.#{own_answer(parent)}"
       }}
    end
  end

  defp council_kickoff(run, council, parent) do
    role = if run.role, do: " Your role: #{run.role}.", else: ""

    run.brief <>
      "\n\nYou sit on a council of #{council.size} on #{council.topic}.#{role} Answer once. Ontic sends your answer to your parent with the other members'." <>
      parent_line(parent)
  end

  @doc """
  Persists the secret-screened council answer text onto `sessions.council_answer_text`
  at turn completion so council synthesis survives watcher crashes and host restarts
  without relying on Registry RAM. Never overwrites an already-recorded answer.
  """
  @spec save_council_answer(String.t(), String.t()) :: :ok | {:error, term()}
  def save_council_answer(session_id, text)
      when is_binary(session_id) and is_binary(text) do
    trimmed = String.trim(text)

    if trimmed == "" do
      :ok
    else
      case Ontic.Secrets.screen(trimmed) do
        :clean ->
          persist_council_answer(session_id, trimmed)

        {:found, findings} ->
          persist_council_answer(session_id, Ontic.Secrets.redact(trimmed, findings))

        {:error, reason} ->
          Logger.warning(
            "Could not secret-screen council answer for #{session_id}: #{inspect(reason)}"
          )

          {:error, :secret_scan_unavailable}
      end
    end
  end

  def save_council_answer(_session_id, _text), do: :ok

  defp persist_council_answer(session_id, screened) do
    Repo.update_all(
      from(s in Session, where: s.id == ^session_id and is_nil(s.council_answer_text)),
      set: [council_answer_text: screened, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc """
  Settle a seat once. The last seat stays running until the parent or
  its continuation has the council message. Hold the council lock across
  delivery, but let the parent write its inbox on its own connection.
  """
  @spec finish_council_member(String.t(), String.t(), {:answered, String.t()} | {:ended, term()}) ::
          :ok
  def finish_council_member(cid, id, outcome) do
    if match?({:answered, text} when is_binary(text), outcome) do
      {:answered, text} = outcome
      _ = save_council_answer(id, text)
    end

    key = {{__MODULE__, :council, cid}, self()}

    {members, delivered?} =
      :global.trans(
        key,
        fn ->
          result = if match?({:answered, _}, outcome), do: :answered, else: :ended
          {:ok, {action, members}} = Repo.transaction(fn -> settle(cid, id, result) end)
          delivered? = action == :deliver and deliver_and_mark(cid, members, id, outcome, result)
          {members, delivered?}
        end,
        [node()],
        :infinity
      )

    # Manual settlement can hold a seat lock while waiting for the council.
    if delivered? do
      for seat <- members, seat.council_outcome == :answered, do: close_answered_seat(seat)
    end

    council_changed(members, cid)
    :ok
  end

  defp deliver_and_mark(cid, members, id, outcome, result) do
    inbox = from r in Inbox.Row, where: r.message_id == ^council_message_id(cid)

    delivery =
      if Repo.exists?(inbox),
        do: {:ok, :already_delivered},
        else: deliver_council(cid, members, id, outcome)

    settled? =
      case delivery do
        {:ok, _} ->
          true

        :queued_retry ->
          # Full assembled council summary is durably persisted in HelperDeliver;
          # settle the seat so watchers and Ops.Quiet never deadlock.
          true

        {:error, :undeliverable} ->
          # Parent deleted or archived: settle so council_outcome never stays
          # :running and blocks Ops.Quiet forever.
          Logger.warning("council #{cid} is permanently undeliverable; settling final seat")
          true

        _other ->
          Repo.exists?(inbox)
      end

    if settled? do
      {:ok, _} =
        Repo.transaction(fn ->
          Repo.advisory_lock!("council:" <> cid)
          mark_seat(id, result)
        end)
    end

    settled?
  end

  defp close_answered_seat(seat) do
    Watcher.council_delivered(seat.id)

    # A restart can leave an idle seat without its watcher. Serialize with Resume.
    if seat.status == :idle and is_nil(Runtime.whereis(seat.id)) do
      Runtime.with_launch_lock({:session, seat.id}, fn ->
        if is_nil(Runtime.whereis(seat.id)) and Repo.reload!(seat).status == :idle and
             is_nil(Records.open_turn(seat.id)) and Inbox.waiting(seat.id) == [] do
          Records.end_row!(seat, :finished, DateTime.utc_now())
        end
      end)
    end
  end

  defp settle(cid, id, result) do
    Repo.advisory_lock!("council:" <> cid)

    members =
      Repo.all(from s in Session, where: s.council_id == ^cid, order_by: s.council_position)

    running = for seat <- members, seat.council_outcome == :running, do: seat.id

    cond do
      running == [id] ->
        # Render the final result without publishing it ahead of delivery.
        seats =
          Enum.map(members, fn
            %{id: ^id} = seat -> %{seat | council_outcome: result}
            seat -> seat
          end)

        {:deliver, seats}

      id in running ->
        mark_seat(id, result)
        {:waiting, members}

      true ->
        {:settled, members}
    end
  end

  defp mark_seat(id, result) do
    Repo.update_all(
      from(s in Session, where: s.id == ^id and s.council_outcome == :running),
      set: [council_outcome: result, updated_at: DateTime.utc_now()]
    )
  end

  defp deliver_council(council_id, [first | _] = members, helper_id, outcome) do
    from = %{
      via: "helpers.council",
      council_id: council_id,
      labels: Enum.map(members, &label/1),
      message_id: council_message_id(council_id)
    }

    deliver_with_retry(first.parent_session_id, council_words(members, helper_id, outcome), from)
  end

  @doc """
  The one message a council sends its parent: "Council on <topic>: <n> of
  <m> answered.", then each member in seat order, "<label>, <role>,
  answered:" with its answer, or "<label> ended without an answer: <why>.",
  each with its thread link.
  """
  @spec council_words([Session.t()], String.t() | nil, term()) :: String.t()
  def council_words([first | _] = members, helper_id \\ nil, outcome \\ nil) do
    answers =
      for m <- members, m.council_outcome == :answered, into: %{} do
        {m.id,
         persisted_answer(m) || watcher_text(m.id, helper_id, outcome) ||
           Watcher.council_answer(m.id) || stored_answer(m)}
      end

    head =
      "Council on #{first.council_topic}: #{map_size(answers)} of #{length(members)} answered."

    parts =
      for m <- members do
        name = Enum.join(Enum.filter([label(m), m.council_role], & &1), ", ")
        link = "Its thread: " <> thread_url(m.id)

        case Map.fetch(answers, m.id) do
          {:ok, answer} when is_binary(answer) ->
            "#{name}, answered:\n\n#{answer}\n\n#{link}"

          {:ok, nil} ->
            "#{name}, answered, but Ontic could not read the answer back. Read it in its thread.\n\n#{link}"

          :error ->
            "#{name}, ended without an answer: #{why(seat_reason(m, helper_id, outcome))}.\n\n#{link}"
        end
      end

    Enum.join([head | parts], "\n\n")
  end

  defp persisted_answer(%Session{council_answer_text: text})
       when is_binary(text) and text != "",
       do: text

  defp persisted_answer(_seat), do: nil

  defp watcher_text(id, id, {:answered, text}), do: text
  defp watcher_text(_id, _helper_id, _outcome), do: nil

  defp seat_reason(%Session{id: id} = seat, helper_id, outcome) do
    case council_turn(id) do
      %{stop_reason: stop} when is_map_key(@unanswered_stops, stop) ->
        Map.fetch!(@unanswered_stops, stop)

      turn ->
        case outcome do
          {:ended, reason} when id == helper_id -> reason
          _ when not is_nil(turn) -> :host_restarted
          _ -> seat.end_reason || :no_text
        end
    end
  end

  @doc "The recorded outcome of this council turn, or :superseded while a steer takes precedence."
  @spec council_stop(String.t(), pos_integer()) ::
          :completed
          | :turn_error
          | :context_exhausted
          | :hung
          | :cancelled
          | :no_text
          | :superseded
  def council_stop(id, seq), do: completion(id, :first, council_turn(id), seq)

  @doc "The persisted outcome of the latest single-helper turn."
  @spec single_stop(String.t(), pos_integer()) ::
          :completed
          | :turn_error
          | :context_exhausted
          | :hung
          | :cancelled
          | :no_text
          | :superseded
  def single_stop(id, seq), do: completion(id, :latest, answering_turn(id, :latest), seq)

  defp completion(id, selection, turn, seq) do
    case turn do
      %{seq: ^seq, stop_reason: stop} ->
        Map.get(@unanswered_stops, stop, :completed)

      _ ->
        if superseded_turn?(id, selection, seq) do
          :superseded
        else
          case Repo.one(
                 from t in Turn,
                   where: t.session_id == ^id and t.seq == ^seq and not is_nil(t.ended_at),
                   select: t.stop_reason
               ) do
            nil -> :superseded
            "host_restarted" -> :superseded
            stop -> Map.get(@unanswered_stops, stop, :turn_error)
          end
        end
    end
  end

  defp superseded_turn?(id, selection, seq) do
    council? = selection == :first
    refused = for row <- Inbox.waiting(id), Ontic.Commands.side_chat(row.text), do: row.id

    case Repo.one(from t in Turn, where: t.session_id == ^id and t.seq == ^seq) do
      %Turn{ended_at: %DateTime{} = ended_at} ->
        next = Repo.one(from t in Turn, where: t.session_id == ^id and t.seq == ^(seq + 1))

        next_superseded? =
          case next do
            nil -> false
            %Turn{started_at: started_at} -> not council? or started_at == ended_at
          end

        queued_superseded? =
          case next_started_at(next) do
            %DateTime{} = next_start ->
              Repo.exists?(
                from q in Inbox.Row,
                  where:
                    q.session_id == ^id and q.inserted_at <= ^ended_at and q.id not in ^refused and
                      (is_nil(q.delivered_at) or
                         (q.delivered_at > ^ended_at and q.delivered_at >= ^next_start))
              )

            nil ->
              Repo.exists?(
                from q in Inbox.Row,
                  where:
                    q.session_id == ^id and q.inserted_at <= ^ended_at and q.id not in ^refused and
                      is_nil(q.delivered_at)
              )
          end

        next_superseded? or queued_superseded?

      _ ->
        false
    end
  end

  defp next_started_at(%Turn{started_at: started_at}), do: started_at
  defp next_started_at(nil), do: nil

  defp council_turn(id), do: answering_turn(id, :first)

  defp answering_turn(id, selection) do
    # A later idle follow-up belongs to a single helper, but cannot replace
    # the original council answer. Neither accepts a superseded completion.
    council? = selection == :first

    # A refused /btw never starts a turn. While waiting it still has text.
    # Refusals use inserted_at as delivered_at, so the delivery cannot
    # fall after the end of a turn that had this row waiting.
    refused = for row <- Inbox.waiting(id), Ontic.Commands.side_chat(row.text), do: row.id
    since = (council? && last_reply_at(id)) || ~U[2000-01-01 00:00:00.000000Z]

    # Immediate successors share the end timestamp. After a restart, a
    # queued prompt is delivered in the transaction that starts its turn.
    Repo.one(
      from t in Turn,
        left_join: next in Turn,
        on: next.session_id == t.session_id and next.seq == t.seq + 1,
        left_join: queued in Inbox.Row,
        on:
          queued.session_id == t.session_id and queued.inserted_at <= t.ended_at and
            queued.id not in ^refused and
            (is_nil(queued.delivered_at) or
               (queued.delivered_at > t.ended_at and queued.delivered_at >= next.started_at)),
        where: t.ended_at >= ^since,
        where:
          t.session_id == ^id and t.stop_reason in @completed_stops and not is_nil(t.ended_at) and
            (is_nil(next.id) or (^council? and next.started_at != t.ended_at)) and
            is_nil(queued.id),
        order_by: t.seq,
        limit: 1,
        select: map(t, [:seq, :stop_reason, :via])
    )
  end

  # A seat that asked others answers after the last of them did. An earlier
  # turn only said that it asked.
  @replies ["helpers.answer", "helpers.open", "flows", "workers.notify", "hold decision"]
  defp last_reply_at(id) do
    Repo.one(
      from r in Inbox.Row,
        where: r.session_id == ^id and not is_nil(r.delivered_at),
        where: r.via in @replies or (r.via == "helpers.council" and is_nil(r.sender_session_id)),
        order_by: [desc: r.delivered_at],
        limit: 1,
        select: r.delivered_at
    )
  end

  defp stored_answer(seat) do
    case council_turn(seat.id) do
      %{stop_reason: stop} = turn when stop in @answer_stops -> stored_answer(seat, turn)
      _ -> nil
    end
  end

  defp stored_answer(%Session{id: id, harness: harness, pointer: pointer}, turn)
       when is_map(pointer) do
    with {:ok, messages} <- Ontic.Harness.module(harness).history(pointer),
         groups = history_groups(messages),
         index when is_integer(index) <- history_index(id, turn, groups),
         {_prompt, answer} <- Enum.at(groups, index - 1) do
      answer
    else
      _ -> nil
    end
  end

  defp stored_answer(_member, _turn), do: nil

  # The initial group is a fallback only for histories without user prompts.
  defp history_groups(messages) do
    groups =
      Enum.reduce(messages, [{nil, nil}], fn
        %{role: :user} = message, groups ->
          [{Map.get(message, :text), nil} | groups]

        %{role: :assistant, stopped: true}, groups ->
          groups

        %{role: :assistant, text: text}, [{prompt, _} | rest] = groups when is_binary(text) ->
          case String.trim(text) do
            "" -> groups
            answer -> [{prompt, answer} | rest]
          end

        _, groups ->
          groups
      end)

    case Enum.reverse(groups) do
      [fallback] -> [fallback]
      [_leading | turns] -> turns
    end
  end

  defp history_index(id, %{seq: seq} = turn, groups) do
    {before, later} =
      Repo.all(
        from t in Turn,
          where: t.session_id == ^id and t.seq != ^seq,
          select: {t.seq, t.stop_reason}
      )
      |> Enum.reject(fn {_, stop} -> stop == "cancelled_before_send" end)
      |> Enum.split_with(fn {n, _} -> n < seq end)

    # A failed start or a restart may leave a turn without a prompt.
    # Intersect the possible positions counted from each end of history.
    total = length(groups)
    first = confirmed_prompts(before) + 1
    last = length(before) + 1
    # Extra history after a fully confirmed prefix cannot move its answer.
    # A truncated history can consist entirely of later turns, even open ones.
    latest_safe = total - length(later)
    low = if first == last, do: first, else: max(first, latest_safe)
    high = min(last, total - confirmed_prompts(later))

    case turn.via do
      _ when low > latest_safe -> nil
      "recovery" -> continuation_index(groups, low, high)
      _ when low == high -> low
      _ -> nil
    end
  end

  defp continuation_index(groups, low, high) do
    matches =
      for {{text, _answer}, index} <- Enum.with_index(groups, 1),
          index >= low and index <= high,
          is_binary(text) and String.contains?(text, "[Ontic: recovery]\n\n"),
          do: index

    case matches do
      [index] -> index
      _ -> nil
    end
  end

  defp confirmed_prompts(turns) do
    Enum.count(turns, fn {_, stop} -> stop in @answer_stops end)
  end

  # The parent's thread page redraws its waits and the rail; the topic is
  # its thread's, so it survives a harness switch on the parent.
  defp council_changed([%Session{parent_session_id: parent_id} | _], council_id)
       when is_binary(parent_id),
       do: announce_council(Repo.get(Session, parent_id), council_id)

  defp council_changed(_members, _council_id), do: :ok

  @doc """
  Tells the thread page of `parent` that council `council_id` moved, as
  `{:thread, topic, {:council, id}}`: a coarse nudge that carries no text.
  """
  @spec announce_council(Session.t() | nil, String.t()) :: :ok
  def announce_council(parent, council_id) do
    case thread_topic(parent) do
      nil ->
        :ok

      topic ->
        Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, {:council, council_id}})
    end
  end

  @doc "The topic of the thread page that shows `session`, or nil."
  @spec thread_topic(Session.t() | nil) :: String.t() | nil
  def thread_topic(%Session{kind: :chat, thread_id: id}) when is_binary(id),
    do: Ontic.Env.test_topic("thread:project:" <> id)

  def thread_topic(%Session{kind: :chat, agent_id: id}),
    do: Ontic.Env.test_topic("thread:chat:" <> id)

  def thread_topic(%Session{kind: :worker, ticket_ref: ref}) when is_binary(ref),
    do: Ontic.Env.test_topic("thread:worker:" <> ref)

  def thread_topic(%Session{kind: :helper, id: id}),
    do: Ontic.Env.test_topic("thread:helper:" <> id)

  def thread_topic(_session), do: nil

  @doc "An effort level by its word, as the session row stores it."
  @spec effort(String.t() | atom() | nil) :: atom() | nil
  def effort(nil), do: nil
  def effort(level) when is_atom(level), do: level
  def effort(level) when is_binary(level), do: Map.get(@efforts, level)

  ## Words

  @doc """
  A thread's words for a `helpers.ask` call, over `Ontic.Activity`'s:
  "Asked Gemini 4 Neon xhigh · Antigravity · gemini-4-neon · xhigh", and
  for a `helpers.council` call "Asked a council on <topic> · 4 agents".
  Any other call comes back as it was.
  """
  @spec call_words(map(), map() | nil) :: map()
  def call_words(%{tool: "helpers.ask"} = call, input) when is_map(input) do
    harness =
      case harness(input["harness"]) do
        {:ok, harness} -> harness
        {:error, _} -> nil
      end

    daybreak? = input["daybreak"] == true

    # Which model Daybreak picked stands in the answer alone.
    model =
      text(input["model"]) || if(harness && !daybreak?, do: Models.default_model(harness))

    effort = text(input["effort"])

    parts =
      [
        label(model, effort),
        harness && Models.name(harness),
        model,
        effort,
        if(daybreak?, do: "Daybreak")
      ]
      |> Enum.filter(&is_binary/1)

    Map.merge(call, %{
      verb: "Asked",
      running: "Asking",
      prep: nil,
      target: Enum.join(parts, " · "),
      mono?: false,
      icon: "hero-chat-bubble-left-right-micro",
      clause: "asked another agent",
      many: "asked %n agents"
    })
  end

  def call_words(%{tool: "helpers.council"} = call, input) when is_map(input) do
    count = if is_list(input["members"]), do: length(input["members"])

    Map.merge(call, %{
      verb: "Asked a council",
      running: "Asking a council",
      prep: if(text(input["topic"]), do: "on"),
      target:
        Enum.join(Enum.filter([text(input["topic"]), count && "#{count} agents"], & &1), " · "),
      mono?: false,
      icon: "hero-user-group-micro",
      clause: "asked a council",
      many: "asked %n councils"
    })
  end

  def call_words(call, _input), do: call

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp text(_value), do: nil

  ## Answers

  @doc """
  The end of helper `state`'s ask (`:helper_id`, `:parent_id`, `:label`):
  `{:answered, text}` or `{:ended, reason}`. Shows the line in the
  parent's thread, sends the parent its message and closes the parent's
  work item. The helper itself stays as it is: live for the owner's next
  message, or ended already.
  """
  @spec finish(map(), {:answered, String.t()} | {:ended, term()}) :: :ok
  def finish(%{helper_id: id, parent_id: nil, label: label}, outcome),
    do: Guest.tell(id, guest_words("#{label} on #{Ontic.Instances.name()}", outcome))

  def finish(%{helper_id: id, parent_id: parent_id, label: label} = state, outcome) do
    {text, line} = words(label, id, outcome)

    info = %{
      helper_id: id,
      label: label,
      harness: Map.get(state, :harness),
      outcome: elem(outcome, 0),
      line: line
    }

    # The parent's thread draws the line before the message can start the
    # parent's next turn, so the reply always follows it.
    shown(parent_id, info)
    to = deliver(parent_id, text, id)
    if to && to != parent_id, do: shown(to, info)
    _ = Runtime.work(parent_id, {:work_done, %{work_id: work_id(id), status: :completed}})

    if to && to != parent_id,
      do: _ = Runtime.work(to, {:work_done, %{work_id: work_id(id), status: :completed}})

    :ok
  end

  @doc """
  What a parent reads when its helper ends, and the thread's line for it:
  "<label> answered:" with the full answer, or
  "<label> ended without an answer: <why>." Both end with the helper's
  thread link.
  """
  @spec words(String.t(), String.t(), {:answered, String.t()} | {:ended, term()}) ::
          {String.t(), String.t()}
  def words(label, id, {:answered, answer}) do
    url = thread_url(id)

    {"#{label} answered:\n\n#{answer}\n\nIts thread: #{url}", "#{label} answered."}
  end

  def words(label, id, {:ended, reason}) do
    line = "#{label} ended without an answer: #{why(reason)}."
    {line <> "\n\nIts thread: " <> thread_url(id), line}
  end

  # The link to its thread is one of this machine, so it stays out.
  defp guest_words(label, {:answered, answer}), do: "#{label} answered:\n\n#{answer}"

  defp guest_words(label, {:ended, reason}),
    do: "#{label} ended without an answer: #{why(reason)}."

  @doc "Why a helper ended without an answer, in words."
  @spec why(term()) :: String.t()
  def why(:host_restarted), do: "Ontic restarted"
  def why(:crashed), do: "it crashed"
  def why(:quota), do: "its harness ran out of quota"
  def why(:login_expired), do: "its harness's login expired"
  def why(:hung), do: "it stopped responding"

  def why(:ended_by_owner),
    do: "#{Ontic.Identity.display_name()} ended it"

  def why(:harness_switched), do: "its harness changed"
  def why(:idle), do: "it sat idle"
  def why(:no_text), do: "its turn ended with no text"
  def why(:turn_error), do: "its turn ended with an error"
  def why(:context_exhausted), do: "it ran out of context"
  def why(:cancelled), do: "its turn was stopped"
  def why(:finished), do: "it finished without a reply"
  def why(text) when is_binary(text), do: text
  def why(_reason), do: "it hit an error"

  @doc """
  Sends a helper's answer to session `id` under a stable message id.
  A session that has ended continues first (`relaunch/3`): a chat session
  through its agent's live session or a new one that resumes it, in the
  same project thread when it ran in one, as a hold's decision does; a
  worker through its ticket's live session or one that resumes it; any
  other keeps the message in its inbox. Returns the id of the session that
  took it.
  """
  @spec deliver(String.t(), String.t(), String.t()) :: String.t() | nil
  def deliver(id, text, helper_id) do
    from = %{
      session_id: helper_id,
      via: "helpers.answer",
      message_id: answer_id(helper_id)
    }

    case deliver_with_retry(id, text, from) do
      {:ok, target_id} when is_binary(target_id) -> target_id
      _ -> nil
    end
  end

  @doc false
  def deliver_retry(parent_id, text, from) do
    if Repo.exists?(from r in Inbox.Row, where: r.message_id == ^from.message_id) do
      {:ok, :already_delivered}
    else
      case send_to_result(parent_id, text, from) do
        {:ok, target_id} ->
          if helper_id = from[:session_id] do
            _ =
              Runtime.work(
                parent_id,
                {:work_done, %{work_id: work_id(helper_id), status: :completed}}
              )

            if target_id != parent_id do
              _ =
                Runtime.work(
                  target_id,
                  {:work_done, %{work_id: work_id(helper_id), status: :completed}}
                )
            end
          end

          {:ok, target_id}

        {:error, :undeliverable} ->
          {:error, :undeliverable}

        {:error, {:transient, reason}} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Sends `text` to the thread of session `parent_id` now, or keeps it in
  `Ontic.Jobs.HelperDeliver` until that thread can take it.
  """
  @spec deliver_with_retry(String.t(), String.t(), map()) ::
          {:ok, String.t()} | :queued_retry | {:error, term()}
  def deliver_with_retry(parent_id, text, from) do
    case send_to_result(parent_id, text, from) do
      {:ok, target_id} ->
        {:ok, target_id}

      {:error, :undeliverable} ->
        undelivered(parent_id, text, from)
        {:error, :undeliverable}

      {:error, {:transient, reason}} ->
        Logger.warning(
          "helper delivery #{from.message_id} to #{parent_id} transiently failed (#{inspect(reason)}); enqueueing durable retry"
        )

        case Ontic.Jobs.HelperDeliver.enqueue(parent_id, text, from) do
          {:ok, _job} -> :queued_retry
          {:error, err} -> {:error, err}
        end
    end
  end

  @doc """
  Shows the owner under Needs you that nobody could take an answer. The answer
  itself stays in the thread of the helper that wrote it.
  """
  @spec undelivered(String.t(), String.t(), map()) :: :ok
  def undelivered(parent_id, text, from) do
    # "Claude Opus answered:", or why it could not.
    said = text |> String.split("\n", parts: 2) |> hd() |> String.trim_trailing(":")

    Pending.undelivered(
      from.message_id,
      String.trim_trailing(said, ".") <> ". The thread that asked could not take it.",
      # A helper on another machine has no thread here to open.
      if(from[:instance], do: parent_id, else: from[:session_id] || parent_id)
    )
  end

  defp send_to_result(id, text, from) do
    case Repo.get(Session, id) do
      nil ->
        {:error, :undeliverable}

      parent ->
        if archived_thread?(parent),
          do: {:error, :undeliverable},
          else: send_to_parent(parent, text, from)
    end
  end

  defp archived_thread?(%Session{thread_id: nil}), do: false

  defp archived_thread?(%Session{thread_id: tid}) do
    case Ontic.Threads.get(tid) do
      nil -> true
      %{archived_at: %DateTime{}} -> true
      _ -> false
    end
  end

  defp send_to_parent(%Session{id: id} = parent, text, from) do
    case Runtime.send_peer(id, text, from) do
      :ok ->
        {:ok, id}

      {:error, :not_live} ->
        if received?(id, from.message_id),
          do: {:ok, id},
          else: relaunch(parent, text, from)

      {:error, reason} ->
        if received?(id, from.message_id),
          do: {:ok, id},
          else: {:error, {:transient, reason}}
    end
  end

  # The parent can commit its inbox row and exit before acknowledging the call.
  defp received?(id, message_id) do
    Repo.exists?(from r in Inbox.Row, where: r.session_id == ^id and r.message_id == ^message_id)
  end

  defp relaunch(%Session{kind: :chat, thread_id: tid} = parent, text, from) when is_binary(tid) do
    case Ontic.Threads.get(tid) do
      nil ->
        {:error, :undeliverable}

      %{archived_at: %DateTime{}} ->
        {:error, :undeliverable}

      thread ->
        case Onward.where({:thread, tid}) do
          nil -> relaunch_thread(thread, text, from)
          place -> passed_on(place, parent, text, from)
        end
    end
  end

  defp relaunch(%Session{kind: :chat} = session, text, from) do
    launch_result =
      case Runtime.lookup({:chat, session.agent_id}) do
        live_id when is_binary(live_id) -> {:ok, live_id}
        nil -> Runtime.start_session(session.agent_id, kind: :chat, thread_id: nil)
      end

    continued(launch_result, text, from)
  end

  defp relaunch(%Session{kind: :worker, ticket_ref: ref} = session, text, from)
       when is_binary(ref) do
    launch_result =
      cond do
        live_id = Runtime.lookup({:worker, ref}) ->
          {:ok, live_id}

        live_row = Workers.live_session(ref) ->
          case Runtime.wake_for_message(live_row) do
            :unchanged -> {:ok, live_row.id}
            {:ok, id} -> {:ok, id}
            {:error, reason} -> {:error, reason}
          end

        true ->
          Runtime.start_session(session.agent_id,
            resume: session,
            ticket_ref: ref,
            worktree: session.worktree
          )
      end

    continued(launch_result, text, from)
  end

  defp relaunch(%Session{status: status} = session, text, from) when status != :ended do
    case Runtime.wake_for_message(session) do
      :unchanged -> {:error, {:transient, :not_live}}
      {:ok, id} -> continued({:ok, id}, text, from)
      {:error, reason} -> classify_relaunch_error(reason)
    end
  end

  # The helper that asked is gone, so the agent that asked it takes the answer.
  defp relaunch(%Session{kind: :helper, parent_session_id: parent}, text, from)
       when is_binary(parent),
       do: send_to_result(parent, text, from)

  defp relaunch(%Session{}, _text, _from), do: {:error, :undeliverable}

  defp relaunch_thread(%{id: tid} = thread, text, from) do
    launch_result =
      case Runtime.lookup({:thread, tid}) do
        live_id when is_binary(live_id) ->
          {:ok, live_id}

        nil ->
          # Use the thread's current agent_id (pilot switches keep the thread).
          Runtime.start_session(thread.agent_id, kind: :chat, thread_id: tid)
      end

    continued(launch_result, text, from)
  end

  defp passed_on(place, parent, text, from) do
    # The helper stays here, so the answer names the conversation it came to.
    from = Map.put(from, :session_id, parent.id)

    case Onward.pass_on(place, {:thread, parent.thread_id}, text, from, from.message_id) do
      :ok -> {:ok, parent.id}
      {:error, reason} -> {:error, {:transient, reason}}
    end
  end

  defp continued({:ok, id}, text, from) do
    case Runtime.send_peer(id, text, from) do
      :ok ->
        {:ok, id}

      {:error, reason} ->
        if received?(id, from.message_id),
          do: {:ok, id},
          else: {:error, {:transient, reason}}
    end
  end

  defp continued({:error, reason}, _text, _from), do: classify_relaunch_error(reason)

  defp classify_relaunch_error(reason)
       when reason in [:archived, :no_thread, :gone, :not_found],
       do: {:error, :undeliverable}

  defp classify_relaunch_error(reason), do: {:error, {:transient, reason}}

  # The parent's thread draws the line at once; a reload reads it from the
  # message the parent took (OnticWeb.ThreadLive).
  defp shown(to, info), do: told(to, {:helper, info})

  defp told(nil, _event), do: :ok

  defp told(to, event),
    do: Phoenix.PubSub.broadcast(Ontic.PubSub, Runtime.topic(to), {:session, to, event})

  @doc """
  Tells the caller of helper `row`, which owed it an answer and could not
  go on after a restart (Recovery): "<label> ended without an answer:
  Ontic restarted." A watcher Recovery started for a launch that then
  failed stops first, and the work item it opened on the caller closes.
  A council member settles its seat as ended instead
  (`finish_council_member/3`), so its parent still gets one message for
  the whole council.
  """
  @spec restarted(Session.t()) :: :ok
  def restarted(%Session{kind: :helper, council_id: cid} = row) when is_binary(cid) do
    _ = Watcher.stop(row.id)
    finish_council_member(cid, row.id, {:ended, :host_restarted})
  end

  def restarted(%Session{kind: :helper, parent_session_id: parent_id} = row)
      when is_binary(parent_id) do
    with :ok <- Watcher.stop(row.id),
         do: Runtime.work(parent_id, {:work_done, %{work_id: work_id(row.id), status: :failed}})

    {text, _line} = words(label(row), row.id, {:ended, :host_restarted})
    _ = deliver(parent_id, text, row.id)
    :ok
  end

  def restarted(%Session{kind: :helper, parent_session_id: nil} = row) do
    _ = Watcher.stop(row.id)
    if asked?(row), do: finish(watched(row, nil), {:ended, :host_restarted}), else: :ok
  end

  def restarted(_row), do: :ok
end
