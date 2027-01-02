defmodule OnticWeb.ThreadLive.Marks do
  @moduledoc """
  What the history strip shows of the thread's turns, a page at a time
  (ontic.web.threads.req.turn_marks): when each was, its first words, and the artifacts made
  and the questions asked before the next. They are the owner's. Where the owner wrote fewer than
  two, those that an agent's message began count too (`Ontic.Sessions.Turn.agent?/2`), each with
  the agent's name. A page reads the prompts it names and nothing between them, so a long thread
  costs no more than a short one.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Artifacts, Repo, Stamp}
  alias Ontic.Holds.Hold
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads
  alias Ontic.Threads.{Provenance, Said}
  alias OnticWeb.ThreadComponents
  alias OnticWeb.ThreadLive.{Remote, RemoteArtifacts, Thread}

  @page 30
  @words 80

  @typedoc """
  One turn that has a mark. `n` is its number from 0, and `from` the agent that began it.
  `place` is where its prompt stands in what its `conversation` stores, as `Thread.window_around/3` takes it, and `current?` whether that is
  the conversation the thread goes on in, so not one from before a switch. `switch` is what the
  thread switched to before this turn, and `asked` whether an agent put a question to the owner
  after it. `answer` is what answered it, `earlier` when the thread runs on another model now
  (ontic.web.threads.req.turn_provenance).
  """
  @type mark :: %{
          n: non_neg_integer(),
          session_id: String.t(),
          conversation: String.t(),
          seq: pos_integer() | nil,
          place: pos_integer(),
          current?: boolean(),
          at: DateTime.t() | nil,
          words: String.t(),
          from: String.t() | nil,
          artifacts: [%{key: String.t(), name: String.t()}],
          switch: %{harness: String.t(), label: String.t()} | nil,
          asked: boolean(),
          answer: answer() | nil
        }

  @type answer :: %{
          harness: String.t(),
          model: String.t() | nil,
          words: String.t(),
          confirmed: boolean(),
          earlier: boolean()
        }

  @typedoc "A switch before turn `n`."
  @type switch :: %{
          n: non_neg_integer(),
          harness: String.t(),
          label: String.t(),
          at: DateTime.t() | nil
        }

  @doc """
  Up to `count` marks from number `from` on, how many there are, and every switch of the
  thread. With `from` nil, the newest. `session` is the thread's newest one. `agents` says
  whether the turns of agents count. Without `agents?` they never do, as an older Ontic expects.

  For another machine, `domains` are those its link serves. It hears of no artifact of another
  domain, and of the turns alone that its pages reach (`Remote.earlier/5`). In a thread the owner
  opened to a link, `{:opened, domain}` (`OnticWeb.Peer.Scope.reach/1`), it hears of no artifact
  that a closed project made too.
  """
  @spec page(
          Thread.t(),
          Session.t() | nil,
          integer() | nil,
          pos_integer(),
          :all | [atom()] | {:opened, atom()},
          boolean()
        ) ::
          %{
            total: non_neg_integer(),
            marks: [mark()],
            switches: [switch()],
            agents: boolean()
          }
  def page(thread, session, from \\ nil, count \\ @page, domains \\ :all, agents? \\ true)

  def page(%Thread{} = thread, session, from, count, domains, agents?) do
    every = turns(session)
    turns = reached(every, thread, session, domains)
    agents? = agents? and Enum.count(turns, &(&1.by == :owner)) < 2
    turns = Enum.map(turns, &Map.put(&1, :marked?, marked?(&1, agents?)))
    theirs = Enum.filter(turns, & &1.marked?)
    total = length(theirs)
    from = max(from || total - count, 0)
    shown = theirs |> Enum.with_index(&Map.put(&1, :n, &2)) |> Enum.slice(from, count)

    prompts = prompts(shown)
    artifacts = if shown == [], do: %{}, else: artifacts(rows(thread, domains), turns)
    sessions = sessions(every)
    answers = Provenance.for_thread(every, sessions)
    switches = switches(theirs, turns, sessions, answers)
    last = Map.new(switches, &{&1.n, Map.take(&1, [:harness, :label])})
    answers = answers(shown, answers, thread.runs)
    asked = asked(shown, theirs)

    marks =
      for turn <- shown do
        {words, at, from} = Map.get(prompts, {turn.conversation, turn.place}, {"", nil, nil})

        turn
        |> Map.take([:n, :session_id, :conversation, :seq, :place, :current?])
        |> Map.merge(%{words: words, at: turn.at || at})
        |> Map.put(:from, if(turn.by != :owner, do: from || turn.sender_name || "An agent"))
        |> Map.put(:artifacts, Map.get(artifacts, turn.n, []))
        |> Map.put(:switch, last[turn.n])
        |> Map.put(:asked, turn.n in asked)
        |> Map.put(:answer, answers[turn.n])
      end

    %{total: total, marks: marks, switches: switches, agents: agents?}
  end

  defp marked?(%{by: :owner}, _agents?), do: true
  defp marked?(turn, agents?), do: agents? and Turn.agent?(turn.by, turn.via)

  defp reached([_ | _] = every, thread, session, {:opened, only}),
    do: reached(every, thread, session, only, true)

  defp reached([_ | _] = every, thread, session, [_ | _] = domains) do
    only = with [one] <- Enum.uniq(domains), do: one, else: (_both -> nil)
    reached(every, thread, session, only, false)
  end

  defp reached(every, _thread, _session, _all), do: every

  defp reached(every, thread, session, only, opened?) do
    sessions = Thread.resume_sessions(session)
    {earlier, _all?} = Remote.earlier(thread, sessions, session, only, opened?)
    conversations = [session.id | Enum.map(earlier, &hd/1)]
    Enum.filter(every, &(&1.conversation in conversations))
  end

  @doc """
  A page as the strip takes it, with its times in the reader's words. `path` is the address
  the strip asked from, so an answer that comes after they left is told apart. A page of
  another machine has string keys, and an older one says nothing of switches, questions and
  models.
  """
  @spec told(map(), String.t() | nil) :: map()
  def told(%{"total" => total, "marks" => marks} = page, path) do
    marks =
      for %{"n" => n, "words" => words, "at" => at, "artifacts" => artifacts} = mark <- marks,
          do: %{
            n: n,
            words: words,
            from: if(is_binary(mark["from"]), do: mark["from"]),
            at: time(at),
            artifacts: for(%{"name" => name} <- artifacts, do: %{name: name}),
            switch: switch(mark["switch"]),
            asked: mark["asked"] == true,
            answer: answer(mark["answer"])
          }

    switches =
      with [_ | _] = switches <- page["switches"] do
        for %{"n" => n, "harness" => harness, "label" => label, "at" => at} <- switches,
            do: %{n: n, harness: harness, label: label, at: time(at)}
      end

    told(%{total: total, marks: marks, switches: switches, agents: page["agents"]}, path)
  end

  def told(%{total: total, marks: marks, switches: switches, agents: agents}, path) do
    marks =
      for mark <- marks do
        %{
          n: mark.n,
          words: mark.words,
          from: mark.from,
          ago: Stamp.ago(mark.at),
          stamp: Stamp.stamp(mark.at),
          artifacts: Enum.map(mark.artifacts, & &1.name),
          switch: mark.switch,
          asked: mark.asked,
          answer: mark.answer
        }
      end

    switches =
      for %{at: at} = switch <- switches || [],
          do: switch |> Map.delete(:at) |> Map.put(:stamp, Stamp.stamp(at))

    # Nil is an older Ontic, which knows the owner's turns alone.
    %{path: path, total: total, marks: marks, switches: switches, agents: agents}
  end

  defp answer(%{"harness" => harness, "words" => words} = answer),
    do: %{
      harness: harness,
      model: answer["model"],
      words: words,
      confirmed: answer["confirmed"] == true,
      earlier: answer["earlier"] == true
    }

  defp answer(_none), do: nil

  defp switch(%{"harness" => harness, "label" => label}), do: %{harness: harness, label: label}
  defp switch(_none), do: nil

  defp sessions([]), do: []

  defp sessions(every) do
    ids = every |> Enum.map(& &1.session_id) |> Enum.uniq()

    fields =
      [:id, :kind, :harness, :profile, :model, :effort, :service_tier, :access_program] ++
        [:started_at]

    Repo.all(
      from s in Session, where: s.id in ^ids, order_by: s.started_at, select: map(s, ^fields)
    )
  end

  # Each switch stands at the first turn with a mark after it: in the session that runs
  # otherwise than the one before it, or from the turn on that another model answered.
  defp switches(theirs, turns, sessions, answers) do
    here = MapSet.new(turns, & &1.session_id)

    by_session =
      for run <- Threads.changes(sessions),
          do: {Enum.find_index(theirs, &(&1.session_id == run.id)), run}

    inside =
      for run <- answers |> Enum.filter(&(&1.session_id in here)) |> Provenance.reroutes(),
          do: {Enum.find_index(theirs, &(&1.at && DateTime.compare(&1.at, run.at) != :lt)), run}

    # A switch inside a session comes after the one that began it.
    for {n, run} <- Enum.sort_by(by_session ++ inside, &elem(&1, 0)), n != nil do
      %{
        n: n,
        harness: to_string(run.harness),
        label: ThreadComponents.switch_label(run),
        at: run.at
      }
    end
  end

  # What answered the turns shown, by their numbers.
  defp answers(shown, answers, runs) do
    now = Provenance.current(answers, runs)
    by_turn = Map.new(answers, &{{&1.session_id, &1.seq}, &1})

    for turn <- shown, answer = by_turn[{turn.session_id, turn.seq}], into: %{} do
      {turn.n,
       %{
         harness: to_string(answer.harness),
         model: answer.model && ThreadComponents.model_alone(answer),
         words: ThreadComponents.answer_words(answer),
         confirmed: answer.confirmed?,
         earlier: Provenance.earlier?(answer, now)
       }}
    end
  end

  # The numbers of the turns shown after which an agent asked the owner something, answered or not.
  defp asked([], _theirs), do: []

  defp asked(shown, theirs) do
    ids = shown |> Enum.map(& &1.session_id) |> Enum.uniq()

    holds =
      from h in Hold,
        where: h.session_id in ^ids and h.kind in [:ask, :question, :decision_ask],
        select: h.inserted_at

    for at <- Repo.all(holds),
        n = Enum.find_index(Enum.reverse(theirs), &(&1.at && DateTime.compare(&1.at, at) != :gt)),
        do: length(theirs) - 1 - n
  end

  # Every turn of the thread, the oldest first. Those that store a prompt carry its place in
  # their conversation: a session and the ones it resumed write into one store, and one that
  # took over from another starts its own.
  defp turns(nil), do: []

  defp turns(session) do
    sessions = Thread.resume_sessions(session)
    conversations = conversations(sessions)

    rows =
      Repo.all(
        from t in Turn,
          where: t.session_id in ^Map.keys(conversations),
          order_by: [asc: t.started_at, asc: t.seq],
          select: %{
            session_id: t.session_id,
            seq: t.seq,
            at: t.started_at,
            by: t.by,
            via: t.via,
            sender_name: t.sender_name,
            usage: t.usage,
            ran: t.ran
          }
      )

    {turns, _places} =
      Enum.map_reduce(rows, %{}, fn row, places ->
        conversation = conversations[row.session_id]
        stored = if row.by == :agent, do: 0, else: 1
        places = Map.update(places, conversation, stored, &(&1 + stored))

        at = %{
          conversation: conversation,
          place: places[conversation],
          current?: conversation == session.id
        }

        {Map.merge(row, at), places}
      end)

    if turns == [], do: unrecorded(session), else: turns
  end

  # A conversation that Ontic did not run has no turns on record, so there each prompt counts,
  # as in `Thread.earlier_turns/3`.
  defp unrecorded(session) do
    for place <- 1..Thread.prompt_total(session)//1 do
      %{
        session_id: session.id,
        seq: nil,
        at: nil,
        by: :owner,
        via: nil,
        sender_name: nil,
        conversation: session.id,
        place: place,
        current?: true
      }
    end
  end

  # Each session's conversation, named by the newest session that writes in it.
  defp conversations(sessions) do
    by_id = Map.new(sessions, &{&1.id, &1})

    for session <- sessions, reduce: %{} do
      named ->
        named = Map.put_new(named, session.id, session.id)

        case session do
          %{handoff_from_id: nil, parent_session_id: parent} when is_map_key(by_id, parent) ->
            Map.put_new(named, parent, named[session.id])

          _starts_its_own ->
            named
        end
    end
  end

  # Each turn's prompt as it is stored: its first words, its time and the agent that sent it.
  defp prompts(shown) do
    for {conversation, turns} <- Enum.group_by(shown, & &1.conversation),
        session = Thread.session(conversation),
        {place, prompt} <- Thread.prompts_at(session, Enum.map(turns, & &1.place)),
        into: %{},
        do:
          {{conversation, place},
           {first_words(prompt.text), time(prompt[:at]), Said.sender(prompt.text)}}
  end

  defp first_words(text) when is_binary(text) do
    {_writer, words} = Said.read(text)

    words
    |> String.slice(0, 4 * @words)
    |> String.split()
    |> Enum.join(" ")
    |> String.slice(0, @words)
  end

  defp first_words(_none), do: ""

  defp time("" <> _ = text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(at), do: at

  # An artifact stands at the last turn with a mark before it was made, also when a turn without
  # one made it.
  defp artifacts(rows, turns) do
    {numbers, _last} =
      Enum.map_reduce(turns, -1, fn turn, last ->
        last = if turn.marked?, do: last + 1, else: last
        {{{turn.session_id, turn.seq}, last}, last}
      end)

    numbers = Map.new(numbers)

    for row <- rows,
        n = numbers[made_in(row)],
        reduce: %{} do
      found ->
        artifact = %{key: row.key, name: row.name}
        Map.update(found, n, [artifact], &[artifact | &1])
    end
  end

  defp rows(thread, :all), do: Artifacts.list({:thread, thread.key})
  defp rows(thread, reach), do: RemoteArtifacts.rows(thread, reach)

  defp made_in(%{created_session_id: id, created_turn_seq: seq}) when is_binary(id), do: {id, seq}
  defp made_in(row), do: {row[:session_id], row[:turn_seq]}
end
