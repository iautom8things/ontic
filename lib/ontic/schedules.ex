defmodule Ontic.Schedules do
  @moduledoc """
  The owner's routines (ontic.schedules): a prompt they wrote, sent to one of
  their chat agents on a wall-clock cadence, in the routine's own thread or
  the agent's main chat.

    * `create/2` and `update/3` check the name, prompt, the agent, the cadence
      (`Ontic.Schedules.Cadence.check/1`) and the
      delivery, screen the name and prompt through `Ontic.Secrets`
      (`{:error, {:secret, field, text}}` on a finding or on no verdict,
      unless `allow_secret: true`), and refuse an agent whose profile
      is off (`Ontic.Domains.refusal/1`) as `{:error, {:refused,
      text}}`. Version 1 has no agent tool: only the owner writes routines.
    * One `Ontic.Jobs.ScheduleTick` waits per enabled routine, for its
      `next_run_at`. A save, pause, resume, delete or restore cancels the
      waiting tick and inserts the new one in the same transaction.
    * `run_now/2` inserts a manual tick of its own, so it never moves or
      collides with the next scheduled run.
    * `delete/2` only marks `deleted_at`, so Undo (`restore/2`) brings the
      routine back whole; `Ontic.Schedules.Reconcile` prunes it a day later.
    * Every change broadcasts `{:schedules, id}` on `topic/0`.

  `maintenance/1` reads Ontic's own nightly work for the page from the
  running crontab, the newest nightly dump and `Ontic.Canary.latest/1`.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Agents, Domains, Instances, Repo, Secrets}
  alias Ontic.Agents.Agent
  alias Ontic.Jobs.ScheduleTick
  alias Ontic.Projects.Project
  alias Ontic.Schedules.{Cadence, Run, Schedule}

  @type save_error ::
          Ecto.Changeset.t()
          | {:refused, String.t()}
          | {:secret, field :: :name | :prompt, String.t()}

  @topic "schedules"
  @keep_runs 20
  @waiting ~w(available scheduled retryable)

  @doc "The pubsub topic routine changes go out on."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc "Tells pages that routine `id` changed."
  @spec broadcast(String.t()) :: :ok
  def broadcast(id) do
    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Ontic.Agents.Presence.topic(),
      {:rail_guard, {:schedule, id}}
    )

    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:schedules, id})
  end

  @doc "How many runs each routine keeps."
  @spec keep_runs() :: pos_integer()
  def keep_runs, do: @keep_runs

  ## Read

  @doc "The routines not deleted, oldest first."
  @spec list() :: [Schedule.t()]
  def list,
    do: Repo.all(from s in Schedule, where: is_nil(s.deleted_at), order_by: [asc: s.inserted_at])

  @doc "Routine `id`, deleted or not, or nil."
  @spec get(String.t()) :: Schedule.t() | nil
  def get(id) do
    case Ecto.UUID.cast(id || "") do
      {:ok, id} -> Repo.get(Schedule, id)
      :error -> nil
    end
  end

  @doc "Each routine's newest run, by routine id, in one statement."
  @spec latest_runs([String.t()]) :: %{String.t() => Run.t()}
  def latest_runs([]), do: %{}

  def latest_runs(ids) do
    newest =
      from(r in Run, where: r.schedule_id in ^ids)
      |> Repo.newest([:schedule_id], desc: :started_at)

    Repo.all(from r in Run, where: r.id in subquery(newest))
    |> Map.new(&{&1.schedule_id, &1})
  end

  @doc "Routine `id`'s newest `limit` runs, newest first."
  @spec runs(String.t(), pos_integer()) :: [Run.t()]
  def runs(id, limit \\ 10),
    do:
      Repo.all(
        from r in Run, where: r.schedule_id == ^id, order_by: [desc: r.started_at], limit: ^limit
      )

  @doc "The chat agents a routine may send to, oldest first."
  @spec agents() :: [Agent.t()]
  def agents,
    do: Repo.all(from a in Agent, where: a.kind == :chat, order_by: [asc: a.inserted_at])

  @doc """
  The agent a starter routine picks: the chief of staff on a home host,
  else the lead agent of the oldest project, else the first chat agent.
  """
  @spec default_agent([Agent.t()]) :: Agent.t() | nil
  def default_agent(agents) do
    chief =
      if Instances.seed_set() == :home,
        do: Enum.find(agents, &(&1.slug == "chief-of-staff" and &1.archived_at == nil))

    lead =
      Repo.one(
        from p in Project,
          where: not is_nil(p.lead_agent_id),
          order_by: [asc: p.inserted_at],
          limit: 1,
          select: p.lead_agent_id
      )

    chief || Enum.find(agents, &(&1.id == lead)) || List.first(agents)
  end

  ## Write

  @doc """
  A changeset over `schedule` with `attrs` (string or atom keys: name,
  prompt, agent_id, cron, delivery), checked as a save checks it except
  for secrets and the agent's profile. The form reads its errors.
  """
  @spec change(Schedule.t(), map()) :: Ecto.Changeset.t()
  def change(%Schedule{} = schedule, attrs) do
    schedule
    |> Ecto.Changeset.cast(attrs, [:name, :prompt, :agent_id, :cron, :delivery])
    |> Ecto.Changeset.update_change(:name, &(&1 && String.trim(&1)))
    |> Ecto.Changeset.update_change(:prompt, &(&1 && String.trim(&1)))
    |> Ecto.Changeset.update_change(:cron, &(&1 && Cadence.normalize(&1)))
    |> Ecto.Changeset.validate_required([:name], message: "Name the routine.")
    |> Ecto.Changeset.validate_required([:prompt], message: "Write what the agent should do.")
    |> Ecto.Changeset.validate_required([:agent_id], message: "Pick an agent.")
    |> Ecto.Changeset.validate_required([:cron], message: "Pick when the routine runs.")
    |> Ecto.Changeset.validate_change(:cron, fn :cron, cron ->
      case Cadence.check(cron) do
        :ok -> []
        {:error, message} -> [cron: message]
      end
    end)
    |> Ecto.Changeset.validate_change(:agent_id, fn :agent_id, id ->
      case agent(id) do
        %Agent{} -> []
        nil -> [agent_id: "Pick one of your chat agents."]
      end
    end)
  end

  @doc """
  Makes a routine from `attrs` and waits for its first run. A name or prompt that
  looks like it holds a secret, or that could not be checked, answers
  `{:secret, field, text}`. The option `allow_secret: true` skips that check.
  """
  @spec create(map(), DateTime.t(), keyword()) :: {:ok, Schedule.t()} | {:error, save_error()}
  def create(attrs, now \\ DateTime.utc_now(), opts \\ []),
    do: save(%Schedule{}, attrs, now, opts)

  @doc """
  Saves `attrs` over `schedule` and moves its waiting run to the new cadence, with
  `create/3`'s option.
  """
  @spec update(Schedule.t(), map(), DateTime.t(), keyword()) ::
          {:ok, Schedule.t()} | {:error, save_error()}
  def update(%Schedule{} = schedule, attrs, now \\ DateTime.utc_now(), opts \\ []),
    do: save(schedule, attrs, now, opts)

  defp save(schedule, attrs, now, opts) do
    changeset = change(schedule, attrs)

    with {:ok, _valid} <- Ecto.Changeset.apply_action(changeset, :save),
         :ok <- if(opts[:allow_secret], do: :ok, else: screen(changeset.changes)),
         {:ok, place} <- place(Ecto.Changeset.get_field(changeset, :agent_id)) do
      changeset =
        changeset
        |> Ecto.Changeset.change(project_id: place.project_id, domain: place.domain)
        |> forget_thread()

      Repo.transaction(fn ->
        row = Repo.insert_or_update!(changeset)
        reschedule!(row, now)
      end)
      |> announce()
    end
  end

  # The routine's own thread belongs to its agent; a new agent gets a new
  # thread on its next run.
  defp forget_thread(changeset) do
    if Ecto.Changeset.changed?(changeset, :agent_id),
      do: Ecto.Changeset.put_change(changeset, :thread_id, nil),
      else: changeset
  end

  @doc "Pauses or resumes `schedule`. A paused routine has no next run."
  @spec set_enabled(Schedule.t(), boolean(), DateTime.t()) :: {:ok, Schedule.t()}
  def set_enabled(%Schedule{} = schedule, enabled, now \\ DateTime.utc_now()) do
    Repo.transaction(fn ->
      schedule
      |> Ecto.Changeset.change(enabled: enabled)
      |> Repo.update!()
      |> reschedule!(now)
    end)
    |> announce()
  end

  @doc "Marks `schedule` deleted and cancels its waiting run; `restore/2` takes it back."
  @spec delete(Schedule.t(), DateTime.t()) :: {:ok, Schedule.t()}
  def delete(%Schedule{} = schedule, now \\ DateTime.utc_now()) do
    Repo.transaction(fn ->
      cancel_ticks(schedule.id)

      schedule
      |> Ecto.Changeset.change(deleted_at: now, next_run_at: nil)
      |> Repo.update!()
    end)
    |> announce()
  end

  @doc "Brings back a deleted routine with its next run."
  @spec restore(String.t(), DateTime.t()) :: {:ok, Schedule.t()} | {:error, :gone}
  def restore(id, now \\ DateTime.utc_now()) do
    case get(id) do
      %Schedule{} = schedule ->
        Repo.transaction(fn ->
          schedule
          |> Ecto.Changeset.change(deleted_at: nil)
          |> Repo.update!()
          |> reschedule!(now)
        end)
        |> announce()

      nil ->
        {:error, :gone}
    end
  end

  @doc """
  Sends `schedule`'s prompt now, as a manual run with its own id. The next
  scheduled run stays where it was.
  """
  @spec run_now(Schedule.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def run_now(%Schedule{id: id}) do
    run_id = Ecto.UUID.generate(version: 7)

    Oban.insert(
      ScheduleTick.new(%{
        "schedule_id" => id,
        "slot" => "manual-" <> run_id,
        "trigger" => "manual"
      })
    )
  end

  @doc """
  Cancels `schedule`'s waiting scheduled tick and, while it is enabled and
  not deleted, sets `next_run_at` to its next slot after `now` and inserts
  the tick for it. Callers run it inside their transaction.
  """
  @spec reschedule!(Schedule.t(), DateTime.t()) :: Schedule.t()
  def reschedule!(%Schedule{} = schedule, now) do
    cancel_ticks(schedule.id)

    next = if Schedule.waiting?(schedule), do: next_slot(schedule, now)

    schedule = schedule |> Ecto.Changeset.change(next_run_at: next) |> Repo.update!()
    if next, do: {:ok, _job} = enqueue(schedule)
    schedule
  end

  @doc "`schedule`'s first slot after `now`, as `next_run_at` stores it."
  @spec next_slot(Schedule.t(), DateTime.t()) :: DateTime.t()
  def next_slot(%Schedule{cron: cron}, now),
    do: %{Cadence.next(cron, now) | microsecond: {0, 6}}

  @doc "Inserts the scheduled tick for `schedule`'s `next_run_at`."
  @spec enqueue(Schedule.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(%Schedule{id: id, next_run_at: %DateTime{} = at}) do
    Oban.insert(
      ScheduleTick.new(
        %{"schedule_id" => id, "slot" => slot(at), "trigger" => "scheduled"},
        scheduled_at: at
      )
    )
  end

  @doc false
  def enqueue_confirmed(%Schedule{} = schedule, attempts \\ 2) do
    case enqueue(schedule) do
      {:ok, %Oban.Job{id: id} = job} when not is_nil(id) ->
        {:ok, job}

      {:ok, %Oban.Job{id: nil}} when attempts > 1 ->
        enqueue_confirmed(schedule, attempts - 1)

      {:ok, %Oban.Job{id: nil}} ->
        {:error, :conflict_locked}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def enqueue_slot(schedule_id, slot, trigger, scheduled_at) do
    Oban.insert(
      ScheduleTick.new(
        %{"schedule_id" => schedule_id, "slot" => slot, "trigger" => trigger},
        scheduled_at: scheduled_at
      )
    )
  end

  @doc "A scheduled slot as a tick's args carry it."
  @spec slot(DateTime.t()) :: String.t()
  def slot(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp cancel_ticks(id) do
    Oban.cancel_all_jobs(
      from j in Oban.Job,
        where:
          j.worker == ^inspect(ScheduleTick) and j.state in @waiting and
            fragment("?->>'schedule_id'", j.args) == ^to_string(id) and
            fragment("?->>'trigger'", j.args) == "scheduled"
    )
  end

  defp announce({:ok, %Schedule{id: id} = schedule}) do
    broadcast(id)
    {:ok, schedule}
  end

  @doc "Keeps routine `id`'s newest #{@keep_runs} runs and deletes the rest."
  @spec prune_runs(String.t()) :: non_neg_integer()
  def prune_runs(id) do
    keep =
      from r in Run,
        where: r.schedule_id == ^id,
        order_by: [desc: r.started_at],
        limit: @keep_runs,
        select: r.id

    {n, _} =
      Repo.delete_all(from r in Run, where: r.schedule_id == ^id and r.id not in subquery(keep))

    n
  end

  ## The rules

  @doc "A chat agent by id, or nil."
  @spec agent(String.t() | nil) :: Agent.t() | nil
  def agent(id) do
    case Agents.get(id || "") do
      %Agent{kind: :chat} = agent -> agent
      _other -> nil
    end
  end

  @doc """
  Where agent `agent_id` runs a routine: its project and domain, or why its
  profile runs nothing (`Ontic.Domains.refusal/1`).
  """
  @spec place(String.t()) ::
          {:ok, %{project_id: String.t() | nil, domain: :work | :personal}}
          | {:error, {:refused, String.t()}}
  def place(agent_id) do
    agent = agent(agent_id)
    version = Agents.current_version(agent)
    profile = {version.harness, version.profile}
    project = agent.project_id && Repo.get(Project, agent.project_id)

    case Domains.refusal(profile) do
      nil ->
        {:ok, %{project_id: agent.project_id, domain: domain(project, profile)}}

      rule ->
        {:error, {:refused, "#{agent.name} can't run this routine. #{rule}"}}
    end
  end

  defp domain(%Project{domain: domain}, _profile), do: domain

  defp domain(nil, profile),
    do: if(Instances.work_default?(), do: :work, else: Domains.domain_of(profile))

  # A new name or prompt, before anything is written.
  defp screen(changes) do
    [:name, :prompt]
    |> Enum.filter(&is_map_key(changes, &1))
    |> Enum.reduce_while(:ok, fn field, :ok ->
      case Secrets.screen(changes[field]) do
        :clean ->
          {:cont, :ok}

        {:found, _findings} ->
          text =
            "This #{field} looks like it holds a secret. Ontic keeps it as written, backups included."

          {:halt, {:error, {:secret, field, text}}}

        {:error, reason} ->
          Logger.warning("schedule #{field} not screened: #{inspect(reason)}")
          text = "Ontic could not check this #{field} for secrets."
          {:halt, {:error, {:secret, field, text}}}
      end
    end)
  end

  ## Maintenance

  @maintenance [
    {Ontic.Jobs.Backup, "backup", "Nightly backup"},
    {Ontic.Jobs.ProtocolCanary, "protocol", "Claude protocol check"},
    {Ontic.Jobs.AttentionRefresh, "refresh", "Home refresh"}
  ]
  # A day, and time for a slow night or a clock change.
  @backup_hours 26

  @doc """
  Ontic's own scheduled work on this machine, read from the running crontab:
  each entry's key, name, cron line, and its last result where
  Ontic keeps one (`:done` or `:stuck`, when, the reason in words and,
  for Diagnose, its `:detail`). `[]` where
  no crontab runs, as in dev and test. Options: `:plugins` (default: the
  running Oban's) and `:backups_dir`.
  """
  @spec maintenance(keyword()) :: [map()]
  def maintenance(opts \\ []) do
    crontab =
      opts
      |> Keyword.get_lazy(:plugins, fn -> Oban.config().plugins end)
      |> Enum.find_value([], fn
        # Oban.Config renames Oban.Plugins.Cron to Oban.Cron as it starts.
        {cron, cron_opts} when cron in [Oban.Cron, Oban.Plugins.Cron] ->
          Keyword.get(cron_opts, :crontab, [])

        _plugin ->
          nil
      end)
      |> Map.new(fn
        {expr, worker} -> {worker, expr}
        {expr, worker, _opts} -> {worker, expr}
      end)

    for {worker, key, name} <- @maintenance, expr = crontab[worker], expr != nil do
      Map.merge(%{key: key, name: name, cron: expr}, last(key, opts))
    end
  end

  @doc """
  Queues the nightly backup for a few minutes from now when the newest one is too old, as after
  a night this machine was off. Runs once per boot and does nothing where no crontab runs.
  Takes the options of `maintenance/1`.
  """
  @spec catch_up_backup(keyword()) :: :ok
  def catch_up_backup(opts \\ []) do
    if Enum.any?(maintenance(opts), &match?(%{key: "backup", status: :stuck}, &1)),
      do: Oban.insert!(Ontic.Jobs.Backup.new(%{}, schedule_in: {5, :minutes}))

    :ok
  end

  @doc """
  The cadence of a maintenance entry in words. The page asks for them as it draws, since
  `maintenance/1` may run in another process, which does not know the reader's clock.
  """
  @spec cadence(String.t()) :: String.t()
  def cadence("*/" <> n = expr) do
    case String.split(n, " ", parts: 2) do
      [n, "* * * *"] -> "Every #{n} minutes"
      _other -> Cadence.phrase(expr)
    end
  end

  def cadence(expr), do: Cadence.phrase(expr)

  defp last("backup", opts) do
    dir = Keyword.get_lazy(opts, :backups_dir, &Ontic.Paths.backups_dir/0)

    newest =
      case File.ls(dir) do
        {:ok, names} ->
          names
          |> Enum.filter(&Ontic.Jobs.Backup.nightly?/1)
          |> Enum.map(&File.stat!(Path.join(dir, &1), time: :posix).mtime)
          |> Enum.max(fn -> nil end)

        {:error, _reason} ->
          nil
      end

    case newest do
      nil ->
        %{status: nil, at: nil, error: nil}

      posix ->
        at = DateTime.from_unix!(posix)

        if DateTime.diff(DateTime.utc_now(), at, :hour) >= @backup_hours,
          do: %{status: :stuck, at: at, error: "The newest backup is over a day old."},
          else: %{status: :done, at: at, error: nil}
    end
  end

  defp last("protocol", _opts) do
    case Ontic.Canary.latest(:claude) do
      %{status: :match, at: at} ->
        %{status: :done, at: at, error: nil}

      # The differences name Ontic's insides; the page says what happened
      # and Diagnose gets the details.
      %{status: status, at: at, differences: diffs} ->
        %{
          status: :stuck,
          at: at,
          error:
            if(status == :no_answer,
              do: "Claude did not start.",
              else: "Claude did not answer the way Ontic expects."
            ),
          detail: Enum.join(diffs, "; ")
        }

      nil ->
        %{status: nil, at: nil, error: nil}
    end
  end

  defp last(_key, _opts), do: %{status: nil, at: nil, error: nil}
end
