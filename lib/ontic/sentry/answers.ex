defmodule Ontic.Sentry.Answers do
  @moduledoc """
  Takes the answer to a question about Sentry issues (ontic.sentry.answered), from the
  conversation it went to or from the owner.

  A question is used once. What an answer leaves out, or gets wrong, stands in a new question with
  the same deadlines. The same answer again gets the same reply and does nothing.

  Incidents with one cause share the ticket of one of them, its owner. Entries that are joined
  that way are written together or not at all.
  """
  import Ecto.Query

  alias Ontic.{Bw, Repo, Sentry}
  alias Ontic.Jobs.SentryClock
  alias Ontic.Projects.Project

  alias Ontic.Sentry.{
    Answer,
    Assignment,
    Clock,
    Effects,
    Facts,
    Incident,
    Link,
    Question
  }

  alias Ontic.Sessions.Session

  @actor {:system, :sentry}
  @shares [:have_it, :start_agent]

  @type by :: {:pm, Session.t()} | {:owner, Link.t()}
  @type outcome :: %{String.t() => [String.t()] | String.t() | nil}

  @doc """
  Takes `answers`, a list of maps as `Ontic.Sentry.Answer` reads them, to the question `code`.
  The outcome has a line for each incident and the code of the question for the rest.
  """
  @spec take(by(), String.t(), [map()], DateTime.t()) :: {:ok, outcome()} | {:error, String.t()}
  def take(by, code, answers, at \\ DateTime.utc_now()) do
    with {:ok, link, question} <- find(by, code),
         {:ok, entries} <- Answer.read(answers) do
      # The board is asked first, since no command runs in a transaction.
      tickets = tickets(link, entries)
      call = %{by: by, answers: answers, entries: entries, tickets: tickets, at: at}

      case Sentry.write(link.id, link.home_gen, &take!(&1, question.id, call)) do
        {:ok, answer} -> answer
        {:error, :not_home} -> {:error, "This watch does not run on this machine any more."}
      end
    end
  end

  defp find({:owner, link}, code), do: find([link], code)
  defp find({:pm, session}, code), do: session |> Assignment.links() |> find(code)

  defp find(links, code) when is_list(links) do
    ids = Enum.map(links, & &1.id)

    newest =
      from q in Question,
        where: q.link_id in ^ids and q.code == ^code,
        order_by: [desc: q.inserted_at],
        limit: 1

    case Repo.one(newest) do
      nil -> {:error, "There is no question #{inspect(code)} for a project that you lead."}
      question -> {:ok, Enum.find(links, &(&1.id == question.link_id)), question}
    end
  end

  # What the board says of each ticket that an answer names.
  defp tickets(link, entries) do
    ids = for %{ticket: "" <> _ = id} <- entries, uniq: true, do: id
    Map.new(ids, &{&1, ticket(link, &1)})
  end

  defp ticket(link, id) do
    case Bw.show(@actor, link.board, id, links: false) do
      {:ok, ticket} ->
        if of_another?(link, ticket["description"] || ""),
          do: {:error, "#{id} belongs to another watch."},
          else: :ok

      {:error, why} ->
        if Bw.no_ticket?(why),
          do: {:error, "#{id} is not on this project's board."},
          else: {:error, "the board does not answer, so #{id} can't be checked. Try again."}
    end
  end

  # Any line of Ontic in it that names no issue of this watch.
  defp of_another?(link, text) do
    ours =
      for issue <-
            Repo.all(from i in Incident, where: i.link_id == ^link.id, select: i.sentry_issue_id),
          do: Facts.marker(link, issue)

    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.any?(&(String.starts_with?(&1, "ontic-sentry-") and &1 not in ours))
  end

  defp take!(link, id, call) do
    question = Repo.get!(Question, id)

    cond do
      question.consumed_at != nil ->
        again(question, call)

      question.void_at != nil ->
        {:error, taken_back(question)}

      question.home_gen != link.home_gen ->
        {:error, "This question is from an earlier watch. Nothing was noted."}

      not theirs?(call.by, link, question) ->
        # The clock takes it back, and asks the present lead.
        SentryClock.now!(link)
        {:error, taken_back(%{question | void_reason: "lead_changed"})}

      true ->
        note!(link, question, call)
    end
  end

  defp again(%{answer: %{"answers" => same}, outcome: outcome}, %{answers: same}),
    do: {:ok, outcome}

  defp again(%{outcome: outcome}, _call),
    do: {:ok, Map.update!(outcome, "lines", &["This question was answered already." | &1])}

  defp taken_back(%{void_reason: "lead_changed"}),
    do: "The lead of this project changed after this question. The PM gets a new one."

  defp taken_back(_shadow), do: "This question was never sent, so it takes no answer."

  # Between question and answer nobody else may have led the project, also not for a moment.
  # Only its present lead finds a watch (`Assignment.links/1`).
  defp theirs?({:owner, _link}, _watch, _question), do: true

  defp theirs?({:pm, _session}, link, question) do
    now = Assignment.now(link)
    now.nobody == nil and now.assign == question.assign and now.to_ref == question.to_ref
  end

  defp note!(link, question, call) do
    asked =
      Repo.all(
        from i in Incident,
          where: i.link_id == ^link.id and i.ask_id == ^question.id and i.state == :asked,
          order_by: i.n
      )

    judged = judge(link, question, asked, call)
    good = for {entry, {:ok, how}} <- judged, do: {entry, how}

    if good == [] do
      {:error, Enum.join(for({entry, {:error, why}} <- judged, do: line(entry, why)), " ")}
    else
      # An owner has its ticket before another incident joins it.
      for {entry, how} <- Enum.sort_by(good, fn {_entry, how} -> how.owner != nil end),
          do: write!(link, question, entry, how, call)

      for owner <- owners(good), do: Effects.name!(link, owner)

      noted = for {entry, _how} <- good, do: entry.incident
      left = Enum.reject(asked, &(&1.short_id in noted))
      next = if left != [], do: ask_the_rest!(link, question, left)

      outcome = %{
        "lines" =>
          for {entry, result} <- judged do
            case result do
              {:ok, how} -> line(entry, said(entry, how))
              {:error, why} -> line(entry, why)
            end
          end,
        "left" => Enum.map(left, & &1.short_id),
        "next" => next
      }

      Repo.update!(
        Ecto.Changeset.change(question,
          consumed_at: call.at,
          answer: %{"by" => who(call.by), "answers" => call.answers},
          outcome: outcome
        )
      )

      SentryClock.set!(link)
      {:ok, outcome}
    end
  end

  defp who({:owner, _link}), do: "owner"
  defp who({:pm, session}), do: "session:" <> session.id

  defp owners(good) do
    for {entry, how} <- good, entry.answer in @shares, uniq: true, do: (how.owner || how.row).id
  end

  ## Judge

  # Each entry with what it does, or with why not.
  defp judge(link, question, asked, call) do
    asked = Map.new(asked, &{&1.short_id, &1})
    named = Enum.frequencies_by(call.entries, & &1.incident)
    in_question = for one <- question.incidents, do: one["short_id"]

    first =
      for entry <- call.entries do
        row = asked[entry.incident]

        cond do
          entry[:error] -> {entry, {:error, entry.error}}
          named[entry.incident] > 1 -> {entry, {:error, "it stands here twice."}}
          entry.incident not in in_question -> {entry, {:error, "it is not in this question."}}
          row == nil -> {entry, {:error, "it changed meanwhile and needs no answer now."}}
          true -> {entry, place(link, entry, row, call)}
        end
      end

    first |> owned(link, asked) |> whole()
  end

  # What one entry says for itself. `owner` is the incident whose ticket it shares, by its row or
  # by the short id it named.
  defp place(link, %{answer: :have_it, ticket: "" <> _ = id}, row, call) do
    case {call.tickets[id], row.ticket_id} do
      {{:error, why}, _own} ->
        {:error, why}

      {:ok, own} when own not in [nil, id] ->
        {:error, "it has the ticket #{own} already."}

      {:ok, _own} ->
        first = Enum.find(call.entries, &(&1[:ticket] == id)).incident

        case Repo.get_by(Incident, ticket_board: link.board, ticket_id: id) do
          %Incident{link_id: other} when other != link.id ->
            {:error, "#{id} belongs to another watch."}

          %Incident{} = owner when owner.id != row.id ->
            {:ok, %{row: row, owner: owner}}

          nil when first != row.short_id ->
            {:ok, %{row: row, owner: first}}

          _own_or_free ->
            {:ok, %{row: row, owner: nil}}
        end
    end
  end

  defp place(link, %{answer: :have_it, pr: number}, row, _call) when number != nil do
    case Repo.get!(Project, link.project_id).repo_key do
      nil -> {:error, "this project has no repository, so pull request #{number} says nothing."}
      key -> {:ok, %{row: row, owner: nil, repo: key}}
    end
  end

  defp place(link, %{answer: :later, next_release: true}, row, _call) do
    case Facts.ran(link.place) do
      %{"version" => version} -> {:ok, %{row: row, owner: nil, release: version}}
      nil -> {:error, "Sentry names no release of this project. Say hours."}
    end
  end

  defp place(_link, _entry, row, _call), do: {:ok, %{row: row, owner: nil}}

  # `same_as` names an incident of this question or one that has a ticket.
  defp owned(judged, link, asked) do
    judged =
      for {entry, result} <- judged do
        case {result, entry[:same_as]} do
          {{:ok, how}, "" <> _ = name} -> {entry, {:ok, %{how | owner: name}}}
          _own -> {entry, result}
        end
      end

    by_name = Map.new(judged, fn {entry, result} -> {entry.incident, {entry, result}} end)

    for {entry, result} <- judged do
      with {:ok, %{owner: owner} = how} when owner != nil <- result,
           {:ok, owner} <- owner(owner, link, asked, by_name),
           :ok <- joins(how.row, owner) do
        {entry, {:ok, %{how | owner: owner}}}
      else
        {:ok, _own} = own -> {entry, own}
        {:error, why} -> {entry, {:error, why}}
      end
    end
  end

  defp owner(%Incident{} = row, _link, _asked, by_name), do: may_own(row, by_name[row.short_id])

  defp owner(name, link, asked, by_name) do
    row = asked[name] || Repo.get_by(Incident, link_id: link.id, short_id: name)
    if row, do: may_own(row, by_name[name]), else: {:error, "there is no #{name} here."}
  end

  defp may_own(row, entry) do
    cond do
      row.same_as_id != nil or match?({_entry, {:ok, %{owner: owner}}} when owner != nil, entry) ->
        {:error, "#{row.short_id} shares the ticket of another one. Name that one."}

      match?({_entry, {:error, _why}}, entry) ->
        {:error, "#{row.short_id} was not noted."}

      row.ticket_id != nil or row.ticket_want == :open ->
        {:ok, row}

      match?({%{answer: answer}, _result} when answer in @shares, entry) ->
        {:ok, row}

      true ->
        {:error, "#{row.short_id} has no ticket and gets none with this answer."}
    end
  end

  defp joins(row, owner) do
    cond do
      row.id == owner.id -> {:error, "it can't share a ticket with itself."}
      row.same_as_id == owner.id -> :ok
      row.ticket_id != nil -> {:error, "it has the ticket #{row.ticket_id} already."}
      row.ticket_want == :open -> {:error, "Ontic writes a ticket for it already."}
      members?(row) -> {:error, "others share its ticket."}
      true -> :ok
    end
  end

  defp members?(row), do: Repo.exists?(from i in Incident, where: i.same_as_id == ^row.id)

  # One entry that can't be written keeps back all that it is joined with.
  defp whole(judged) do
    groups =
      Enum.reduce(judged, %{}, fn {entry, result}, groups ->
        names = [entry.incident | joined(entry, result)]
        found = for name <- names, group = groups[name], do: group
        group = Enum.reduce(found, MapSet.new(names), &MapSet.union/2)
        Enum.reduce(group, groups, &Map.put(&2, &1, group))
      end)

    bad = for {entry, {:error, _why}} <- judged, into: MapSet.new(), do: entry.incident

    for {entry, result} <- judged do
      wrong = groups[entry.incident] |> MapSet.intersection(bad) |> Enum.sort() |> List.first()

      if match?({:ok, _how}, result) and wrong,
        do: {entry, {:error, "it goes together with #{wrong}, which was not noted."}},
        else: {entry, result}
    end
  end

  defp joined(_entry, {:ok, %{owner: %Incident{short_id: name}}}), do: [name]
  defp joined(entry, _result), do: List.wrap(entry[:same_as])

  ## Write

  defp write!(link, question, entry, how, call) do
    owner = how.owner && how.owner.id

    input =
      entry
      |> Map.take([:answer, :note, :deployed, :hours, :days, :most_per_hour])
      |> Map.merge(%{at: call.at, by: who(call.by)})
      |> Map.merge(named(link, entry, how, owner))
      |> put(:release, how[:release])
      |> put(:start_id, entry.answer == :start_agent && start_id(question, owner || how.row.id))

    row = Repo.get!(Incident, how.row.id)
    effects = Sentry.move!(link, row, {:answer, input})
    Effects.put!(link, row.id, effects, call.at)
    if entry.answer == :noise, do: quiet!(link, row, input)
  end

  defp put(input, _key, none) when none in [nil, false], do: input
  defp put(input, key, value), do: Map.put(input, key, value)

  # Who shares a ticket has none of its own.
  defp named(_link, entry, how, "" <> _ = owner),
    do: Map.merge(pull(entry, how), %{same_as_id: owner})

  defp named(link, %{ticket: "" <> _ = id} = entry, how, nil),
    do: Map.merge(pull(entry, how), %{ticket_board: link.board, ticket_id: id})

  defp named(_link, entry, how, nil), do: pull(entry, how)

  defp pull(%{pr: number}, %{repo: repo}), do: %{pr_repo: repo, pr_number: number}
  defp pull(_entry, _how), do: %{}

  # The same worker for the same answer, also when it is started twice.
  defp start_id(question, owner_id) do
    hex = Base.encode16(:crypto.hash(:sha, question.id <> owner_id), case: :lower)

    [a, b, c, d, e] =
      for {from, n} <- [{0, 8}, {8, 4}, {13, 3}, {17, 3}, {20, 12}],
          do: String.slice(hex, from, n)

    "#{a}-#{b}-5#{c}-8#{d}-#{e}"
  end

  defp quiet!(link, row, input) do
    link = Repo.get!(Link, link.id)
    kept = Enum.reject(link.noise, &(&1["issue"] == row.sentry_issue_id))

    one = %{
      "issue" => row.sentry_issue_id,
      "by" => input.by,
      "at" => DateTime.to_iso8601(input.at)
    }

    Repo.update!(Ecto.Changeset.change(link, noise: kept ++ [one]))
  end

  # The same deadlines, and no new message before the reminder.
  defp ask_the_rest!(link, question, rows) do
    id = Ecto.UUID.generate()
    ids = Enum.map(rows, & &1.id)
    code = Clock.code(link, id)

    question
    |> Map.take(~w(link_id home_machine home_gen to_ref assign remind_at ticket_at sent_at
                   reminded_at inserted_at)a)
    |> Map.merge(%{
      id: id,
      code: code,
      incidents: Enum.filter(question.incidents, &(&1["id"] in ids)),
      about: Map.merge(question.about, %{"more" => 0, "busy" => []})
    })
    |> then(&struct!(Question, &1))
    |> Repo.insert!()

    Repo.update_all(from(i in Incident, where: i.id in ^ids),
      set: [ask_id: id],
      inc: [revision: 1]
    )

    code
  end

  ## Say

  defp line(entry, words), do: "#{entry.incident || "An entry"}: #{words}"

  defp said(%{answer: :noise} = entry, _how),
    do: "noise for #{entry.days} days, up to #{entry.most_per_hour} events an hour."

  defp said(%{answer: :later, next_release: true}, _how),
    do: "asked again after the next release."

  defp said(%{answer: :later, hours: 1}, _how), do: "asked again in 1 hour."
  defp said(%{answer: :later, hours: hours}, _how), do: "asked again in #{hours} hours."

  defp said(entry, how) do
    shared = how.owner && "it shares the ticket of #{how.owner.short_id}."

    case entry do
      %{answer: :start_agent} ->
        "#{shared || "Ontic files a ticket."} A worker starts once the ticket is on the board."

      %{ticket: "" <> _ = id} ->
        shared || "ticket #{id} noted."

      %{pr: number} when number != nil ->
        "pull request #{number} noted. #{shared || ticket_line(how.row)}"

      _have_it ->
        "noted. #{shared || ticket_line(how.row)}"
    end <> if(entry[:deployed], do: " Ontic watches now whether it stays quiet.", else: "")
  end

  defp ticket_line(%{ticket_id: "" <> _ = id}), do: "Its ticket is #{id}."
  defp ticket_line(_row), do: "Ontic files a ticket for it now."
end
