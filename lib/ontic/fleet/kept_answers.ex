defmodule Ontic.Fleet.KeptAnswers do
  @moduledoc """
  The owner's answers to cards of a linked machine that is out of reach
  (ontic.attention.kept_answers).

  Each answer is one job, so it outlives the page and a restart. The job waits until that machine
  answers and then sends it as the tap would have: with the digest of the card they saw and one
  key for every try. That machine settles a card once, so an answer never counts twice. The
  peer's entry in `Ontic.Fleet.Store` has a copy of the job's args under `:kept_answers`, from
  which `Ontic.Fleet.Remote` draws the card without a query.

  Only an answer to a decision or a question is kept. What runs something, signs something off or
  makes Ontic act is not: a yes that arrives late could meet a state the owner never saw. Nor is
  a secret, which Ontic promises not to keep.

  `state` in the args says where an answer stands:

    * `waits`: it was never sent, so it can be taken back.
    * `tried`: it was sent and no reply came. It may have arrived.
    * `changed`: the card reads otherwise now. It is open again with the reason and the note.
    * `over`: somebody settled the card before. It stays until the owner has seen that.
    * `back`: they took it back, and the card has their note. Only the store knows this one.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 20,
    unique: [keys: [:row], states: :incomplete, period: :infinity]

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Attention, Holds, Repo}
  alias Ontic.Attention.Row
  alias Ontic.Fleet.{Peer, Remote, Store}
  alias Ontic.Holds.{Hold, Words}

  @offline 5
  @refused 30
  @unknown 60
  # Oban deletes ended jobs, so one that only tells how it went stays a scheduled one.
  @told 30 * 24 * 60 * 60
  # A refusal can be a machine that is about to update. After this many the card opens again.
  @refusals 5

  @doc "Whether an answer to `row` can wait for its machine."
  @spec keeps?(Row.t()) :: boolean()
  def keeps?(%Row{source: :peer, kind: kind, data: %{hold: %Hold{} = hold} = data})
      when kind in [:decision_ask, :question],
      do:
        data[:reads_only?] != true and is_binary(data[:digest]) and
          not Enum.any?(Holds.questions(hold), &(&1["secret"] == true))

  def keeps?(_row), do: false

  @doc "The same for what `opts` of `Ontic.Fleet.Remote.decide_approval/3` answer."
  @spec keeps?(Row.t(), keyword()) :: boolean()
  def keeps?(%Row{} = row, opts) do
    keeps?(row) and opts[:decision] in ["decide", "answer"] and
      not acts?(row.data.hold, opts[:choice])
  end

  @doc "Whether Ontic does something itself on the answer `choice`, also what only a newer one knows."
  @spec acts?(Hold.t(), String.t() | nil) :: boolean()
  def acts?(%Hold{payload: payload}, choice) do
    Enum.any?(
      List.wrap(payload["options"]),
      &match?(%{"label" => ^choice, "act" => %{}}, &1)
    )
  end

  @doc """
  Answers `row` as `Ontic.Fleet.Remote.decide_approval/3` does, and keeps the answer when its
  machine cannot take it now: `{:ok, {:waits, answer}}`.
  """
  @spec answer(Row.t(), keyword()) ::
          {:ok, String.t() | tuple() | {:waits, map()}} | {:error, term()}
  def answer(%Row{kind: kind, data: %{instance: name, remote_id: id}} = row, opts) do
    opts = Keyword.put(opts, :key, Ecto.UUID.generate())

    cond do
      # The first answer counts, also against a tap on a page that still shows the card open.
      waiting = waiting(name, row.id) ->
        {:ok, {:waits, waiting["answer"]}}

      not keeps?(row, opts) ->
        forget(name, row.id)
        Remote.decide_approval(name, {kind, id}, opts)

      away?(name) ->
        keep(row, opts, "waits")

      true ->
        case Remote.decide_approval(name, {kind, id}, opts) do
          {:error, reason} when reason in [:offline, :timeout] -> keep(row, opts, "tried")
          {:error, _refused} = error -> error
          reply -> forget(name, row.id) && reply
        end
    end
  end

  defp waiting(name, id) do
    case kept(name)[id] do
      %{"state" => state} = args when state in ["waits", "tried"] -> args
      _none -> nil
    end
  end

  # With no channel nothing was sent. Any other failure leaves open whether it arrived.
  defp away?(name),
    do: Remote.down?(Store.get(name) || %{}) or match?({:error, _}, Peer.rpc(name))

  defp keep(%Row{id: id, kind: kind, data: data}, opts, state) do
    forget(data.instance, id)

    args = %{
      "row" => id,
      "instance" => data.instance,
      "kind" => to_string(kind),
      "remote_id" => data.remote_id,
      "slug" => get_in(data, [:thread, :slug]),
      "item" => item(data.instance, data.remote_id),
      "digest" => data.digest,
      "key" => opts[:key],
      "opts" =>
        opts
        |> Keyword.take([:decision, :choice, :note, :answers, :own_answers])
        |> Map.new(fn {key, value} -> {to_string(key), value} end),
      "answer" => said(opts),
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "state" => state,
      "refusals" => 0
    }

    # Two taps at once leave one job, and its args say which of them counts.
    %Oban.Job{args: args} = args |> new(schedule_in: @offline) |> Oban.insert!()
    args |> Jason.encode!() |> Jason.decode!() |> remember()
    :ok = Attention.broadcast()
    {:ok, {:waits, args["answer"]}}
  end

  defp said(opts) do
    case opts[:answers] do
      %{} = answers ->
        %{"own" => true, "choice" => answers |> Map.values() |> List.flatten() |> Enum.join(", ")}

      _none ->
        Words.kept(opts[:choice], opts[:note])
    end
  end

  @doc "What of `args` a card shows as its answer (`Ontic.Holds.Hold`)."
  @spec shown(map()) :: map()
  def shown(%{"state" => state} = args) when state in ["waits", "tried"],
    do: Map.merge(args["answer"], %{"for" => args["instance"], "tried" => state == "tried"})

  def shown(%{"answer" => answer} = args) do
    Map.reject(
      %{"note" => Words.typed(answer), "why" => args["why"], "said" => answer},
      fn {_key, value} -> is_nil(value) end
    )
  end

  @doc """
  Takes the answer to the row `id` of the machine `name` back, as long as it was not sent. The
  card opens again with the note. `:none` says that nothing is kept for it.
  """
  @spec take_back(String.t(), String.t()) :: {:ok, String.t()} | {:error, :decided} | :none
  def take_back(name, id) do
    case kept(name)[id] do
      %{"state" => "waits"} = args ->
        # One that is on its way right now cannot be held back any more.
        if drop(id) == 1 do
          remember(%{args | "state" => "back"})
          :ok = Attention.broadcast()
          {:ok, "undone"}
        else
          {:error, :decided}
        end

      %{"state" => "tried"} ->
        {:error, :decided}

      _none ->
        :none
    end
  end

  @doc "The owner has read that their answer to the row `id` of `name` was not used."
  @spec seen(String.t(), String.t()) :: :ok
  def seen(name, id) do
    forget(name, id)
    Attention.broadcast()
  end

  @doc "Puts what is kept into the store, which forgets it with each restart."
  @spec load() :: :ok
  def load, do: Enum.each(jobs(), &remember(&1.args))

  ## The job

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"state" => "over"}}), do: {:snooze, @told}

  def perform(%Oban.Job{args: %{"state" => "changed"} = args}) do
    update(args["instance"], &Map.delete(&1, args["row"]))
    :ok
  end

  def perform(%Oban.Job{args: %{"instance" => name} = args} = job) do
    remember(args)

    cond do
      # Its entry is gone, or not read yet after a start.
      Store.get(name) == nil -> {:snooze, @unknown}
      away?(name) -> {:snooze, @offline}
      true -> send_it(args, job)
    end
  end

  defp send_it(%{"instance" => name, "kind" => kind, "remote_id" => id} = args, job) do
    opts =
      for {key, value} <- args["opts"],
          value != nil,
          do: {String.to_existing_atom(key), value}

    opts = opts ++ [key: args["key"], digest: digest(args)]

    case Remote.decide_approval(name, {String.to_existing_atom(kind), id}, opts) do
      {:ok, "already"} -> settled(args, job)
      {:ok, outcome} -> arrived(args, outcome)
      {:error, reason} when reason in [:gone, :not_found] -> settled(args, job)
      {:error, reason} when reason in [:offline, :timeout] -> tried(args, job)
      {:error, reason} -> refused(args, job, reason)
    end
  end

  # An update of that machine can give the same question another digest. What it asks is
  # compared then, and the answer goes with the digest of now.
  defp digest(%{"instance" => name, "remote_id" => id, "item" => had} = args) do
    with %{"digest" => now} = item when is_binary(now) <- item(name, id),
         true <- same?(asked(had), asked(item)) do
      now
    else
      _gone_or_changed -> args["digest"]
    end
  end

  defp asked(%{"detail" => %{"hold" => %{"payload" => %{} = payload}}}), do: payload
  defp asked(_item), do: nil

  defp same?(%{} = had, %{} = now), do: Map.take(now, Map.keys(had)) == had
  defp same?(_had, _now), do: false

  defp arrived(%{"instance" => name, "remote_id" => id, "row" => row} = args, outcome) do
    # Until the next snapshot the card would stand there as open.
    Store.update(name, fn
      %{snapshot: %{} = snapshot} = peer -> %{peer | snapshot: moved(snapshot, id, args, outcome)}
      peer -> peer
    end)

    update(name, &Map.delete(&1, row))
    :ok = Attention.broadcast()
    :ok
  end

  defp moved(snapshot, id, args, outcome) do
    {mine, waiting} = snapshot["waiting"] |> List.wrap() |> Enum.split_with(&(&1["id"] == id))
    snapshot = Map.put(snapshot, "waiting", waiting)

    if outcome == "kept" do
      now = DateTime.to_iso8601(DateTime.utc_now())

      answered =
        for item <- mine, do: Map.merge(item, %{"answer" => args["answer"], "answer_at" => now})

      Map.update(snapshot, "answered", answered, &(answered ++ List.wrap(&1)))
    else
      snapshot
    end
  end

  # Somebody settled it, or a try with no reply did. What it says there tells which.
  defp settled(%{"instance" => name} = args, job) do
    case ended(args) do
      {:error, _away} ->
        tried(args, job)

      hold ->
        if same_answer?(hold, args),
          do: arrived(args, "decided"),
          else: stays(args, job, "over", over_words(hold, name), @told)
    end
  end

  defp ended(%{"slug" => slug, "instance" => name, "remote_id" => id}) when is_binary(slug) do
    ref = "h-" <> (id |> String.split("-h-") |> List.last())

    case Remote.get_hold(name, slug, ref) do
      {:ok, %{"entry" => item}} ->
        with %Row{data: %{hold: %Hold{} = hold}} <- Remote.thread_row(name, item), do: hold

      {:error, reason} when reason in [:offline, :timeout] ->
        {:error, reason}

      _gone ->
        nil
    end
  end

  defp ended(_no_thread), do: nil

  defp same_answer?(%Hold{status: :approved, payload: payload}, %{"opts" => opts} = args) do
    case payload do
      %{"answers" => %{} = answers} -> answers == opts["answers"]
      %{"decision" => %{"choice" => choice}} -> choice == args["answer"]["choice"]
      _other -> false
    end
  end

  defp same_answer?(_hold, _args), do: false

  defp over_words(%Hold{status: :approved, result: "" <> _ = result}, name),
    do: "It was settled on #{name} before. #{result} Your answer was not sent."

  defp over_words(_hold, name),
    do: "It was closed on #{name} before. Your answer was not sent."

  defp tried(%{"state" => "tried"}, _job), do: {:snooze, @offline}
  defp tried(args, job), do: stays(args, job, "tried", nil, @offline)

  defp refused(args, job, reason) do
    {words, last?} =
      case reason do
        {:refused, words} -> {words, words == Remote.changed_words()}
        _updating -> {nil, false}
      end

    cond do
      last? ->
        stays(args, job, "changed", "The question changed. Your answer was not sent.", @told)

      args["refusals"] + 1 >= @refusals and words != nil ->
        stays(args, job, "changed", "Your answer was not sent. #{words}", @told)

      true ->
        note(%{args | "refusals" => args["refusals"] + 1}, job)
        {:snooze, @refused}
    end
  end

  defp stays(args, job, state, why, seconds) do
    note(Map.merge(args, %{"state" => state, "why" => why}), job)
    :ok = Attention.broadcast()
    {:snooze, seconds}
  end

  defp note(args, %{id: id}) do
    Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [args: args])
    remember(args)
  end

  ## The store

  defp remember(%{"instance" => name, "row" => row} = args),
    do: update(name, &Map.put(&1, row, args))

  defp forget(name, row) do
    drop(row)
    update(name, &Map.delete(&1, row))
  end

  defp update(name, fun),
    do: Store.update(name, &Map.put(&1, :kept_answers, fun.(&1[:kept_answers] || %{})))

  defp kept(name), do: (Store.get(name) || %{})[:kept_answers] || %{}

  defp item(name, id) do
    snapshot = (Store.get(name) || %{})[:snapshot] || %{}

    Enum.find(
      List.wrap(snapshot["waiting"]) ++ List.wrap(snapshot["snoozed"]),
      &(&1["id"] == id)
    )
  end

  defp drop(row) do
    ids = for %{id: id, args: %{"row" => ^row}} <- jobs(), do: id

    {dropped, _} =
      Repo.delete_all(from j in Oban.Job, where: j.id in ^ids and j.state != "executing")

    dropped
  end

  # Few answers wait at a time, so the args are compared here and not in SQL, which would need
  # its own JSON operators for each database.
  defp jobs do
    worker = inspect(__MODULE__)

    Repo.all(
      from j in Oban.Job,
        where: j.worker == ^worker,
        where: j.state in ["available", "scheduled", "executing", "retryable"],
        order_by: j.id
    )
  end
end
