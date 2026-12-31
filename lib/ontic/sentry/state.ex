defmodule Ontic.Sentry.State do
  @moduledoc """
  How one watched Sentry issue goes from first seen to closed and back (ontic.sentry.states). It
  is pure: it reads no clock and saves nothing. Whoever keeps the rows applies the changes in one
  transaction and does the effects after it.

  An input is a name and what is known with it, always with the time `at`:

    * `:seen`, the newest `facts` of the issue
    * `:asked`, the question `ask_id` went out
    * `:worker_found`, a live worker `worker_ref` is on its ticket already
    * `:answer`, one of `have_it`, `start_agent`, `noise` and `later`, `by` whom, with its details
    * `:due`, the clock looks at it
    * `:release`, `version` is live, whatever is in it
    * `:fix_stopped`, its pull request was closed unmerged (`what: :pr`) or its worker is over
      (`what: :worker`)
    * `:deployed`, the fix is live, `proof` is `:proven` or `:told`
    * `:rolled_back`, a release without the fix is live
    * `:quiet`, a complete `proof` without an event that counts, and `:verified`, one that allows
      the close too
    * `:bad`, a `proof` with events that count, the newest at `last`
    * `:gap`, the quiet time was not watched without a break
    * `:over_limit`, noise beyond its limit
    * `:close`, `by` hand
    * `:start_failed`, no worker could be started for it, and `why`
    * `:asks_anew`, its question was taken back, since somebody else leads the project now
    * `:overslept`, its Home was away when its time came
    * `:activated`, the watch begins to ask in earnest

  While a watch only writes down what it would ask, `by` is "shadow". `:activated` takes those lines
  back out, since none of it happened.

  An input that means nothing in a state gives `:ignore`.
  """
  alias Ontic.Events.Sentry.Places
  alias Ontic.Sentry.{Incident, Place}

  @typedoc "What to do once the changes are saved. `:ticket` brings its ticket in line with it."
  @type effect :: :follow | :remind | :ticket | :worker

  @type input :: {atom(), %{required(:at) => DateTime.t(), optional(atom()) => term()}}

  @defaults %{
    min_events: 3,
    min_users: 2,
    settle_minutes: 2,
    ask_every_minutes: 30,
    answer_hours: 4,
    ticket_hours: 2,
    urgent_hours: 1,
    stall_hours: 72,
    grace_minutes: 30,
    quiet_hours: 24
  }

  @log 100
  # Sentry answers the requests of one proof at different moments, so one alone proves no return.
  @between_bad 5 * 60
  # The clocks of the two machines and of Sentry may differ.
  @skew 2 * 60
  @shadow "shadow"
  # What a deadline gets that passed while Home slept, and how old an issue may be at the start.
  @after_sleep_minutes 60
  @recent_hours 24

  @open [:new, :asked, :being_fixed, :fix_deployed, :watching, :known_noise]

  @question %{
    ask_id: nil,
    asked_at: nil,
    asked_count: 0,
    snoozed_until: nil,
    snooze_release: nil
  }

  @fix %{
    start_id: nil,
    worker_ref: nil,
    pr_repo: nil,
    pr_number: nil,
    merge_sha: nil,
    merged_at: nil
  }

  @live %{
    fix_release: nil,
    deployed_at: nil,
    deploy_proof: nil,
    grace_until: nil,
    quiet_from: nil,
    watch_until: nil,
    quiet_restarts: 0,
    bad_proofs: 0
  }

  @doc "What a link goes by until its settings say otherwise."
  @spec defaults() :: map()
  def defaults, do: @defaults

  @doc """
  Whether an issue without a row gets one: it is new since the baseline or came back in Sentry,
  and it reaches either number, or it is fatal.
  """
  @spec opens?(Place.t(), map(), map()) :: boolean()
  def opens?(place, facts, settings \\ @defaults)
  def opens?(%{baseline: nil}, _facts, _settings), do: false

  def opens?(place, facts, settings) do
    (Place.new?(place, facts) or facts["regressed"] == true) and
      (fatal?(facts) or facts["count"] >= settings.min_events or
         facts["users"] >= settings.min_users)
  end

  @doc "The fields of a new row for the issue of `facts`, and what to do with it."
  @spec open(Place.t(), map(), DateTime.t(), map()) :: {map(), [effect()]}
  def open(place, facts, at, settings \\ @defaults) do
    new? = Place.new?(place, facts)

    fields = %{
      sentry_issue_id: facts["id"],
      short_id: facts["short_id"],
      url: facts["url"],
      level: facts["level"],
      state: :new,
      reason: if(new?, do: :created, else: :regressed),
      urgent: new? and fatal?(facts),
      count: facts["count"],
      users: facts["users"],
      first_seen: time(facts["first_seen"]),
      last_seen: time(facts["last_seen"]),
      due_at: later(at, settings.settle_minutes, :minute),
      log: [line(at, nil, nil, :new)]
    }

    {fields, [:follow]}
  end

  @doc "Whether an issue without a row would get one if the floor were lower."
  @spec small?(Place.t(), map(), map()) :: boolean()
  def small?(place, facts, settings) do
    any = Map.merge(settings, %{min_events: 0, min_users: 0})
    opens?(place, facts, any) and not opens?(place, facts, settings)
  end

  defp fatal?(facts), do: facts["level"] == "fatal"

  @doc "What `input` changes in `row`, and what to do then."
  @spec next(Incident.t(), input(), map()) :: {map(), [effect()]} | :ignore
  def next(row, input, settings \\ @defaults)

  # A ticket that is there already is a real one, and hears how its incident stands.
  def next(row, {:activated, %{at: at}}, _settings) do
    begun = if row.state in [:new, :asked], do: begun(row, at), else: %{}
    real = Enum.reject(row.log, &(&1["actor"] == @shadow))
    log = if begun == %{}, do: real, else: real ++ [line(at, nil, :new, begun.state)]
    kept = %{log: log, ticket_want: row.ticket_id && row.ticket_want}

    if begun == %{} and Map.take(row, [:log, :ticket_want]) == kept,
      do: :ignore,
      else: {Map.merge(begun, kept), if(row.ticket_id, do: [:ticket], else: [])}
  end

  def next(row, {name, %{at: at} = input}, settings) do
    with {changes, effects} <- step(row.state, name, row, input, settings) do
      to = Map.get(changes, :state, row.state)

      if name == :seen and to == row.state,
        do: {changes, effects},
        else: {Map.put(changes, :log, logged(row, line(at, input[:by], row.state, to))), effects}
    end
  end

  defp begun(row, at) do
    if DateTime.diff(at, row.last_seen, :hour) < @recent_hours,
      do: Map.merge(@question, %{state: :new, urgent: false, due_at: at}),
      else: :shadow |> closed(at) |> Map.put(:snapshot, row.proof)
  end

  defp logged(row, line), do: Enum.take(row.log ++ [line], -@log)

  defp line(at, by, from, to) do
    %{
      "at" => DateTime.to_iso8601(at),
      "actor" => by || "ontic",
      "from" => from && to_string(from),
      "to" => to_string(to)
    }
  end

  # What Sentry says about it now. Counts alone decide nothing.

  defp step(:known_noise, :seen, row, %{facts: facts, at: at}, _settings) do
    seen = seen(row, facts)

    if Map.has_key?(seen, :last_seen) and passed?(time(row.noise["until"]), at),
      do: {seen |> Map.merge(asks_again(:over_limit, at)) |> Map.put(:noise, nil), []},
      else: changed(seen)
  end

  # Closed by hand, it stays closed until it was quiet for a day.
  defp step(:closed, :seen, %{closed_reason: :by_hand} = row, %{facts: facts}, settings) do
    seen = seen(row, facts)
    last = seen[:last_seen]

    if last && noisy?(row, last, settings),
      do: {Map.put(seen, :quiet_from, last), []},
      else: changed(seen)
  end

  defp step(_state, :seen, row, %{facts: facts}, _settings), do: changed(seen(row, facts))

  defp step(state, :close, row, %{at: at}, _settings) when state in @open do
    {closed(:by_hand, at) |> Map.merge(%{quiet_from: at, snapshot: row.proof}), [:ticket]}
  end

  # Sleep proves no quiet, so only the deadline moves.
  defp step(state, :overslept, row, %{at: at}, _settings) when state in [:asked, :being_fixed] do
    if passed?(row.due_at, at),
      do: {%{due_at: later(at, @after_sleep_minutes, :minute)}, []},
      else: :ignore
  end

  # The question and its answer.

  defp step(:new, :asked, row, %{at: at, ask_id: ask_id}, settings) do
    hours = if row.urgent, do: settings.urgent_hours, else: settings.answer_hours

    {%{state: :asked, ask_id: ask_id, asked_at: at, asked_count: 1, due_at: later(at, hours)}, []}
  end

  defp step(:new, :worker_found, _row, %{at: at, worker_ref: ref}, settings) do
    {%{state: :being_fixed, worker_ref: ref, due_at: later(at, settings.stall_hours)}, []}
  end

  defp step(:asked, :asks_anew, _row, %{at: at}, _settings),
    do: {Map.merge(@question, %{state: :new, due_at: at}), []}

  defp step(:asked, :answer, row, input, settings), do: answer(input.answer, row, input, settings)

  defp step(:asked, :due, row, %{at: at}, settings) do
    cond do
      not passed?(row.due_at, at) ->
        :ignore

      row.snoozed_until ->
        snooze_over(row, at)

      row.asked_count == 1 ->
        hours = if row.urgent, do: settings.urgent_hours, else: settings.ticket_hours
        {%{asked_count: 2, due_at: later(at, hours)}, [:remind]}

      row.asked_count == 2 ->
        {%{asked_count: 3, due_at: nil}, [:ticket]}

      true ->
        :ignore
    end
  end

  defp step(
         :asked,
         :release,
         %{snooze_release: old} = row,
         %{at: at, version: version},
         _settings
       )
       when is_binary(old) and version != old,
       do: snooze_over(row, at)

  # The fix.

  defp step(:being_fixed, :due, %{pr_number: nil} = row, %{at: at}, _settings) do
    if passed?(row.due_at, at), do: stalled(row, %{}, at), else: :ignore
  end

  defp step(:being_fixed, :fix_stopped, row, %{at: at, what: what}, _settings) do
    gone =
      case what do
        :pr -> %{pr_repo: nil, pr_number: nil}
        :worker -> %{worker_ref: nil}
      end

    left = Map.merge(row, gone)

    cond do
      left == row -> :ignore
      left.pr_number || left.worker_ref -> {gone, []}
      true -> stalled(row, gone, at)
    end
  end

  # It is asked about again at once, and the question says why.
  defp step(:being_fixed, :start_failed, %{worker_ref: nil} = row, %{at: at, why: why}, _settings)
       when row.start_id != nil do
    changes = %{start_id: nil, answer: Map.put(row.answer, "failed", why)}
    {row.reason |> asks_again(at) |> Map.delete(:urgent) |> Map.merge(changes), []}
  end

  defp step(state, :deployed, _row, input, settings) when state in [:asked, :being_fixed],
    do: {deployed(input, settings), []}

  defp step(state, :rolled_back, _row, _input, _settings)
       when state in [:fix_deployed, :watching],
       do: {Map.merge(@live, %{state: :being_fixed, due_at: nil}), []}

  # The quiet time.

  defp step(:fix_deployed, quiet, row, %{proof: proof}, settings)
       when quiet in [:quiet, :verified] do
    read = time(proof["read_at"])

    if passed?(row.grace_until, read),
      do: {proof |> quiet_from(read, settings) |> Map.put(:snapshot, proof), []},
      else: :ignore
  end

  defp step(:watching, quiet, %{quiet_from: nil}, %{proof: proof}, settings)
       when quiet in [:quiet, :verified],
       do: {quiet_from(proof, time(proof["read_at"]), settings), []}

  defp step(:watching, :verified, row, %{at: at, proof: proof}, _settings) do
    if passed?(DateTime.add(row.watch_until, @skew), time(proof["read_at"])),
      do: {closed(:fixed, at) |> Map.merge(%{proof: proof, snapshot: proof}), [:ticket]},
      else: {%{proof: proof, bad_proofs: 0}, []}
  end

  defp step(:watching, :quiet, _row, %{proof: proof}, _settings),
    do: {%{proof: proof, bad_proofs: 0}, []}

  defp step(:watching, :gap, %{quiet_from: from} = row, _input, _settings) when from != nil do
    {%{
       quiet_from: nil,
       watch_until: nil,
       quiet_restarts: row.quiet_restarts + 1,
       bad_proofs: 0
     }, []}
  end

  defp step(:closed, quiet, _row, %{at: at, proof: proof}, _settings)
       when quiet in [:quiet, :verified],
       do: {%{proof: proof, bad_proofs: 0, reconciled_at: at}, []}

  # It is back once two proofs say so.

  defp step(state, :bad, row, %{at: at, proof: proof}, _settings)
       when state in [:fix_deployed, :watching] do
    if state == :fix_deployed and not passed?(row.grace_until, time(proof["read_at"])),
      do: :ignore,
      else: twice(row, proof, fn -> {failed(at), []} end)
  end

  defp step(:closed, :bad, %{closed_reason: :by_hand} = row, input, settings) do
    if noisy?(row, input.last, settings),
      do: {%{quiet_from: latest(row.quiet_from, input.last), bad_proofs: 0}, []},
      else: twice(row, input.proof, fn -> back(row, input.at) end)
  end

  defp step(:closed, :bad, row, %{at: at, proof: proof}, _settings),
    do: twice(row, proof, fn -> back(row, at) end)

  defp step(:known_noise, :over_limit, _row, %{at: at}, _settings),
    do: {Map.put(asks_again(:over_limit, at), :noise, nil), []}

  defp step(_state, _name, _row, _input, _settings), do: :ignore

  defp answer(:have_it, row, %{deployed: true} = input, settings) do
    changes =
      @fix
      |> Map.merge(named(input))
      |> Map.merge(deployed(Map.put(input, :proof, :told), settings))
      |> Map.put(:answer, answered(row, input))

    {changes, [:ticket]}
  end

  defp answer(:have_it, row, input, settings) do
    {being_fixed(row, input, settings) |> Map.merge(named(input)), [:ticket]}
  end

  defp answer(:start_agent, row, input, settings) do
    {being_fixed(row, input, settings)
     |> Map.merge(named(input))
     |> Map.put(:start_id, input.start_id), [:ticket, :worker]}
  end

  defp answer(:noise, row, %{at: at} = input, _settings) do
    noise = %{
      "most_per_hour" => input[:most_per_hour] || 50,
      "until" => at |> later((input[:days] || 90) * 24) |> DateTime.to_iso8601()
    }

    {Map.merge(@question, %{
       state: :known_noise,
       noise: noise,
       answer: answered(row, input),
       due_at: nil
     }), []}
  end

  defp answer(:later, row, %{at: at} = input, _settings) do
    until = input[:hours] && later(at, input.hours)

    {%{
       answer: answered(row, input),
       snoozed_until: until,
       snooze_release: input[:release],
       due_at: until
     }, []}
  end

  defp being_fixed(row, input, settings) do
    @question
    |> Map.merge(@fix)
    |> Map.merge(@live)
    |> Map.merge(%{
      state: :being_fixed,
      answer: answered(row, input),
      due_at: later(input.at, settings.stall_hours)
    })
  end

  defp named(input),
    do: Map.take(input, [:pr_repo, :pr_number, :ticket_board, :ticket_id, :same_as_id])

  defp answered(row, input) do
    %{
      "ask_id" => row.ask_id,
      "answer" => to_string(input.answer),
      "by" => input.by,
      "at" => DateTime.to_iso8601(input.at),
      "note" => input[:note]
    }
  end

  defp deployed(%{at: at, proof: proof} = input, settings) do
    grace = later(at, settings.grace_minutes, :minute)

    Map.merge(@question, %{
      state: :fix_deployed,
      deploy_proof: proof,
      deployed_at: at,
      fix_release: input[:release],
      grace_until: grace,
      due_at: grace
    })
  end

  defp quiet_from(proof, read, settings) do
    until = later(read, settings.quiet_hours)

    %{
      state: :watching,
      proof: proof,
      bad_proofs: 0,
      quiet_from: read,
      watch_until: until,
      due_at: until
    }
  end

  # Without an event since the answer nobody is asked. The clock looks again.
  defp snooze_over(row, at) do
    if DateTime.after?(row.last_seen, time(row.answer["at"])) do
      {asks_again(row.reason, at) |> Map.delete(:urgent), []}
    else
      until = later(at, 7 * 24)
      {%{snoozed_until: until, snooze_release: nil, due_at: until}, []}
    end
  end

  defp stalled(row, gone, at) do
    if DateTime.after?(row.last_seen, since(row)),
      do: {:fix_stalled |> asks_again(at) |> Map.merge(gone), []},
      else: {Map.put(gone, :due_at, later(at, 24)), []}
  end

  # When it came into the state it is in.
  defp since(%{log: log, state: state}) do
    state = to_string(state)

    log
    |> Enum.reverse()
    |> Enum.find(&(&1["to"] == state and &1["from"] != state))
    |> then(&time(&1["at"]))
  end

  defp asks_again(reason, at),
    do: Map.merge(@question, %{state: :new, reason: reason, urgent: false, due_at: at})

  # The fix stays on the row, since the question names it.
  defp failed(at) do
    :fix_failed
    |> asks_again(at)
    |> Map.merge(%{urgent: true, bad_proofs: 0, quiet_from: nil, watch_until: nil})
  end

  defp back(row, at) do
    earlier = %{
      "episode" => row.episode,
      "count" => row.count,
      "users" => row.users,
      "first_seen" => DateTime.to_iso8601(row.first_seen),
      "last_seen" => DateTime.to_iso8601(row.last_seen),
      "pr_repo" => row.pr_repo,
      "pr_number" => row.pr_number,
      "fix_release" => row.fix_release,
      "closed_at" => DateTime.to_iso8601(row.closed_at),
      "closed_reason" => to_string(row.closed_reason)
    }

    changes =
      :recurred
      |> asks_again(at)
      |> Map.merge(@fix)
      |> Map.merge(@live)
      |> Map.merge(%{
        urgent: true,
        episode: row.episode + 1,
        history: row.history ++ [earlier],
        closed_at: nil,
        closed_reason: nil
      })

    {changes, [:follow, :ticket]}
  end

  defp closed(reason, at) do
    Map.merge(@question, %{
      state: :closed,
      closed_at: at,
      closed_reason: reason,
      reconciled_at: at,
      bad_proofs: 0,
      noise: nil,
      due_at: nil
    })
  end

  defp twice(%{bad_proofs: 0}, proof, _back), do: {%{proof: proof, bad_proofs: 1}, []}

  defp twice(row, proof, back) do
    first = time(row.proof["read_at"])

    with true <- DateTime.diff(time(proof["read_at"]), first) >= @between_bad,
         {changes, effects} <- back.() do
      {Map.put(changes, :proof, proof), effects}
    else
      false -> :ignore
    end
  end

  defp noisy?(row, last, settings),
    do: DateTime.before?(last, later(row.quiet_from, settings.quiet_hours))

  # An old event can leave Sentry, so its newest one may lie before what is known.
  defp seen(row, facts) do
    fresh = %{
      count: facts["count"],
      users: facts["users"],
      level: facts["level"],
      url: facts["url"],
      last_seen: latest(row.last_seen, time(facts["last_seen"]))
    }

    Map.reject(fresh, fn {key, value} -> Map.fetch!(row, key) == value end)
  end

  defp changed(changes) when changes == %{}, do: :ignore
  defp changed(changes), do: {changes, []}

  defp latest(a, b), do: Enum.max([a, b], DateTime)

  defp passed?(nil, _at), do: false
  defp passed?(time, at), do: not DateTime.after?(time, at)

  defp later(at, n, unit \\ :hour), do: DateTime.add(at, n, unit)

  defp time(text), do: Places.time(text)
end
