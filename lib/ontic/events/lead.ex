defmodule Ontic.Events.Lead do
  @moduledoc """
  Which machine reads a login that is kept here (ontic.events.lead). With two machines that have
  it, one takes over while the other one sleeps or needs a sign-in, and gives it back later.

  This machine asks both every 15 seconds whether they are there (`check/1`). It counts questions
  without an answer, never time alone: after its own sleep, a restart or a late question the count
  begins anew. After four in a row another machine reads, but only one that answers and can read
  all that is wanted. When none does, nothing changes, since this machine's own network may be down.

  The machine that should read gets it back once it answered for ten minutes without a gap, so a
  laptop that wakes for a moment gets nothing. A pause that the service asked for and an error of
  the service move nothing.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Events, Repo}
  alias Ontic.Events.{Home, Linked, Move, Reader, Source}
  alias Ontic.Jobs.{EventLead, EventPoll}

  @every 15
  # A later question than this says that this machine slept or was off.
  @late 30
  @misses 4
  @steady 600
  @ask_ms 8_000
  @probe_ms 15_000
  @keep_days 30

  @type reason :: :away | :signed_out | :back | :owner

  @doc "The seconds between two questions."
  @spec every() :: pos_integer()
  def every, do: config(:every, @every)

  # A trial shortens the times, so that ten minutes need not pass.
  defp config(key, default), do: Keyword.get(Ontic.Env.get(__MODULE__, []), key, default)

  @doc "Whether source `id` is kept here, wanted, and has more than one machine that can read it."
  @spec needed?(String.t()) :: boolean()
  def needed?(id) do
    kept =
      from s in Source, where: s.id == ^id and s.connected and s.machine == "" and s.home == ""

    Repo.exists?(kept) and Repo.aggregate(of(id), :count) > 1 and Events.wanted?(id)
  end

  @doc "Whether several machines are listed for source `id`, so that each has to be the same person."
  @spec shared?(String.t()) :: boolean()
  def shared?(id), do: Repo.exists?(of(id))

  @doc "Those of `sources` that are read with a login of this machine, alone or with others."
  @spec own([Source.t()]) :: [Source.t()]
  def own(sources) do
    ids = Enum.map(sources, & &1.id)

    rows =
      Repo.all(from r in Reader, where: r.source_id in ^ids, select: {r.source_id, r.machine})

    shared = Enum.map(rows, &elem(&1, 0))

    for s <- sources, {s.id, ""} in rows or (s.reader == "" and s.id not in shared), do: s
  end

  @doc "The machines that have the login of source `id`, by name. \"\" is this one."
  @spec readers(String.t()) :: [Reader.t()]
  def readers(id), do: Repo.all(from r in of(id), order_by: r.machine)

  @doc "The machines that have the login of each source `ids` that several can have."
  @spec readers_of([String.t()]) :: %{String.t() => [Reader.t()]}
  def readers_of(ids) do
    from(r in Reader, where: r.source_id in ^ids, order_by: r.machine)
    |> Repo.all()
    |> Enum.group_by(& &1.source_id)
  end

  @doc "When `reader` can read again, if it is there without a gap from now on."
  @spec back_at(Reader.t()) :: DateTime.t() | nil
  def back_at(%{steady_since: nil}), do: nil
  def back_at(reader), do: DateTime.add(reader.steady_since, config(:steady, @steady))

  @doc "Who read source `id` before, the newest change first."
  @spec moves(String.t()) :: [Move.t()]
  def moves(id),
    do: Repo.all(from m in Move, where: m.source_id == ^id, order_by: [desc: m.inserted_at])

  defp of(id), do: from(r in Reader, where: r.source_id == ^id)

  @doc "Asks every machine that has the login of source `id`, and changes who reads it when it has to."
  @spec check(String.t(), DateTime.t()) :: :ok
  def check(id, now \\ DateTime.utc_now()) do
    source = Repo.get!(Source, id)
    anew? = anew?(source.asked_at, now)
    readers = readers(id)

    answers =
      readers
      |> Enum.map(
        &Task.Supervisor.async_nolink(Ontic.Search.Tasks, fn -> here?(source, &1, now) end)
      )
      |> Task.yield_many(timeout: @ask_ms + 1_000, on_timeout: :kill_task)
      |> Enum.map(fn
        {_task, {:ok, answer}} -> answer
        _late -> :away
      end)

    noted =
      for {reader, answer} <- Enum.zip(readers, answers), do: note!(reader, answer, anew?, now)

    if Enum.map(noted, &standing/1) != Enum.map(readers, &standing/1), do: Events.changed(id)
    readers = noted
    Repo.update_all(from(s in Source, where: s.id == ^id), set: [asked_at: now])
    decide(source, readers, now)
    prune(now)
    :ok
  end

  # Without a question shortly before, or since this Ontic started, what was counted says nothing.
  defp anew?(nil, _now), do: true

  defp anew?(asked_at, now) do
    DateTime.diff(now, asked_at) > config(:late, @late) or
      DateTime.before?(asked_at, started_at())
  end

  # When this Ontic started.
  defp started_at do
    age = System.monotonic_time() - :erlang.system_info(:start_time)
    DateTime.add(DateTime.utc_now(), -:erlang.convert_time_unit(age, :native, :second))
  end

  # Whether its login is ready is asked only of one that was not, and once a minute, since that
  # question goes to its service.
  defp here?(source, reader, now) do
    # One that answers, and says that its login is off or not for this machine, cannot read either.
    with {:unfit, why} <-
           ask(source, reader, reader.signed_out and now.second < every(), [], @ask_ms),
         do: {:refused, why}
  end

  @doc "How `reader` stands: it was there when it was last asked, or why it cannot read."
  @spec standing(Reader.t()) :: :there | :away | {:signed_out | :unfit, String.t()}
  def standing(%{signed_out: true, error: why}), do: {:signed_out, why}
  def standing(%{error: "" <> _ = why}), do: {:unfit, why}
  def standing(%{missed: missed}) when missed >= @misses, do: :away
  def standing(_reader), do: :there

  defp note!(reader, answer, anew?, now) do
    missed = if anew?, do: 0, else: reader.missed
    steady = if anew?, do: nil, else: reader.steady_since

    set =
      case answer do
        :away -> [missed: missed + 1, steady_since: nil]
        {:refused, why} -> [missed: missed + 1, steady_since: nil, error: why]
        :there -> [missed: 0, steady_since: steady || now]
        :ready -> [missed: 0, steady_since: steady || now, signed_out: false, error: nil]
        {:signed_out, why} -> [missed: 0, steady_since: nil, signed_out: true, error: why]
        {:unfit, why} -> [missed: 0, steady_since: nil, error: why]
      end

    set = if answer == :there and not reader.signed_out, do: [{:error, nil} | set], else: set
    save!(reader, set)
  end

  defp save!(reader, set), do: reader |> Ecto.Changeset.change(set) |> Repo.update!()

  defp decide(source, readers, now) do
    leader = Enum.find(readers, &(&1.machine == source.reader))
    preferred = Enum.find(readers, &(&1.machine == source.preferred))

    cond do
      leader == nil ->
        :ok

      # Those that cannot read now are asked again once a minute.
      leader.missed > 0 and rem(leader.missed, @misses) == 0 ->
        if hand_over(source, readers, :away, now) == :nobody, do: nobody!(source, :away)

      preferred != nil and preferred.machine != leader.machine and steady?(preferred, now) ->
        case ready(source, preferred, now) do
          :ready -> lead!(source, preferred.machine, :back)
          # It answers, and cannot read. The ten minutes begin anew.
          _not_ready -> :ok
        end

      leader.missed == 0 and standing(leader) == :there and nobody?(source.id) ->
        moved!(source, nil, leader.machine, :back)

      true ->
        :ok
    end
  end

  # The time in which no machine can read is part of the history too.
  defp nobody!(source, reason),
    do: if(not nobody?(source.id), do: moved!(source, source.reader, nil, reason))

  defp nobody?(id), do: match?([%{to: nil} | _], moves(id))

  defp moved!(source, from, to, reason) do
    Repo.insert!(%Move{source_id: source.id, from: from, to: to, reason: reason})
    Events.changed(source.id)
  end

  defp steady?(%{steady_since: nil}, _now), do: false

  defp steady?(reader, now),
    do:
      not reader.signed_out and
        DateTime.diff(now, reader.steady_since) >= config(:steady, @steady)

  # The first machine that answers now and can read all that is wanted.
  defp hand_over(source, readers, reason, now) do
    readers
    |> Enum.reject(&(&1.machine == source.reader or &1.missed > 0 or &1.signed_out))
    |> Enum.sort_by(&(&1.machine != source.preferred))
    |> Enum.find(&(ready(source, &1, now) == :ready))
    |> case do
      nil -> :nobody
      reader -> lead!(source, reader.machine, reason)
    end
  end

  # Asks whether its login is ready and takes all that is wanted, and keeps what it says.
  defp ready(source, reader, now) do
    answer = ask(source, reader, true, Events.wanted_filters(source), @probe_ms)
    note!(reader, answer, false, now)
    answer
  end

  @spec ask(Source.t(), Reader.t(), boolean(), [map()], pos_integer()) ::
          :away | :there | :ready | {:signed_out | :unfit, String.t()}
  defp ask(source, reader, probe?, wanted, wait_ms) do
    params = %{
      "provider" => source.provider,
      "workspace" => source.workspace,
      "login" => reader.login,
      "principal" => source.principal_id,
      "probe" => probe?,
      "wanted" => wanted
    }

    if reader.machine == "" do
      said({:ok, Home.ready(source, source.principal_id, probe?, wanted)})
    else
      case Linked.request(reader.machine, source.domain, "/events/ready", params, wait_ms) do
        {:ok, answer} -> said({:ok, answer})
        {:error, kind, _why} when kind in [:offline, :late] -> :away
        {:error, _kind, why} -> {:unfit, why}
      end
    end
  end

  defp said({:ok, %{"ready" => true}}), do: :ready
  defp said({:ok, %{"signed_out" => "" <> _ = why}}), do: {:signed_out, why}
  defp said({:ok, %{"unfit" => "" <> _ = why}}), do: {:unfit, why}
  defp said({:ok, _there}), do: :there

  @doc """
  The login of `source` could not be read, since it needs a sign-in. It is asked once more. Then
  each other machine is asked once, and one that can reads on.
  """
  @spec signed_out(Source.t()) :: :moved | :ready | {:nobody, [String.t()]}
  def signed_out(source) do
    now = DateTime.utc_now()
    readers = readers(source.id)
    leader = Enum.find(readers, &(&1.machine == source.reader))

    with %Reader{} <- leader,
         {:signed_out, _why} <- ready(source, leader, now),
         :nobody <- hand_over(source, readers(source.id), :signed_out, now) do
      nobody!(source, :signed_out)
      {:nobody, for(r <- readers(source.id), r.signed_out, do: r.machine)}
    else
      {:ok, _source} -> :moved
      :busy -> :moved
      _answers_again -> :ready
    end
  end

  @doc "Lets `machine` read source `id` from now on, for the owner, when its login is ready."
  @spec choose(String.t(), String.t()) :: :ok | {:error, String.t()}
  def choose(id, machine) do
    source = Repo.get!(Source, id)

    with %Reader{} = reader <- Repo.get_by(Reader, source_id: id, machine: machine) || :unknown,
         :ready <- ready(source, reader, DateTime.utc_now()) do
      Repo.update_all(from(s in Source, where: s.id == ^id), set: [preferred: machine])

      cond do
        source.reader == machine -> :ok
        lead!(source, machine, :owner) == :busy -> choose(id, machine)
        true -> :ok
      end
    else
      :unknown -> {:error, "#{machine} does not have this login."}
      :away -> {:error, "#{machine} does not answer now."}
      {_kind, why} -> {:error, why}
      :there -> {:error, "#{machine} did not say whether its login is ready."}
    end
  end

  @doc """
  Takes `machine` out of those that read `source`, since its login is not for this machine any
  more. Another one reads on, if there is one. `:last` changes nothing.
  """
  @spec drop(Source.t(), String.t()) :: :ok | :last
  def drop(source, machine) do
    others = for r <- readers(source.id), r.machine != machine, do: r

    case Enum.sort_by(others, &{standing(&1) != :there, &1.machine != source.preferred}) do
      [] ->
        :last

      [next | _] ->
        if source.reader == machine, do: lead!(source, next.machine, :owner)
        gone = from r in of(source.id), where: r.machine == ^machine
        Repo.delete_all(gone)
        stays = from s in Source, where: s.id == ^source.id and s.preferred == ^machine
        Repo.update_all(stays, set: [preferred: next.machine])
        Events.changed(source.id)
        :ok
    end
  end

  # Between two reads: one that runs now began from the version before, so it saves nothing.
  defp lead!(source, machine, reason) do
    {:ok, answer} =
      Repo.transaction(fn ->
        Events.lock!()
        still = from s in Source, where: s.id == ^source.id and s.reader == ^source.reader
        # What only the login before could go on from is left out.
        cursor = Events.restart(source, Repo.get!(Source, source.id).cursor)
        set = [reader: machine, cursor: cursor, error: nil, updated_at: DateTime.utc_now()]

        case Repo.update_all(still, set: set, inc: [version: 1]) do
          {1, _} ->
            Repo.insert!(%Move{
              source_id: source.id,
              from: source.reader,
              to: machine,
              reason: reason
            })

            EventPoll.now(source.id)
            EventLead.start(source.id)
            Events.changed(source.id)
            {:ok, %{source | reader: machine}}

          {0, _} ->
            :busy
        end
      end)

    answer
  end

  defp prune(now) do
    old = DateTime.add(now, -@keep_days, :day)
    Repo.delete_all(from m in Move, where: m.inserted_at < ^old)
  end
end
