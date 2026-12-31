defmodule Ontic.Sentry.Clock do
  @moduledoc """
  What a watch does when a time of it has come (ontic.sentry.clock): a question goes out, a
  reminder follows, and at last a ticket stands in for the answer. It asks Sentry nothing.

  In shadow it writes the same rows, and marks each question as one that never went out. So the
  days of shadow show how many there would be.

  `Ontic.Jobs.SentryClock` calls it. The facts are looked up between two transactions, and the rows
  are read again in the second.
  """
  import Ecto.Query

  alias Ontic.Events.Sentry.Places
  alias Ontic.Jobs.SentryAsk
  alias Ontic.{Repo, Sentry}
  alias Ontic.Sentry.{Ask, Assignment, Days, Effects, Facts, Incident, Link, Question}

  @late_minutes 30
  @urgent_minutes 10
  # On the first day after the shadow, so that nobody finds forty issues in the morning.
  @first_day 5
  @day 24 * 60 * 60
  @shadow "shadow"
  @lead_changed "lead_changed"
  @most_anew 2

  @doc "Does what is due for the link at `at`. A machine that is not its Home does nothing."
  @spec run(String.t(), pos_integer(), DateTime.t()) :: :ok
  def run(link_id, home_gen, at) do
    with {:ok, {link, [_ | _] = kinds}} <- Sentry.write(link_id, home_gen, &pass!(&1, at)) do
      facts = Facts.get(link, at)
      Sentry.write(link_id, home_gen, fn link -> for k <- kinds, do: ask!(link, k, facts, at) end)
    end

    :ok
  end

  # The times that passed. Then which questions may go out now.
  defp pass!(link, at) do
    if link.status == :active, do: ask_the_new_lead!(link, at)

    rows = Repo.all(from i in timed(link), where: i.due_at <= ^at)
    late? = Enum.any?(rows, &(DateTime.diff(at, &1.due_at, :minute) > @late_minutes))
    input = {if(late?, do: :overslept, else: :due), %{at: at, by: by(link)}}
    for row <- rows, do: Effects.put!(link, row.id, Sentry.move!(link, row, input), at)

    kinds =
      for kind <- [:urgent, :normal],
          Repo.exists?(from i in fresh(link, kind), where: i.due_at <= ^at),
          not later?(gate(link, kind), at),
          do: kind

    {link, kinds}
  end

  # A question to somebody who leads the project no more is taken back, and its incidents are asked
  # about again, at most twice in an episode.
  defp ask_the_new_lead!(link, at) do
    now = Assignment.now(link).assign

    open =
      from q in Question,
        where: q.link_id == ^link.id and is_nil(q.void_at) and is_nil(q.consumed_at)

    for question <- Repo.all(open), question.assign != now do
      Repo.update!(Ecto.Changeset.change(question, void_at: at, void_reason: @lead_changed))
      asked = from i in Incident, where: i.ask_id == ^question.id and i.state == :asked

      for row <- Repo.all(asked), taken_back(link, row) <= @most_anew do
        Effects.put!(link, row.id, Sentry.move!(link, row, {:asks_anew, %{at: at}}), at)
      end
    end
  end

  defp taken_back(link, row) do
    questions =
      from q in Question,
        where: q.link_id == ^link.id and q.void_reason == @lead_changed,
        select: %{at: q.inserted_at, incidents: q.incidents}

    began = with %{"closed_at" => "" <> _ = at} <- List.last(row.history), do: Places.time(at)

    Enum.count(Repo.all(questions), fn question ->
      Enum.any?(question.incidents, &(&1["id"] == row.id)) and
        (began == nil or DateTime.after?(question.at, began))
    end)
  end

  defp by(%Link{status: :shadow}), do: @shadow
  defp by(_link), do: nil

  # Those that wait for an answer or a fix. A fix with a pull request is followed by its merge.
  defp timed(link) do
    from i in Incident,
      where: i.link_id == ^link.id,
      where: i.state == :asked or (i.state == :being_fixed and is_nil(i.pr_number))
  end

  defp fresh(link, kind) do
    from i in Incident,
      where: i.link_id == ^link.id and i.state == :new and i.urgent == ^(kind == :urgent)
  end

  # The time before which no question of this kind goes out, or nil.
  defp gate(link, :urgent), do: link.urgent_ask_at

  defp gate(link, :normal) do
    Enum.max([link.next_ask_at, first_day(link)], fn a, b ->
      b == nil or (a != nil and not DateTime.before?(a, b))
    end)
  end

  defp first_day(%Link{active_at: nil}), do: nil

  defp first_day(link) do
    sent =
      Repo.all(
        from q in Question,
          where: q.link_id == ^link.id and is_nil(q.void_at) and q.inserted_at >= ^link.active_at,
          select: q.about
      )

    if Enum.count(sent, &(&1["urgent"] != true)) >= @first_day,
      do: DateTime.add(link.active_at, @day)
  end

  defp later?(nil, _at), do: false
  defp later?(time, at), do: DateTime.after?(time, at)

  defp ask!(link, kind, facts, at) do
    rows = Repo.all(from i in fresh(link, kind), where: i.due_at <= ^at) |> Ask.order()
    found = for row <- rows, do: {row, Facts.match(facts, row)}
    {busy, open} = Enum.split_with(found, fn {_row, match} -> match.workers != [] end)

    busy =
      for {row, %{workers: [%{"ref" => ref} | _]}} <- busy do
        Sentry.move!(link, row, {:worker_found, %{at: at, worker_ref: ref}})
        %{"n" => row.n, "short_id" => row.short_id, "worker" => ref}
      end

    case Enum.split(open, Ask.most()) do
      {[], _none} ->
        :ok

      {now, rest} ->
        question!(link, kind, now, %{"busy" => busy, "more" => length(rest)}, facts, at)
    end
  end

  defp question!(link, kind, found, about, facts, at) do
    settings = Sentry.settings(link)
    id = Ecto.UUID.generate()
    urgent? = kind == :urgent

    remind =
      DateTime.add(at, if(urgent?, do: settings.urgent_hours, else: settings.answer_hours), :hour)

    ticket =
      DateTime.add(
        remind,
        if(urgent?, do: settings.urgent_hours, else: settings.ticket_hours),
        :hour
      )

    who = Assignment.now(link)

    about =
      Map.merge(about, %{
        "nobody" => who.nobody,
        "urgent" => urgent?,
        "missing" => facts["missing"] || [],
        "release" => facts["release"],
        "away_since" => link.away_since && DateTime.to_iso8601(link.away_since)
      })

    # A question of the shadow is void from the start, so nobody can answer it.
    void = if link.status == :shadow, do: %{void_at: at, void_reason: @shadow}, else: %{}

    Repo.insert!(
      struct!(
        %Question{
          id: id,
          link_id: link.id,
          code: code(link, id),
          home_machine: link.home_machine,
          home_gen: link.home_gen,
          to_ref: who.to_ref,
          assign: who.assign,
          incidents: for({row, match} <- found, do: Ask.entry(row, match)),
          about: about,
          inserted_at: at,
          remind_at: remind,
          ticket_at: ticket
        },
        void
      )
    )

    if link.status == :active and who.nobody == nil, do: SentryAsk.send!(id, :ask)
    asked = {:asked, %{at: at, ask_id: id, by: by(link)}}
    for {row, _match} <- found, do: Effects.put!(link, row.id, Sentry.move!(link, row, asked), at)

    next =
      if urgent?,
        do: [urgent_ask_at: DateTime.add(at, @urgent_minutes, :minute)],
        else: [next_ask_at: DateTime.add(at, settings.ask_every_minutes, :minute)]

    Repo.update_all(from(l in Link, where: l.id == ^link.id), set: [away_since: nil] ++ next)
    Sentry.count!(link, &Days.add(&1, at, %{"questions" => 1}))
  end

  @doc "The code of question `id`: short enough to say, and once in its link."
  @spec code(Link.t(), String.t()) :: String.t()
  def code(link, id) do
    hex = String.replace(id, "-", "")

    Enum.find_value(4..32, fn n ->
      code = "q-" <> String.slice(hex, 0, n)
      same = from q in Question, where: q.link_id == ^link.id and q.code == ^code
      if not Repo.exists?(same), do: code
    end)
  end

  @doc "The next time at which something is due for the link, or nil."
  @spec next(Link.t()) :: DateTime.t() | nil
  def next(%Link{id: id}) do
    # Its times may have moved since the caller read it.
    link = Repo.get!(Link, id)

    asks =
      for kind <- [:urgent, :normal], due = soonest(fresh(link, kind)) do
        [due | List.wrap(gate(link, kind))] |> Enum.max(DateTime)
      end

    [soonest(timed(link)) | asks] |> Enum.reject(&is_nil/1) |> Enum.min(DateTime, fn -> nil end)
  end

  defp soonest(rows), do: Repo.one(from i in rows, select: min(i.due_at))
end
