defmodule Ontic.Fleet.KeptAnswers do
  @moduledoc """
  The owner's answers to cards of a linked machine that is out of reach
  (ontic.attention.kept_answers).

  Each answer is one job, so it outlives the page and a restart. It is written before the first
  try, so a page that closes meanwhile loses nothing. The job waits until that machine answers and
  then sends the answer as the tap would have: with the digest of the card they saw and one key
  for every try. That machine settles a card once, so an answer never counts twice. The
  peer's entry in `Ontic.Fleet.Store` has a copy of the job's args under `:kept_answers`, from
  which `Ontic.Fleet.Remote` draws the card without a query.

  What changes the answer to one card runs under one lock (`locked/2`): a tap, Take back and the
  job's own steps.

  Only an answer to a decision or a question is kept. What runs something, signs something off or
  makes Ontic act is not: a yes that arrives late could meet a state the owner never saw. Nor is
  a secret, which Ontic promises not to keep.

  `state` in the args says where an answer stands:

    * `waits`: it was never sent, so it can be taken back.
    * `tried`: it is on its way, or no reply came. It may have arrived, so it cannot be taken
      back, and before another try that machine says how the card stands.
    * `changed`: the card reads otherwise now. It is open again with the reason and the note.
    * `over`: somebody settled the card before. It stays until the owner has seen that.
    * `back`: they took it back, and the card has their note. Only the store knows this one.
  """
  # What goes wrong in a try never uses up the job (`perform/1`). Only a killed one counts.
  use Oban.Worker, queue: :delivery, max_attempts: 1_000

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Attention, Holds, Repo}
  alias Ontic.Attention.Row
  alias Ontic.Fleet.{Peer, Remote, Store}
  alias Ontic.Holds.{Hold, Words}
  alias Ontic.Ontology.DecisionAsk

  @offline 5
  # The page that sends an answer hears more than this long before whether it arrived.
  @first 30
  @refused 30
  @unknown 60
  # Oban deletes ended jobs, so one that only tells how it went stays a scheduled one.
  @told 30 * 24 * 60 * 60
  # A refusal can be a machine that is about to update. After this many the card opens again.
  @refusals 5
  # That machine knows a key for 10 minutes. Later the same try could answer a card that they
  # opened again there.
  @known 9 * 60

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
  def answer(%Row{data: %{instance: name, remote_id: id}} = row, opts) do
    item = item(name, id)
    waiting = waiting(name, row.id)

    cond do
      # The first answer counts, also against a tap on a page that still shows the card open.
      waiting != nil ->
        {:ok, {:waits, shown(waiting)}}

      not keeps?(row, opts) ->
        send_only(row, opts)

      why = unfit(row, item, opts) ->
        if away?(name), do: {:error, {:refused, why}}, else: send_only(row, opts)

      true ->
        keep(row, item, opts)
    end
  end

  # Nothing of it stays here, and that machine says what is wrong with it.
  defp send_only(%Row{id: id, kind: kind, data: data}, opts) do
    with {:ok, _outcome} = reply <-
           Remote.decide_approval(data.instance, {kind, data.remote_id}, opts) do
      forget(data.instance, id)
      reply
    end
  end

  # Why the answer must not be written down, or nil. The card can have changed since this page
  # drew it, and a text can hold a secret.
  defp unfit(%Row{data: %{digest: digest, hold: hold}}, item, opts) do
    {choice, note, _own?} = Words.answer(opts[:choice], opts[:note])

    cond do
      item["digest"] != digest ->
        Remote.changed_words()

      opts[:decision] == "decide" ->
        case DecisionAsk.check(hold, choice || "", note) do
          :ok -> nil
          {:error, :empty_choice} -> "Pick a choice or write an answer first."
          {:error, _secret} -> "It may hold a secret, so Ontic does not keep it."
        end

      true ->
        nil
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

  defp keep(%Row{id: id, kind: kind, data: %{instance: name} = data} = row, item, opts) do
    away? = away?(name)
    opts = Keyword.put(opts, :key, Ecto.UUID.generate())
    args = args(row, item, opts, if(away?, do: "waits", else: "tried"))

    case locked(id, fn -> admit(args, away?) end) do
      {:first, %{"answer" => _} = first} ->
        {:ok, {:waits, shown(first)}}

      {:mine, mine} when away? ->
        {:ok, {:waits, shown(mine)}}

      {:mine, mine} ->
        case Remote.decide_approval(name, {kind, data.remote_id}, opts) do
          {:error, reason} when reason in [:offline, :timeout] ->
            locked(id, fn -> if(job(id), do: remember(mine)) end)
            :ok = Attention.broadcast()
            {:ok, {:waits, shown(mine)}}

          {:error, _refused} = error ->
            locked(id, fn -> delete(id) end)
            error

          reply ->
            forget(name, id)
            reply
        end
    end
  end

  # One answer at a time has a job. An ended one makes room.
  defp admit(%{"row" => id} = args, away?) do
    case job(id) do
      %{args: %{"state" => state} = first} when state in ["waits", "tried"] ->
        {:first, first}

      _none_or_ended ->
        delete(id)
        args |> new(schedule_in: if(away?, do: @offline, else: @first)) |> Oban.insert!()
        args = args |> Jason.encode!() |> Jason.decode!()

        if away? do
          remember(args)
          :ok = Attention.broadcast()
        end

        {:mine, args}
    end
  end

  defp args(%Row{data: data} = row, item, opts, state) do
    now = DateTime.to_iso8601(DateTime.utc_now())

    %{
      "row" => row.id,
      "instance" => data.instance,
      "kind" => to_string(row.kind),
      "remote_id" => data.remote_id,
      "slug" => get_in(data, [:thread, :slug]),
      "item" => item,
      "digest" => data.digest,
      "key" => opts[:key],
      "opts" =>
        opts
        |> Keyword.take([:decision, :choice, :note, :answers, :own_answers])
        |> Map.new(fn {key, value} -> {to_string(key), value} end),
      "answer" => said(opts),
      "at" => now,
      "state" => state,
      "tried_at" => if(state == "tried", do: now),
      "refusals" => 0
    }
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
    locked(id, fn ->
      case job(id) do
        # The job looks again before it sends, so a deleted one never goes out.
        %{args: %{"state" => "waits", "instance" => ^name} = args} ->
          delete(id)
          remember(%{args | "state" => "back"})
          :ok = Attention.broadcast()
          {:ok, "undone"}

        %{args: %{"state" => "tried"}} ->
          {:error, :decided}

        _none ->
          :none
      end
    end)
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
  def perform(%Oban.Job{id: id, args: %{"row" => row}}) do
    now = fn -> Repo.get(Oban.Job, id) end

    # Take back and a new answer delete the job, also one that runs.
    case locked(row, fn -> with(%{args: args} = job <- now.(), do: remember(args) && job) end) do
      nil -> :ok
      job -> go(job.args, job)
    end
  catch
    kind, reason ->
      Logger.error(
        "A kept answer waits for its next try: #{Exception.format(kind, reason, __STACKTRACE__)}"
      )

      {:snooze, @unknown}
  end

  defp go(%{"state" => "over"}, _job), do: {:snooze, @told}

  defp go(%{"state" => "changed"} = args, _job) do
    update(args["instance"], &Map.delete(&1, args["row"]))
    :ok
  end

  defp go(%{"instance" => name, "state" => state} = args, job) do
    cond do
      # Its entry is gone, or not read yet after a start.
      Store.get(name) == nil -> {:snooze, @unknown}
      away?(name) -> {:snooze, @offline}
      state == "tried" -> ask(args, job)
      true -> if(claim(args, job), do: send_it(args, job), else: :ok)
    end
  end

  # From here on it may arrive. What the card shows follows once no reply came.
  defp claim(%{"row" => row} = args, %{id: id}) do
    tried = %{args | "state" => "tried", "tried_at" => DateTime.to_iso8601(DateTime.utc_now())}
    locked(row, fn -> write(id, tried) == 1 end)
  end

  # An earlier try may have arrived, so that machine says first how the card stands.
  defp ask(args, job) do
    case there(args) do
      {:error, _away} ->
        {:snooze, @offline}

      hold ->
        if(open?(hold) and known?(args), do: send_it(args, job), else: settled(hold, args, job))
    end
  end

  defp known?(%{"tried_at" => at}) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    DateTime.diff(DateTime.utc_now(), at) < @known
  end

  defp open?(%Hold{status: :pending, answer_at: nil}), do: true
  defp open?(_hold), do: false

  defp send_it(%{"instance" => name, "kind" => kind, "remote_id" => id} = args, job) do
    opts =
      for {key, value} <- args["opts"],
          value != nil,
          do: {String.to_existing_atom(key), value}

    opts = opts ++ [key: args["key"], digest: digest(args)]

    case Remote.decide_approval(name, {String.to_existing_atom(kind), id}, opts) do
      {:ok, outcome} when outcome != "already" -> arrived(args, outcome)
      {:error, reason} when reason in [:offline, :timeout] -> tried(args, job)
      {:error, reason} when reason not in [:gone, :not_found] -> refused(args, job, reason)
      _settled -> with_there(args, job)
    end
  end

  defp with_there(args, job) do
    case there(args) do
      {:error, _away} -> tried(args, job)
      hold -> settled(hold, args, job)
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

  defp same?(%{} = had, now), do: had == now
  defp same?(_had, _now), do: false

  defp arrived(%{"instance" => name, "remote_id" => id, "row" => row} = args, outcome) do
    # Until the next snapshot the card would stand there as open.
    Store.update(name, fn
      %{snapshot: %{} = snapshot} = peer -> %{peer | snapshot: moved(snapshot, id, args, outcome)}
      peer -> peer
    end)

    forget(name, row)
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
  defp settled(hold, %{"instance" => name} = args, job) do
    cond do
      open?(hold) ->
        why = "#{name} did not reply to your answer, and the question is still open there."
        stays(args, job, "changed", why, @told)

      same_answer?(hold, args) ->
        arrived(args, "decided")

      true ->
        # One with no reply was sent, and only did not count.
        not_sent = if args["state"] == "tried", do: "not used", else: "not sent"
        why = "#{over_words(hold, name)} Your answer was #{not_sent}."
        stays(args, job, "over", why, @told)
    end
  end

  # The card as that machine has it now, nil when it has none, or an error to ask again.
  defp there(%{"slug" => slug, "instance" => name, "remote_id" => id}) when is_binary(slug) do
    ref = "h-" <> (id |> String.split("-h-") |> List.last())

    case Remote.get_hold(name, slug, ref) do
      {:ok, %{"entry" => %{"item" => %{} = item}}} -> hold(name, item)
      {:error, reason} when reason in [:offline, :timeout] -> {:error, reason}
      _not_told -> listed(name, id)
    end
  end

  defp there(%{"instance" => name, "remote_id" => id}), do: listed(name, id)

  defp listed(name, id), do: if(item = item(name, id), do: hold(name, item))

  defp hold(name, item),
    do: with(%Row{data: %{hold: %Hold{} = hold}} <- Remote.thread_row(name, item), do: hold)

  defp same_answer?(%Hold{status: :pending, answer: %{"choice" => _} = answer}, args),
    do: same_words?(answer, args["answer"])

  defp same_answer?(%Hold{status: :approved, payload: payload}, %{"opts" => opts} = args) do
    case payload do
      %{"answers" => %{} = answers} -> plain(answers) == plain(opts["answers"])
      %{"decision" => %{"choice" => _} = decision} -> same_words?(decision, args["answer"])
      _other -> false
    end
  end

  defp same_answer?(_hold, _args), do: false

  defp same_words?(one, other),
    do: Enum.all?(~w(choice note own), &((one[&1] || nil) == (other[&1] || nil)))

  defp plain(%{} = answers) do
    for {id, said} <- answers,
        said = for(text <- List.wrap(said), text = Words.clean(text), do: text),
        said != [],
        into: %{},
        do: {id, said}
  end

  defp plain(_none), do: %{}

  defp over_words(%Hold{status: :approved, result: "" <> _ = result}, name),
    do: "It was settled on #{name} before. #{result}"

  defp over_words(%Hold{status: :pending, answer: %{"choice" => choice}}, name),
    do: "It was answered on #{name} before, with #{choice}."

  defp over_words(_hold, name),
    do: "It was closed on #{name} before."

  defp tried(args, job) do
    tried = Repo.get(Oban.Job, job.id)
    stays((tried && tried.args) || args, job, "tried", nil, @offline)
  end

  # Nothing of it was taken, so a first try that is refused can still be taken back.
  defp refused(%{"instance" => name} = args, job, reason) do
    words =
      with({:refused, words} <- reason, do: words, else: (_ -> "#{name} could not take it."))

    args = Map.update!(args, "refusals", &(&1 + 1))

    cond do
      words == Remote.changed_words() ->
        stays(args, job, "changed", "The question changed. Your answer was not sent.", @told)

      args["refusals"] >= @refusals ->
        stays(args, job, "changed", "Your answer was not sent. #{words}", @told)

      true ->
        stays(args, job, args["state"], nil, @refused)
    end
  end

  defp stays(args, job, state, why, seconds) do
    args = Map.merge(args, %{"state" => state, "why" => why})
    locked(args["row"], fn -> if(write(job.id, args) == 1, do: remember(args)) end)
    :ok = Attention.broadcast()
    {:snooze, seconds}
  end

  defp write(id, args) do
    {count, _} = Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [args: args])
    count
  end

  defp locked(row, fun),
    do: :global.trans({{__MODULE__, row}, self()}, fun, [node()], :infinity)

  ## The store

  defp remember(%{"instance" => name, "row" => row} = args),
    do: update(name, &Map.put(&1, row, args))

  defp forget(name, row) do
    locked(row, fn ->
      delete(row)
      update(name, &Map.delete(&1, row))
    end)
  end

  defp update(name, fun),
    do: Store.update(name, &Map.put(&1, :kept_answers, fun.(&1[:kept_answers] || %{})))

  defp kept(name), do: (Store.get(name) || %{})[:kept_answers] || %{}

  defp item(name, id) do
    snapshot = (Store.get(name) || %{})[:snapshot] || %{}

    Enum.find(
      Enum.flat_map(~w(waiting snoozed answered), &List.wrap(snapshot[&1])),
      &(&1["id"] == id)
    )
  end

  defp job(row), do: Enum.find(jobs(), &(&1.args["row"] == row))

  defp delete(row) do
    ids = for %{id: id, args: %{"row" => ^row}} <- jobs(), do: id
    Repo.delete_all(from j in Oban.Job, where: j.id in ^ids)
  end

  # Few answers wait at a time, so the args are compared here and not in SQL, which would need
  # its own JSON operators for each database.
  defp jobs do
    worker = inspect(__MODULE__)

    Repo.all(
      from j in Oban.Job,
        where: j.worker == ^worker,
        where: j.state in ["available", "scheduled", "executing", "retryable"],
        order_by: j.inserted_at
    )
  end
end
