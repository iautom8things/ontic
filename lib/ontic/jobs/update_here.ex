defmodule Ontic.Jobs.UpdateHere do
  @moduledoc """
  Updates the machines that a card of the machine `from` names, for the owner's tap on that card
  here (`Ontic.Cards.Act.UpdateMachines`). `from` does not reach all of them, and Update here does.

  The job is made before the answer is sent, so it first asks `from` whether the answer of its
  tap, `run`, stands and has begun. An answer that was lost, refused or taken back, or is of
  another tap, ends it without a word. Then it does what Update in the sidebar does, once, and a
  second job looks how that goes and says it on the card, also after a restart here.
  """
  use Oban.Worker,
    queue: :fleet,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:run], states: [:available, :scheduled, :retryable]]

  alias Ontic.Cards.Act
  alias Ontic.Cards.Act.UpdateMachines
  alias Ontic.Fleet.{MachineNames, Remote}
  alias Ontic.{Holds, Instances}
  alias Ontic.Holds.Hold

  @wait_s 3
  @look_s 5
  # An answer has 5 seconds to arrive, and begins nothing in its first 6.
  @first_s 7
  # A machine that does not answer is asked again after this. After so long its card is open again,
  # which is sooner before the update began.
  @away_s 15
  @lost_s %{false: 5 * 60, true: 2 * 60 * 60}

  @doc """
  Starts the update of `act`, which a card of the machine `from` offers in `hold`, for a tap
  here. Answers the id of the tap, which has to go along with the answer.
  """
  @spec begin(String.t(), String.t(), Act.t()) :: String.t()
  def begin(from, hold, %{"thread" => slug, "machines" => machines, "version" => version}) do
    run = Ecto.UUID.generate(version: 7)

    args = %{
      from: from,
      slug: slug,
      hold: hold,
      run: run,
      machines: machines,
      version: version
    }

    {:ok, _job} = args |> new(schedule_in: @first_s) |> Oban.insert()
    run
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"act" => act} = args} = job) do
    case UpdateMachines.stand(act, %{}) do
      :going -> tell(job, args, %{"began" => true}, {:snooze, @look_s})
      {:done, words, _path} -> tell(job, args, %{"began" => true, "ended" => words}, :ok)
      {:error, words} -> tell(job, args, %{"began" => true, "failed" => words}, :ok)
    end
  end

  def perform(%Oban.Job{args: args} = job) do
    with :go <- tell(job, args, %{}, :go) do
      with {:ok, act} <- here(args), :ok <- UpdateMachines.start(act) do
        {:ok, _job} = args |> Map.put("act", act) |> new() |> Oban.insert()
        :ok
      else
        {:error, words} -> tell(job, args, %{"failed" => words}, :ok)
      end
    end
  end

  # The card has the names that `from` uses.
  defp here(%{"from" => from, "machines" => names, "version" => version}) do
    found = Map.new(names, &{&1, found(MachineNames.find(&1, from))})

    case for({name, nil} <- found, do: name) do
      [] ->
        {:ok,
         %{
           "do" => "update_machines",
           "machines" => Map.values(found),
           "version" => version,
           "called" => Map.new(found, fn {theirs, here} -> {here, theirs} end)
         }}

      unknown ->
        {:error, "#{Instances.name()} does not know #{Enum.join(unknown, ", ")}."}
    end
  end

  defp found(:here), do: Instances.name()
  defp found({:linked, name}), do: name
  defp found(nil), do: nil

  # Tells `from` what is new and answers `next` while the tap counts there. Machines restart
  # during an update, so one that does not answer is asked again.
  defp tell(job, args, told, next) do
    body = Map.merge(Map.take(args, ~w(hold run)), told)

    case Remote.thread_act(args["from"], args["slug"], "card_run", body) do
      {:ok, %{"state" => "go"}} ->
        next

      {:ok, %{"state" => "soon"}} ->
        {:snooze, @wait_s}

      {:ok, _none} ->
        {:cancel, "This answer does not count any more."}

      {:error, _away} ->
        if(lost?(job), do: {:cancel, "It was away too long."}, else: {:snooze, @away_s})
    end
  end

  defp lost?(%{inserted_at: %DateTime{} = at, args: args}),
    do: DateTime.diff(DateTime.utc_now(), at) > @lost_s[is_map_key(args, "act")]

  defp lost?(_job), do: false

  @doc """
  The machine of the card answers the job of a tap elsewhere: "soon", "go" or "none". `thread`
  is the one that asked.
  """
  @spec asked(Ontic.Threads.Thread.t(), map()) :: {:ok, map()}
  def asked(thread, %{"hold" => ref, "run" => run} = told) when is_binary(run) do
    with %Hold{} = hold <- Holds.get(ref),
         %{"do" => "update_machines", "there" => [_ | _], "thread" => id} when id == thread.id <-
           Act.of(hold, hold.answer) do
      {:ok, %{"state" => to_string(Holds.act_elsewhere(hold, run, told))}}
    else
      _none -> {:ok, %{"state" => "none"}}
    end
  end

  def asked(_thread, _told), do: {:ok, %{"state" => "none"}}
end
