defmodule Ontic.Threads.Provenance do
  @moduledoc """
  Which model answered each turn of a thread (ontic.web.threads.req.turn_provenance).

  A session's row holds the model it was started on. What a turn's `usage` names
  (`Ontic.Sessions.Turn`) is what answered it, and the two part when a program moves a
  running session to another model. So a turn's model is the one its usage names, and
  without one the last that answered in its session, or the one the session asked for.
  Its harness, profile, effort and tier are always those of its own session.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Harness.Models
  alias Ontic.Repo
  alias Ontic.Sessions.{Session, Turn}

  @typedoc """
  What answered one turn. `asked` is the model its session was started on, `confirmed?`
  whether the program named `model` itself, and `rerouted?` whether another model answered
  the turn before it in the same session. `switched?` is the owner's pick inside one session,
  which only a helper has: each turn from before it keeps what it `ran` on.
  """
  @type answer :: %{
          session_id: String.t(),
          seq: pos_integer() | nil,
          at: DateTime.t() | nil,
          harness: atom(),
          profile: String.t() | nil,
          model: String.t() | nil,
          asked: String.t() | nil,
          effort: atom() | nil,
          service_tier: String.t() | nil,
          access_program: String.t() | nil,
          helper?: boolean(),
          confirmed?: boolean(),
          rerouted?: boolean(),
          switched?: boolean()
        }

  @doc "The answers of every turn of the sessions `ids`, oldest first."
  @spec read([String.t()]) :: [answer()]
  def read([]), do: []

  def read(ids) do
    rows =
      Repo.all(
        from t in Turn,
          join: s in Session,
          on: s.id == t.session_id,
          where: t.session_id in ^ids,
          order_by: [asc: t.started_at, asc: t.seq],
          select:
            {map(t, [:session_id, :seq, :started_at, :usage, :ran]),
             map(s, [
               :id,
               :kind,
               :harness,
               :profile,
               :model,
               :effort,
               :service_tier,
               :access_program
             ])}
      )

    turns = for {turn, _session} <- rows, do: Map.put(turn, :at, turn.started_at)
    for_thread(turns, for({_turn, session} <- rows, uniq: true, do: session))
  end

  @doc """
  What answered each of `turns`, a thread's turns oldest first with their `session_id`,
  `seq`, `at`, `usage` and `ran`. `sessions` are the sessions they ran in.
  """
  @spec for_thread([map()], [map()]) :: [answer()]
  def for_thread(turns, sessions) do
    by_id = Map.new(sessions, &{&1.id, &1})
    turns = Enum.filter(turns, &is_map_key(by_id, &1.session_id))

    {answers, _last} =
      Enum.map_reduce(turns, %{}, fn turn, last ->
        answer = answer(turn, by_id[turn.session_id], last[turn.session_id])
        {answer, Map.put(last, turn.session_id, answer)}
      end)

    answers
  end

  defp answer(turn, session, before) do
    session = Map.merge(session, ran(turn[:ran]))
    switched? = before != nil and picked(before, before.asked) != picked(session, session.model)
    known = if before && not switched?, do: before.model, else: session.model
    usage = turn[:usage] || %{}
    model = answered(session.harness, usage, known)

    %{
      session_id: turn.session_id,
      seq: turn.seq,
      at: turn.at,
      harness: session.harness,
      profile: session.profile,
      model: model || known,
      asked: session.model,
      effort: session.effort,
      service_tier: session.service_tier,
      access_program: Map.get(session, :access_program),
      helper?: session[:kind] == :helper,
      switched?: switched?,
      confirmed?: model != nil and usage["model_confirmed"] == true,
      # The first answer of a session is what its own divider stands for: a session asked for
      # "default" or "opusplan" and the program picked. Codex says so when it moved a turn.
      rerouted?:
        model != nil and not same?(model, known) and
          ((before != nil and not switched?) or
             (session.harness == :codex and is_list(usage["models"])))
    }
  end

  defp ran(%{"model" => model} = ran),
    do: %{
      model: model,
      effort: Ontic.Helpers.effort(ran["effort"]),
      access_program: ran["access_program"]
    }

  defp ran(_same), do: %{}

  defp picked(run, model), do: {model, run.effort, Map.get(run, :access_program)}

  # Several models can answer in one turn, a subagent's too, and then the main one is only a
  # guess where the session was started on a short name. So the model of the turn before stays
  # when it is among them. Codex lists the models a turn moved through, the last one last.
  defp answered(_harness, %{"model" => model}, _known) when not is_binary(model), do: nil
  defp answered(:codex, %{"model" => model}, _known), do: model

  defp answered(_harness, %{"model" => model} = usage, known) do
    names = for name <- List.wrap(usage["models"]), is_binary(name), do: name
    (known && Enum.find([model | names], &same?(&1, known))) || model
  end

  defp answered(_harness, _usage, _known), do: nil

  @doc """
  The switches inside a session: each turn that another model answered than the one before it,
  as `t:Ontic.Threads.switch/0` with `reroute?`, and without it where the owner picked it.
  """
  @spec reroutes([answer()]) :: [map()]
  def reroutes(answers) do
    for %{rerouted?: rerouted?, switched?: switched?} = answer <- answers,
        rerouted? or switched? do
      answer
      |> Map.take([:harness, :profile, :model, :effort, :service_tier, :access_program, :at])
      |> Map.merge(%{id: "turn-#{answer.session_id}-#{answer.seq}", reroute?: rerouted?})
    end
  end

  @doc """
  What the thread runs on now: `runs`, its own pick, with the model that answered last where
  its newest session was started on that pick.
  """
  @spec current([answer()], map() | nil) :: %{harness: atom() | nil, model: String.t() | nil}
  def current(answers, runs) do
    runs = %{harness: runs[:harness], model: runs[:model]}

    case List.last(answers) do
      %{harness: harness, asked: asked, model: model} when harness == runs.harness ->
        if same?(asked, runs.model), do: %{runs | model: model}, else: runs

      _another ->
        runs
    end
  end

  @doc "Whether `answer` came from another harness or model than `now` (`current/2`)."
  @spec earlier?(answer(), map()) :: boolean()
  def earlier?(_answer, %{harness: nil}), do: false
  def earlier?(%{harness: harness}, %{harness: now}) when harness != now, do: true
  def earlier?(%{model: model}, %{model: now}), do: not same?(model, now)

  # A model has a long name with a date or a context size, and a short one with no version,
  # such as "opus", which can mean any version of it. A model nobody named is no other model.
  defp same?(a, b) when is_nil(a) or is_nil(b), do: true
  defp same?(a, a), do: true

  defp same?(a, b) do
    {a, b} = {bare(a), bare(b)}

    Models.label(a) == Models.label(b) or
      (Enum.any?([a, b], &(not String.match?(&1, ~r/\d/))) and Models.short(a) == Models.short(b))
  end

  defp bare(model), do: String.replace(model, ~r/\[\w+\]\z/, "")
end
