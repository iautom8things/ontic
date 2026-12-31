defmodule Ontic.Jobs.SentryAsk do
  @moduledoc """
  Sends a saved question about Sentry issues to whoever leads the project (ontic.sentry.sent), its
  one reminder, and a line when a turn read it and ended without the answer.

  The job is saved with the question. Each message has a fixed id, so a second try wakes nobody
  twice, and right before it goes out the question is read again.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 10,
    unique: [period: :infinity, keys: [:ask_id, :what], states: :all]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Jobs.SentryClock
  alias Ontic.{Instances, Repo, Watches}
  alias Ontic.Sentry.{Ask, Assignment, Link, Question}
  alias Ontic.Sessions.Turn
  alias Ontic.Watches.Deliver

  @backoffs [10, 30, 60, 120, 240, 360, 480, 600, 900]
  @turn_seconds 60

  @doc "Sends the question `id`, or with `:again` its reminder, once the transaction holds."
  @spec send!(String.t(), :ask | :again) :: :ok
  def send!(id, what) do
    Oban.insert!(new(%{ask_id: id, what: what}))
    :ok
  end

  @doc "Notes that session `session_id` reads the message `message_id` in the turn that begins."
  @spec read_in(String.t(), String.t()) :: :ok
  def read_in("triage-" <> <<id::binary-size(36)>>, session_id) do
    turn =
      from t in Turn,
        where: t.session_id == ^session_id and is_nil(t.ended_at),
        limit: 1,
        select: t.id

    if turn_id = Repo.one(turn) do
      %{ask_id: id, what: :hint, turn_id: turn_id}
      |> new(schedule_in: @turn_seconds)
      |> Oban.insert!()
    end

    :ok
  end

  def read_in(_reminder_or_line, _session_id), do: :ok

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Enum.at(@backoffs, max(attempt - 1, 0), 900)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"ask_id" => id, "what" => what} = args}) do
    with true <- Watches.ready?() || {:snooze, 5},
         {:ok, link, question} <- standing(id),
         :ok <- due(what, question, args) do
      hand(what, link, question)
    else
      {:snooze, _seconds} = wait -> wait
      _over -> :ok
    end
  end

  # Used, taken back, or of a project that somebody else leads by now.
  defp standing(id) do
    here = Instances.name()

    with %Question{void_at: nil, consumed_at: nil} = question <- Repo.get(Question, id),
         %Link{status: :active, home_machine: ^here} = link <- Repo.get(Link, question.link_id),
         true <- link.home_gen == question.home_gen do
      if Assignment.now(link).assign == question.assign,
        do: {:ok, link, question},
        else: SentryClock.now!(link)
    end
  end

  defp due("ask", _question, _args), do: :ok
  defp due(_reminder, %{reminded_at: %DateTime{}}, _args), do: :over
  defp due("again", _question, _args), do: :ok

  defp due("hint", _question, %{"turn_id" => turn_id}) do
    case Repo.get(Turn, turn_id) do
      %Turn{ended_at: nil} -> {:snooze, @turn_seconds}
      _ended -> :ok
    end
  end

  defp hand(what, link, question) do
    from = %{via: "triage", project: link.sentry_project_slug, watch_domain: :work}

    again = fn _session_id, _pid ->
      if match?({:ok, _link, _question}, standing(question.id)), do: :ok, else: {:error, :over}
    end

    target = Assignment.target(question.to_ref)
    {id, text} = message(what, link, question)

    with :ok <- Deliver.to_target(target, Ontic.Tools.wire_text(text), from, id, again) do
      field = if what == "ask", do: :sent_at, else: :reminded_at
      same = from q in Question, where: q.id == ^question.id
      Repo.update_all(same, set: [{field, DateTime.utc_now()}])
      :ok
    end
  end

  defp message("ask", link, question), do: {"triage-" <> question.id, Ask.text(link, question)}

  defp message("again", link, question),
    do: {"triage-#{question.id}-again", Ask.again(link, question)}

  defp message("hint", _link, question), do: {"triage-#{question.id}-hint", Ask.hint(question)}
end
