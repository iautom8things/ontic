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
  alias Ontic.CommandRoutines.{Routine, Run}

  @type by :: :owner | {:agent, agent_id :: String.t(), session_id :: String.t()}
  @type refusal :: {:refused, String.t()}
  @type save_error ::
          Ecto.Changeset.t() | refusal() | {:secret, field :: atom(), String.t()} | :pick_domain

  @topic "command_routines"
  @not_yet {:refused, "Command routines are not ready yet."}

  @doc "The pubsub topic of routines and runs."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  ## Read

  @doc "The routines not deleted, oldest first."
  @spec list() :: [Routine.t()]
  def list, do: []

  @doc "Routine `id`, deleted or not, or nil."
  @spec get(String.t()) :: Routine.t() | nil
  def get(_id), do: nil

  @doc "Run `id`, or nil."
  @spec get_run(String.t()) :: Run.t() | nil
  def get_run(_id), do: nil

  @doc "Routine `id`'s newest `limit` runs, newest first."
  @spec runs(String.t(), pos_integer()) :: [Run.t()]
  def runs(_id, _limit \\ 50), do: []

  @doc "Each routine's newest run, by routine id, in one statement."
  @spec latest_runs([String.t()]) :: %{String.t() => Run.t()}
  def latest_runs(_ids), do: %{}

  @doc """
  Each routine's newest `limit` runs, newest first, by routine id, in one
  statement. They come without script, environment and result, for the strip.
  """
  @spec recent_runs([String.t()], pos_integer()) :: %{String.t() => [Run.t()]}
  def recent_runs(_ids, _limit), do: %{}

  @doc "The median length of routine `id`'s last 10 good runs in milliseconds, nil under 3 of them."
  @spec usual_ms(String.t()) :: pos_integer() | nil
  def usual_ms(_id), do: nil

  @doc "Whether this Ontic starts and follows commands. A stage, a lane, a quiet boot and a test do not."
  @spec background?() :: boolean()
  def background?, do: Ontic.Env.get(:start_background, true) == true

  @doc "Whether a routine may be started here, now."
  @spec startable?() :: boolean()
  def startable?, do: background?()

  ## Write

  @doc """
  A changeset over `routine` with `attrs`, checked as a save checks it but for
  secrets and the domain rule. The form reads its errors.
  """
  @spec change(Routine.t(), map(), DateTime.t()) :: Ecto.Changeset.t()
  def change(%Routine{} = routine, _attrs, _now \\ DateTime.utc_now()),
    do: Ecto.Changeset.change(routine)

  @doc """
  Saves a new routine from `attrs` with string keys: name, script, folder,
  environment, cron, time_limit_minutes, retries, retry_minutes, agent_id,
  instruction, delivery and domain. A blank cron means only when started.

  A secret answers `{:secret, field, text}`. With no verdict it saves and logs a
  warning. The scan runs before the transaction, never inside it.

  Options: `:now`, `:allow_secret` (true skips the scan), `:proposed_by` (an agent
  id) and `:tests` (ids of finished tests that become its first runs).
  """
  @spec create(map(), keyword()) :: {:ok, Routine.t()} | {:error, save_error()}
  def create(_attrs, _opts \\ []), do: {:error, @not_yet}

  @doc "Saves changes to `routine`, with `create/2`'s attrs and options. An open run keeps its copies."
  @spec update(Routine.t(), map(), keyword()) :: {:ok, Routine.t()} | {:error, save_error()}
  def update(%Routine{}, _attrs, _opts \\ []), do: {:error, @not_yet}

  @doc """
  Pauses or resumes a routine. A run that is going on finishes first. Options:
  `:by` ("owner" or an agent's slug), `:note` and `:now`.
  """
  @spec set_enabled(Routine.t(), boolean(), keyword()) :: {:ok, Routine.t()} | {:error, refusal()}
  def set_enabled(%Routine{}, _enabled, _opts \\ []), do: {:error, @not_yet}

  @doc "Marks a routine deleted and stops its open run. `restore/1` brings the routine back for a day."
  @spec delete(Routine.t()) :: {:ok, Routine.t()}
  def delete(%Routine{} = routine), do: {:ok, routine}

  @doc "Takes a delete back."
  @spec restore(String.t()) :: {:ok, Routine.t()} | {:error, :gone}
  def restore(_id), do: {:error, :gone}

  @doc """
  The project and domain of a routine whose agent is `agent_id`. With no agent it is
  the only domain this host serves, else `domain`, else `{:error, :pick_domain}`.
  """
  @spec place(String.t() | nil, String.t() | nil) ::
          {:ok, %{project_id: String.t() | nil, domain: :work | :personal}}
          | {:error, refusal() | :pick_domain}
  def place(_agent_id, _domain), do: {:error, :pick_domain}

  ## Run

  @doc "Starts a routine now. Its next slot stays. An open run answers `{:running, run}`."
  @spec run_now(Routine.t(), by()) :: {:ok, Run.t()} | {:error, {:running, Run.t()} | refusal()}
  def run_now(%Routine{}, _by), do: {:error, @not_yet}

  @doc """
  Runs a draft once, with the attrs of `create/2`. It tells nobody and counts in no
  streak. Option: `:routine_id` for the draft of a saved routine.
  """
  @spec test(map(), keyword()) ::
          {:ok, Run.t()} | {:error, Ecto.Changeset.t() | {:running, Run.t()} | refusal()}
  def test(_attrs, _opts \\ []), do: {:error, @not_yet}

  @doc "Asks run `id` to stop. The runner gives it 30 seconds to clean up."
  @spec stop(String.t(), by()) :: {:ok, Run.t()} | {:error, :ended}
  def stop(_run_id, _by), do: {:error, :ended}

  ## Tell

  @doc "Sends what run `id` said once more, under a new message id."
  @spec send_again(String.t()) :: {:ok, Run.t()} | {:error, refusal()}
  def send_again(_run_id), do: {:error, @not_yet}

  @doc "Puts routine `id`'s failure on Home away. It comes back when it still fails after 6 days."
  @spec dismiss_failure(String.t()) :: :ok
  def dismiss_failure(_routine_id), do: :ok

  @doc "Puts run `id`'s result on Home away."
  @spec dismiss_result(String.t()) :: :ok
  def dismiss_result(_run_id), do: :ok

  @doc """
  The inbox skipped message `message_id` after it took it. The run's `tell` turns
  failed, so the result lands on Home. Runs inside the inbox's transaction.
  """
  @spec not_read(String.t(), String.t()) :: :ok
  def not_read(_message_id, _reason), do: :ok
end
