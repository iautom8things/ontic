defmodule Ontic.CommandRoutines do
  @moduledoc """
  Command routines (ontic.command_routines): scripts that run on a schedule, or
  when somebody starts them, with no agent and no tokens. An agent hears only
  what a script has to say, the start of a failure and its end.

  This is the only door for pages, tools and holds. Every change broadcasts
  `{:command_routine, routine_id, run_id}` on `topic/0` after its commit, with nil
  for the row that did not change. While a run goes on, its Keeper sends
  `{:command_log, run_id, last_line}` there when the log grew.

  An agent acts as `{:agent, agent_id, session_id}` and the owner as `:owner`.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ecto.Changeset
  alias Ontic.{Agents, Attention, Instances, Repo, Schedules, Secrets}
  alias Ontic.CommandRoutines.{Environment, Keeper, Limits, Routine, Run, Runs, Slots}
  alias Ontic.Jobs.CommandTell
  alias Ontic.Schedules.Cadence

  @type by :: :owner | {:agent, agent_id :: String.t(), session_id :: String.t()}
  @type refusal :: {:refused, String.t()}
  @type save_error ::
          Ecto.Changeset.t()
          | refusal()
          | {:secret, field :: atom(), String.t()}
          | :unscreened
          | :pick_domain

  @topic "command_routines"

  # What an integer column holds. The owner's numbers have no other upper bound.
  @largest 2_147_483_647

  @fields [
    :name,
    :script,
    :folder,
    :environment,
    :cron,
    :time_limit_minutes,
    :retries,
    :retry_minutes,
    :agent_id,
    :instruction,
    :delivery,
    :domain
  ]
  # A run's columns without its long texts.
  @light Run.__schema__(:fields) -- [:script, :environment, :result]

  @domains %{"work" => :work, "personal" => :personal}
  @deleted {:refused, "That routine was deleted."}
  @no_schedule {:refused, "It has no schedule, so there is nothing to pause."}
  @secret "This looks like a password. Ontic keeps this text and the log as written, " <>
            "backups included. Read it from the keychain inside the script instead."

  @doc "The pubsub topic of routines and runs."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc "Tells pages that a routine, a run or both changed. Call it after the commit."
  @spec broadcast(String.t() | nil, String.t() | nil) :: :ok
  def broadcast(routine_id, run_id),
    do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:command_routine, routine_id, run_id})

  ## Read

  @doc "The routines not deleted, oldest first."
  @spec list() :: [Routine.t()]
  def list,
    do: Repo.all(from r in Routine, where: is_nil(r.deleted_at), order_by: r.inserted_at)

  @doc "Routine `id`, deleted or not, or nil."
  @spec get(String.t()) :: Routine.t() | nil
  def get(id), do: fetch(Routine, id)

  @doc "Run `id`, or nil."
  @spec get_run(String.t()) :: Run.t() | nil
  def get_run(id), do: fetch(Run, id)

  defp fetch(schema, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(schema, id)
      :error -> nil
    end
  end

  @doc "Routine `id`'s newest `limit` runs, newest first."
  @spec runs(String.t(), pos_integer()) :: [Run.t()]
  def runs(id, limit \\ 50) do
    Repo.all(
      from r in Run,
        where: r.routine_id == ^id,
        order_by: [desc: r.inserted_at],
        limit: ^limit
    )
  end

  @doc "Each routine's newest run, by routine id, in one statement."
  @spec latest_runs([String.t()]) :: %{String.t() => Run.t()}
  def latest_runs([]), do: %{}

  def latest_runs(ids) do
    newest =
      from(r in Run, where: r.routine_id in ^ids)
      |> Repo.newest([:routine_id], desc: :inserted_at, desc: :id)

    Repo.all(from r in Run, where: r.id in subquery(newest))
    |> Map.new(&{&1.routine_id, &1})
  end

  @doc """
  Each routine's newest `limit` runs, newest first, by routine id, in one
  statement. They come without script, environment and result, for the strip.
  """
  @spec recent_runs([String.t()], pos_integer()) :: %{String.t() => [Run.t()]}
  def recent_runs([], _limit), do: %{}

  def recent_runs(ids, limit) do
    newest = [desc: :inserted_at, desc: :id]

    placed =
      from r in Run,
        where: r.routine_id in ^ids,
        windows: [routine: [partition_by: r.routine_id, order_by: ^newest]],
        select: %{id: r.id, place: over(row_number(), :routine)}

    Repo.all(
      from r in Run,
        join: p in subquery(placed),
        on: p.id == r.id,
        where: p.place <= ^limit,
        order_by: ^newest,
        select: struct(r, ^@light)
    )
    |> Enum.group_by(& &1.routine_id)
  end

  @doc "The median length of routine `id`'s last 10 good runs in milliseconds, nil under 3 of them."
  @spec usual_ms(String.t()) :: pos_integer() | nil
  def usual_ms(id) do
    lengths =
      Repo.all(
        from r in Run,
          where:
            r.routine_id == ^id and r.outcome == "ok" and r.trigger != "test" and
              not is_nil(r.started_at),
          order_by: [desc: r.inserted_at],
          limit: 10,
          select: {r.started_at, r.finished_at}
      )
      |> Enum.map(fn {from, to} -> max(DateTime.diff(to, from, :millisecond), 1) end)
      |> Enum.sort()

    if length(lengths) >= 3, do: Enum.at(lengths, div(length(lengths), 2))
  end

  @doc "Whether this Ontic starts and follows commands. A stage, a lane, a quiet boot and a test do not."
  @spec background?() :: boolean()
  def background?, do: Ontic.Env.get(:start_background, true) == true

  @doc """
  Whether a routine may be started here, now. A stage and a quiet boot may not, since
  they stand beside the live Ontic. A lane and a test may: the run waits there with
  nothing to follow it.
  """
  @spec startable?() :: boolean()
  def startable?, do: Ontic.Env.get(:start_background, true) not in [:quiet, :stage]

  ## Write

  @doc """
  A changeset over `routine` with `attrs`, checked as a save checks it but for
  secrets and the agent's profile. The form reads its errors.
  """
  @spec change(Routine.t(), map()) :: Ecto.Changeset.t()
  def change(%Routine{} = routine, attrs) do
    routine
    |> Changeset.cast(attrs, @fields, message: fn field, _meta -> cast_error(field) end)
    |> clean(:name, &one_line/1)
    |> clean(:script, &unix_lines/1)
    |> clean(:environment, &unix_lines/1)
    |> clean(:folder, &String.trim/1)
    |> clean(:instruction, &String.trim/1)
    |> clean(:cron, &Cadence.normalize/1)
    |> Changeset.validate_required([:script], message: "Write the command to run.")
    |> Changeset.validate_required([:name], message: "Name the routine.")
    |> check(:name, &(String.length(&1) <= Limits.name_characters()), "Use a shorter name.")
    |> check(
      :script,
      &(byte_size(&1) <= Limits.script_bytes()),
      "The command is over 64 KB. Put it in a file and run that."
    )
    |> check(
      :environment,
      &(byte_size(&1) <= Limits.environment_bytes()),
      "The environment is over 16 KB."
    )
    |> check(:folder, &(&1 =~ ~r"\A(/|~(/|\z))"), "Start the folder with / or ~.")
    |> check(:time_limit_minutes, &(&1 in 1..@largest), cast_error(:time_limit_minutes))
    |> check(:retries, &(&1 in 0..@largest), cast_error(:retries))
    |> check(:retry_minutes, &(&1 in 1..@largest), cast_error(:retry_minutes))
    |> check(:agent_id, &Schedules.agent/1, cast_error(:agent_id))
    |> Changeset.validate_change(:environment, &read_environment/2)
    |> Changeset.validate_change(:cron, &read_cron(&1, &2))
    |> savable()
  end

  defp cast_error(:time_limit_minutes), do: "Give it whole minutes, 1 or more."
  defp cast_error(:retries), do: "Give it a whole number, 0 or more."
  defp cast_error(:retry_minutes), do: "Wait whole minutes, 1 or more."
  defp cast_error(:agent_id), do: "Pick one of your chat agents."
  defp cast_error(_field), do: nil

  # A blank field of a saved routine changes to nil.
  defp clean(changeset, field, fun),
    do: Changeset.update_change(changeset, field, &(&1 && fun.(&1)))

  defp one_line(text), do: text |> String.split() |> Enum.join(" ")
  defp unix_lines(text), do: String.replace(text, "\r\n", "\n")

  defp check(changeset, field, good?, message) do
    Changeset.validate_change(changeset, field, fn field, value ->
      if good?.(value), do: [], else: [{field, message}]
    end)
  end

  defp read_environment(field, text) do
    case Environment.parse(text) do
      {:ok, _pairs} -> []
      {:error, _line, message} -> [{field, message}]
    end
  end

  defp read_cron(field, cron) do
    case Cadence.check(cron) do
      :ok -> []
      {:error, message} -> [{field, message}]
    end
  end

  # Postgres takes neither NUL nor broken UTF-8, and says so by raising.
  defp savable(changeset) do
    Enum.reduce([:name, :script, :folder, :environment, :instruction], changeset, fn field, acc ->
      check(
        acc,
        field,
        &(String.valid?(&1) and not String.contains?(&1, <<0>>)),
        "It holds a character Ontic can't save."
      )
    end)
  end

  @doc """
  Saves a new routine from `attrs` with string keys: name, script, folder,
  environment, cron, time_limit_minutes, retries, retry_minutes, agent_id,
  instruction, delivery and domain. A blank cron means only when started.

  A secret answers `{:secret, field, text}`. With no verdict it saves and logs a
  warning, or answers `:unscreened` and saves nothing with `verdict: :required`. The
  scan runs before the transaction, never inside it.

  Options: `:now`, `:verdict`, `:allow_secret` (true skips the scan), `:proposed_by` (an agent
  id) and `:tests` (ids of finished tests that become its first runs).
  """
  @spec create(map(), keyword()) :: {:ok, Routine.t()} | {:error, save_error()}
  def create(attrs, opts \\ []), do: save(%Routine{}, attrs, opts)

  @doc "Saves changes to `routine`, with `create/2`'s attrs and options. An open run keeps its copies."
  @spec update(Routine.t(), map(), keyword()) :: {:ok, Routine.t()} | {:error, save_error()}
  def update(%Routine{} = routine, attrs, opts \\ []), do: save(routine, attrs, opts)

  defp save(routine, attrs, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    changeset = change(routine, attrs)

    with {:ok, wanted} <- Changeset.apply_action(changeset, :save),
         :ok <- if(opts[:allow_secret], do: :ok, else: screen(changeset.changes, opts)),
         {:ok, place} <- place(wanted.agent_id, wanted.domain && to_string(wanted.domain)) do
      changes = changeset.changes |> Map.merge(place) |> Map.merge(proposer(opts))

      Repo.transaction(fn ->
        saved = routine |> current() |> write!(changes, now)
        adopt(opts[:tests] || [], saved.id)
        saved
      end)
      |> announce()
    end
  end

  defp proposer(opts),
    do: if(id = opts[:proposed_by], do: %{proposed_by_agent_id: id}, else: %{})

  # A page can hold a routine since before a run changed its row.
  defp current(%Routine{id: nil} = new), do: new
  defp current(%Routine{id: id}), do: Runs.lock(id) || Repo.rollback(@deleted)

  defp write!(routine, changes, now) do
    changeset = routine |> Changeset.change(changes) |> new_listener() |> without_schedule()
    saved = Repo.insert_or_update!(changeset)

    # A save that keeps the time also keeps the slot that is due this second.
    if is_nil(routine.id) or Changeset.changed?(changeset, :cron),
      do: Slots.wait!(saved, now),
      else: saved
  end

  # A new agent has heard nothing yet, and the old one's thread is not its own.
  defp new_listener(changeset) do
    if Changeset.changed?(changeset, :agent_id),
      do:
        Changeset.change(changeset,
          thread_id: nil,
          told_digest: nil,
          told_at: nil,
          failure_told_at: nil
        ),
      else: changeset
  end

  # Without a time there is no switch, so nobody could turn a paused one on again.
  defp without_schedule(changeset) do
    if Changeset.get_field(changeset, :cron),
      do: changeset,
      else: Changeset.change(changeset, enabled: true, paused_by: nil, pause_note: nil)
  end

  defp adopt(ids, routine_id) do
    Repo.update_all(
      from(r in Run,
        where:
          r.id in ^ids and is_nil(r.routine_id) and r.trigger == "test" and
            not is_nil(r.finished_at)
      ),
      set: [routine_id: routine_id]
    )
  end

  # One scan of all new text, since each takes seconds on a busy machine. The
  # finding's place says which field it is in.
  defp screen(changes, opts) do
    texts =
      for field <- [:script, :name, :instruction, :environment],
          text = changes[field],
          do: {field, text}

    case scan(Enum.map_join(texts, "\n", &elem(&1, 1))) do
      :clean ->
        :ok

      {:found, [%{start: start} | _more]} ->
        {:error, {:secret, field_at(texts, start), @secret}}

      {:error, _reason} ->
        if opts[:verdict] == :required do
          {:error, :unscreened}
        else
          Logger.warning("a command routine was saved unscreened: no verdict from the scanner")
          :ok
        end
    end
  end

  defp scan(""), do: :clean
  defp scan(text), do: Secrets.screen(text)

  # Spans count codepoints, and a line break stands between two fields.
  defp field_at([{field, _last}], _start), do: field

  defp field_at([{field, text} | rest], start) do
    length = length(String.codepoints(text))
    if start < length, do: field, else: field_at(rest, start - length - 1)
  end

  @doc """
  Pauses or resumes a routine. A run that is going on finishes first, and one that
  waits for its next try ends. Options: `:by` ("owner" or an agent's slug), `:note`
  and `:now`. Pausing a paused routine changes nothing, not even who paused it.
  """
  @spec set_enabled(Routine.t(), boolean(), keyword()) :: {:ok, Routine.t()} | {:error, refusal()}
  def set_enabled(%Routine{} = routine, enabled, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    change_routine(routine, fn
      %Routine{cron: nil} -> Repo.rollback(@no_schedule)
      %Routine{enabled: ^enabled} = same -> same
      routine -> switch!(routine, enabled, opts, now)
    end)
  end

  defp switch!(routine, true, _opts, now) do
    routine
    |> Changeset.change(enabled: true, paused_by: nil, pause_note: nil)
    |> Repo.update!()
    |> Slots.wait!(now)
  end

  defp switch!(routine, false, opts, now) do
    paused =
      routine
      |> Changeset.change(
        enabled: false,
        paused_by: Keyword.get(opts, :by, "owner"),
        pause_note: opts[:note]
      )
      |> Repo.update!()
      |> Slots.wait!(now)

    if run = Runs.pause!(paused), do: Repo.after_commit(fn -> Keeper.poke(run.id) end)
    Repo.reload!(paused)
  end

  @doc "Marks a routine deleted and stops its open run. `restore/1` brings the routine back for a day."
  @spec delete(Routine.t()) :: {:ok, Routine.t()}
  def delete(%Routine{} = routine) do
    now = DateTime.utc_now()

    result =
      change_routine(routine, fn locked ->
        if run = Runs.open(locked.id), do: stop(run.id, :owner)

        locked
        |> Repo.reload!()
        |> Changeset.change(deleted_at: now)
        |> Repo.update!()
        |> Slots.wait!(now)
      end)

    with {:error, @deleted} <- result, do: {:ok, %{routine | deleted_at: now}}
  end

  @doc "Takes a delete back."
  @spec restore(String.t()) :: {:ok, Routine.t()} | {:error, :gone}
  def restore(id) do
    with %Routine{} = routine <- get(id),
         {:ok, routine} <-
           change_routine(routine, fn routine ->
             routine
             |> Changeset.change(deleted_at: nil)
             |> Repo.update!()
             |> Slots.wait!(DateTime.utc_now())
           end) do
      {:ok, routine}
    else
      _gone -> {:error, :gone}
    end
  end

  defp change_routine(routine, fun),
    do: Repo.transaction(fn -> routine |> current() |> fun.() end) |> announce()

  # Home names a failing routine, and only while it is enabled and there.
  defp announce({:ok, %Routine{id: id}} = saved) do
    told(id, nil)
    saved
  end

  defp announce({:error, _refusal} = error), do: error

  @doc """
  The project and domain of a routine whose agent is `agent_id`. With no agent it is
  the only domain this host serves, else `domain`, else `{:error, :pick_domain}`.
  """
  @spec place(String.t() | nil, String.t() | nil) ::
          {:ok, %{project_id: String.t() | nil, domain: :work | :personal}}
          | {:error, refusal() | :pick_domain}
  def place(nil, domain) do
    case {Instances.local_domains(), @domains[domain]} do
      {[only], _domain} -> {:ok, %{project_id: nil, domain: only}}
      {_several, nil} -> {:error, :pick_domain}
      {_several, domain} -> {:ok, %{project_id: nil, domain: domain}}
    end
  end

  def place(agent_id, _domain) do
    if Schedules.agent(agent_id),
      do: Schedules.place(agent_id),
      else: {:error, {:refused, cast_error(:agent_id)}}
  end

  ## Run

  @doc "Starts a routine now. Its next slot stays. An open run answers `{:running, run}`."
  @spec run_now(Routine.t(), by()) :: {:ok, Run.t()} | {:error, {:running, Run.t()} | refusal()}
  def run_now(%Routine{} = routine, by), do: start(routine, & &1, asked(by))

  defp asked(:owner), do: %{trigger: "manual"}

  defp asked({:agent, agent_id, session_id}),
    do: %{trigger: "agent", asked_by_agent_id: agent_id, asked_by_session_id: session_id}

  @doc """
  Runs a draft once, with the attrs of `create/2`. It tells nobody and counts in no
  streak. Option: `:routine_id` for the draft of a saved routine.
  """
  @spec test(map(), keyword()) ::
          {:ok, Run.t()} | {:error, Ecto.Changeset.t() | {:running, Run.t()} | refusal()}
  def test(attrs, opts \\ []) do
    routine = if id = opts[:routine_id], do: get(id), else: %Routine{}

    if routine do
      changeset = change(routine, attrs)

      with {:ok, _draft} <- Changeset.apply_action(changeset, :test),
           do: start(routine, &struct!(&1, changeset.changes), %{trigger: "test"})
    else
      {:error, @deleted}
    end
  end

  defp start(routine, draft, fields) do
    if startable?() do
      Repo.transaction(fn ->
        case current(routine) do
          %Routine{deleted_at: nil} = routine -> routine |> draft.() |> Runs.begin(fields)
          _deleted -> Repo.rollback(@deleted)
        end
      end)
      |> started()
    else
      {:error, {:refused, "This Ontic only shows what is there, so it starts no commands."}}
    end
  end

  # An approval starts a run too, and its transaction may still be open here.
  defp started({:ok, {:ok, run}}) do
    Repo.after_commit(fn ->
      broadcast(run.routine_id, run.id)
      Keeper.ensure(run)
    end)

    {:ok, run}
  end

  defp started({:ok, {:running, run}}), do: {:error, {:running, run}}
  defp started({:error, refusal}), do: {:error, refusal}

  @doc "Asks run `id` to stop. The runner gives it 30 seconds to clean up."
  @spec stop(String.t(), by()) :: {:ok, Run.t()} | {:error, :ended}
  def stop(run_id, by) do
    {slug, name} = who(by)

    with {:ok, run} <- Runs.stop(run_id, slug, "Stopped by #{name}.") do
      Repo.after_commit(fn -> Keeper.poke(run.id) end)
      {:ok, run}
    end
  end

  defp who(:owner), do: {"owner", "the owner"}

  defp who({:agent, agent_id, _session_id}) do
    case Agents.get(agent_id) do
      nil -> {"agent", "an agent"}
      agent -> {agent.slug, agent.name}
    end
  end

  ## Tell

  @doc "Sends what run `id` said once more, under a new message id."
  @spec send_again(String.t()) :: {:ok, Run.t()} | {:error, refusal()}
  def send_again(run_id) do
    result =
      Repo.transaction(fn ->
        with %Run{} = run <- get_run(run_id),
             %Run{} = run <- Repo.one(from r in Run, where: r.id == ^run.id, lock: "FOR UPDATE"),
             :ok <- sendable(run) do
          send_again!(run)
        else
          nil -> Repo.rollback({:refused, "That run is gone."})
          refusal -> Repo.rollback(refusal)
        end
      end)

    with {:ok, run} <- result, do: told(run.routine_id, run.id)
    result
  end

  defp sendable(%Run{tell: tell} = run) when tell in ["same", "failed"] do
    routine = run.routine_id && get(run.routine_id)

    if run.asked_by_session_id || (routine && routine.agent_id),
      do: :ok,
      else: {:refused, "Nobody is picked to hear about this routine."}
  end

  defp sendable(%Run{tell: "pending"}), do: {:refused, "It is on its way already."}
  defp sendable(%Run{tell: "sent"}), do: {:refused, "It was sent already."}
  defp sendable(%Run{tell: "home"}), do: {:refused, "It waits for you on Home."}
  defp sendable(_run), do: {:refused, "There is nothing to send."}

  # The job that just failed can still be on its way out, and it holds the old id.
  defp send_again!(run) do
    job = CommandTell.job(run.id, Run.message_id(run, DateTime.utc_now()))
    if Oban.insert!(job).conflict?, do: Repo.rollback({:refused, "Try again in a moment."})

    run
    |> Changeset.change(
      tell: "pending",
      tell_kind: run.tell_kind || "result",
      tell_error: nil,
      told_at: nil,
      seen_at: nil
    )
    |> Repo.update!()
  end

  @doc "Puts routine `id`'s failure on Home away. It comes back when it still fails after 6 days."
  @spec dismiss_failure(String.t()) :: :ok
  def dismiss_failure(routine_id) do
    now = DateTime.utc_now()

    Repo.update_all(from(r in Routine, where: r.id == ^routine_id),
      set: [failure_seen_at: now, updated_at: now]
    )

    told(routine_id, nil)
  end

  @doc "Puts run `id`'s result on Home away, with the older ones of its routine it stood for."
  @spec dismiss_result(String.t()) :: :ok
  def dismiss_result(run_id) do
    # The test of a draft has no routine and is never on Home.
    with %Run{routine_id: routine_id} = run when routine_id != nil <- get_run(run_id) do
      now = DateTime.utc_now()

      Repo.update_all(
        from(r in Run,
          where:
            r.id == ^run.id or
              (r.routine_id == ^routine_id and r.tell in ["home", "failed"] and
                 is_nil(r.seen_at) and r.inserted_at <= ^run.inserted_at)
        ),
        set: [seen_at: now, updated_at: now]
      )

      told(routine_id, run.id)
    end

    :ok
  end

  @doc """
  The inbox skipped message `message_id` after it took it. The run's `tell` turns
  failed, so the result lands on Home. Runs inside the inbox's transaction.
  """
  @spec not_read(String.t(), String.t()) :: :ok
  def not_read(message_id, reason) do
    with %Run{} = run <- message_id |> Run.from_message_id() |> get_run() do
      Repo.update_all(from(r in Run, where: r.id == ^run.id and r.tell in ["pending", "sent"]),
        set: [tell: "failed", tell_error: reason, updated_at: DateTime.utc_now()]
      )

      told(run.routine_id, run.id)
    end

    :ok
  end

  defp told(routine_id, run_id) do
    Repo.after_commit(fn ->
      broadcast(routine_id, run_id)
      Attention.broadcast()
    end)
  end
end
