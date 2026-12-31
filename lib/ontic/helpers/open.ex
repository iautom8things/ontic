defmodule Ontic.Helpers.Open do
  @moduledoc """
  When an agent's answer is final (ontic.helpers.final_answer).

  A turn that ended with text is no answer while something the agent started
  for it still runs: its parent would read "I asked another agent". So the
  answer waits until `list/1` is empty and no message waits. Whoever follows
  the agent (`Ontic.Helpers.Watcher`, `Ontic.Flows.StepWatcher`) keeps the
  turn's text with `hold/4` and looks again with `look/2`.

  `list/1` names what is still open, in words an agent reads:

    * a helper, a council, a flow or a worker it started that has not
      answered, or whose answer is on its way;
    * a question of its own that waits for the owner;
    * a subagent its own harness still runs.

  Everything but the last is read from the record, so it holds across a
  restart. A process it left running, such as a dev server, does not count.
  The answer names it (`with_left/2`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Flows.Run
  alias Ontic.Helpers.Away
  alias Ontic.Holds.Hold
  alias Ontic.{Helpers, Repo, Runtime}
  alias Ontic.Runtime.{Inbox, Reaper, Records}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @questions [:ask, :tool, :question, :decision_ask]
  @unsent ~w(available scheduled executing retryable)
  # How long an answer may take from the end of its session to the inbox.
  @on_its_way 60
  @every to_timeout(second: 5)
  @tell_after to_timeout(minute: 30)
  @shown 80

  @type held :: %{
          seq: pos_integer(),
          text: String.t() | nil,
          since: integer(),
          clear?: boolean()
        }

  @doc "What session `id`, or a line of sessions, still waits for. Empty when nothing is open."
  @spec list(String.t() | [String.t()]) :: [String.t()]
  def list(ids), do: recorded(ids) ++ own(List.wrap(ids))

  @doc "`list/1` without the harness's own subagents, for a caller inside the session."
  @spec recorded(String.t() | [String.t()]) :: [String.t()]
  def recorded(ids) do
    ids = List.wrap(ids)

    helpers(ids) ++
      away(ids) ++ councils(ids) ++ flows(ids) ++ workers(ids) ++ unsent(ids) ++ questions(ids)
  end

  defp helpers(ids) do
    from(s in Session,
      where: s.kind == :helper and s.parent_session_id in ^ids and is_nil(s.council_id),
      where: s.status != :ended or s.ended_at > ^ago(@on_its_way),
      # One that the owner stopped sends no answer, or its note is in the inbox at once.
      where: is_nil(s.end_reason) or s.end_reason != :ended_by_owner,
      order_by: [asc: s.inserted_at]
    )
    |> Repo.all()
    |> Enum.filter(&Helpers.owed?/1)
    |> Enum.map(&"#{Helpers.label(&1)} (#{Helpers.thread_url(&1.id)})")
  end

  defp away(ids),
    do: for(row <- Away.open(ids), do: "#{row.label || "a helper"} on #{row.instance}")

  defp councils(ids) do
    Repo.all(
      from s in Session,
        where:
          s.kind == :helper and s.parent_session_id in ^ids and s.council_outcome == :running,
        distinct: true,
        select: {s.council_id, s.council_topic}
    )
    |> Enum.map(fn {_id, topic} -> "the council on #{topic}" end)
  end

  defp flows(ids) do
    Repo.all(
      from r in Run,
        where: r.parent_session_id in ^ids,
        where:
          r.status in ^Run.active_statuses() or
            (r.status in [:completed, :failed] and r.finished_at > ^ago(@on_its_way)),
        order_by: [asc: r.inserted_at]
    )
    |> Enum.reject(
      &(&1.status not in Run.active_statuses() and
          received?(Ontic.Flows.completion_message_id(&1.id)))
    )
    |> Enum.map(&"the flow \"#{&1.title}\"")
  end

  defp workers(ids) do
    from(w in Worker,
      where: w.started_by_session_id in ^ids and is_nil(w.stopped_at),
      where: w.status in [:queued, :starting, :started, :failed],
      order_by: [asc: w.inserted_at]
    )
    |> Repo.all()
    |> Enum.filter(&working?/1)
    |> Enum.map(&"the worker on #{&1.ticket_ref}")
  end

  defp working?(%Worker{status: status}) when status in [:queued, :starting], do: true

  defp working?(%Worker{status: :failed} = worker), do: untold?(worker, worker.updated_at)

  defp working?(%Worker{session_id: id} = worker) when is_binary(id) do
    case Repo.get(Session, id) do
      %Session{status: :idle} ->
        turn = Records.last_turn(id)
        list([id]) != [] or (turn != nil and untold?(worker, turn.ended_at))

      %Session{status: :ended} = session ->
        untold?(worker, session.ended_at)

      %Session{} ->
        true

      nil ->
        false
    end
  end

  defp working?(_worker), do: false

  # It stopped just now, and its notice has not reached the starter.
  defp untold?(%Worker{notify_starter: true, started_by_session_id: starter}, %DateTime{} = at) do
    DateTime.compare(at, ago(@on_its_way)) == :gt and
      not Repo.exists?(
        from r in Inbox.Row,
          where: r.session_id == ^starter and r.via == "workers.notify" and r.inserted_at >= ^at
      )
  end

  defp untold?(_worker, _at), do: false

  # An answer that is written and could not be handed over yet.
  defp unsent(ids) do
    n =
      Repo.one(
        from j in Oban.Job,
          where: j.worker == "Ontic.Jobs.HelperDeliver" and j.state in @unsent,
          where: fragment("?->>'parent_id'", j.args) in ^ids,
          select: count(j.id)
      )

    if n > 0, do: ["an answer that is on its way"], else: []
  end

  defp questions(ids) do
    Repo.all(
      from h in Hold,
        where: h.session_id in ^ids and h.status == :pending and h.kind in ^@questions,
        order_by: [asc: h.n],
        select: h.ref
    )
    |> Enum.map(&"a question for #{Ontic.Identity.display_name()} (#{&1})")
  end

  defp own(ids) do
    for id <- ids,
        %{work: work} <- [Runtime.info(id)],
        item <- work,
        do: "its own subagent #{item.name || item.agent_type || "without a name"}"
  end

  defp received?(message_id),
    do: Repo.exists?(from r in Inbox.Row, where: r.message_id == ^message_id)

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  ## Holding an answer

  @doc """
  Keeps the text of turn `seq` while something is open, and has the calling
  process look again (`:look_again`). `held` is what it kept before, if any.
  """
  @spec hold(held() | nil, pos_integer(), String.t() | nil) :: held()
  def hold(held, seq, text) do
    if is_nil(held), do: again()
    since = if held, do: held.since, else: System.monotonic_time(:millisecond)
    %{seq: seq, text: text, since: since, clear?: false}
  end

  @doc """
  Looks at a held answer again: `{:final, text}` once nothing is open twice
  in a row, so a message between two agents is never missed. A newer turn
  answers instead, and its end is on its way to the caller.
  """
  @spec look(held(), String.t()) :: {:final, String.t() | nil} | {:open, held(), [String.t()]}
  def look(%{seq: seq} = held, id) do
    open = list(id)

    cond do
      open != [] or busy?(id, seq) ->
        again()
        {:open, %{held | clear?: false}, open}

      held.clear? ->
        {:final, held.text}

      true ->
        again()
        {:open, %{held | clear?: true}, []}
    end
  end

  # The inbox is read before the turns: a message leaves it only as its turn starts.
  defp busy?(id, seq) do
    Inbox.waiting(id) != [] or Records.open_turn(id) != nil or
      match?(%{seq: last} when last != seq, Records.last_turn(id))
  end

  defp again, do: Process.send_after(self(), :look_again, config(:every, @every))

  @doc "Whether an answer has waited so long that the parent should read what is open."
  @spec late?(held()) :: boolean()
  def late?(%{since: since}),
    do: System.monotonic_time(:millisecond) - since >= config(:tell_after, @tell_after)

  @doc "Whether something that stopped at `at` has waited that long."
  @spec late_since?(DateTime.t()) :: boolean()
  def late_since?(%DateTime{} = at),
    do: DateTime.diff(DateTime.utc_now(), at, :millisecond) >= config(:tell_after, @tell_after)

  defp config(key, default), do: Keyword.get(Ontic.Env.get(__MODULE__, []), key, default)

  @doc "The message id of the one note that says what a helper still waits for."
  @spec note_id(String.t()) :: String.t()
  def note_id(helper_id), do: "helper-" <> helper_id <> "-open"

  @doc "Tells the parent once what `id` still waits for. Its answer still comes."
  @spec tell(String.t(), String.t() | nil, held(), [String.t()]) :: :ok
  def tell(_id, nil, _held, _open), do: :ok

  def tell(id, parent_id, held, open) do
    if open != [] and late?(held) and not received?(note_id(id)) do
      from = %{session_id: id, via: "helpers.open", message_id: note_id(id)}
      _ = Helpers.deliver_with_retry(parent_id, words(id, held.text, open), from)
    end

    :ok
  end

  # copy: agent
  defp words(id, text, open) do
    said = if text, do: "\n\nIts last words so far:\n\n#{text}", else: ""

    "#{Helpers.label(Repo.get!(Session, id))} is not finished. Still open: #{Enum.join(open, ", ")}. Its answer comes when that is done, so do not ask again." <>
      said <> "\n\nIts thread: " <> Helpers.thread_url(id)
  end

  ## What an agent leaves running

  @doc "The answer, and a line that names what session `id` left running."
  @spec with_left(String.t(), String.t()) :: String.t()
  def with_left(text, id) do
    case left(id) do
      [] -> text
      left -> text <> "\n\nStill running after this answer: " <> Enum.join(left, ", ") <> "."
    end
  end

  defp left(id) do
    case {Repo.get(Session, id), Runtime.info(id)} do
      {%Session{} = row, %{os_pid: pid, background: names}} ->
        found = Reaper.leftovers(id, row.cwd, pid, row.harness)
        Enum.map(found, &command/1) ++ Enum.map(names, &screened(&1, "a background command"))

      _gone ->
        []
    end
  end

  defp command(%{command: command, pid: pid}),
    do: "#{screened(command, "a process")} (pid #{pid})"

  # A command line can hold a token, so an unchecked one stays unnamed.
  defp screened(text, plain),
    do: if(Ontic.Secrets.screen(text) == :clean, do: String.slice(text, 0, @shown), else: plain)
end
