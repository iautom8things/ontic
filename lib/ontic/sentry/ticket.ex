defmodule Ontic.Sentry.Ticket do
  @moduledoc """
  Writes, closes and reopens the one ticket of an incident (ontic.sentry.ticket), as its row wishes
  at that moment.

  A line of its own in the description names the Sentry issue. After a try that was cut off, the
  next one finds its ticket by that line. So every create comes after a sync and a look, and a
  board that does not answer gets no ticket however long it takes.

  `Ontic.Jobs.SentryTicket` calls it, one at a time for a ticket. No command runs inside a
  transaction.
  """
  import Ecto.Query

  alias Ontic.{Bw, Repo, Sentry}
  alias Ontic.Sentry.{Ask, Claim, Facts, Incident, Link, Setup}

  @actor {:system, :sentry}
  @silent "Ticket not written yet, the board does not answer."

  @doc "Brings the ticket with `key` to its wish. `:again` says that a board did not answer."
  @spec write(String.t(), DateTime.t()) :: :ok | :again
  def write(key, now) do
    with %Incident{link_id: id} <- Repo.get_by(Incident, ticket_key: key),
         %Link{status: :active} = link <- Repo.get(Link, id),
         {:ok, %Incident{} = row} <- Sentry.write(id, link.home_gen, &begin(&1, key, now)) do
      case synced(link, row) do
        :ok -> bring(link, row, now)
        :lost -> Setup.pause(link.id) && :ok
        :silent -> save(link, row, %{ticket_error: @silent}, :again, now)
      end
    else
      _nothing_to_do -> :ok
    end
  end

  # The time of the first try is saved before the ticket is written, so that a later try can tell
  # its own ticket from an older one.
  defp begin(%Link{status: :active} = link, key, now) do
    row = Repo.get_by(Incident, ticket_key: key, link_id: link.id)

    cond do
      row == nil or row.ticket_gen <= row.ticket_done_gen -> nil
      row.ticket_id || row.ticket_tried_at -> row
      true -> Repo.update!(Ecto.Changeset.change(row, ticket_tried_at: now))
    end
  end

  defp begin(_link, _key, _now), do: nil

  # The claim says that this machine may still write. A board that is silent says nothing of it.
  defp synced(link, row) do
    claim = %{ticket_id: link.claim_ticket_id, home_gen: link.home_gen}

    case Claim.ours(link.claims_board, claim) do
      :ok -> if row.ticket_board == link.claims_board, do: :ok, else: sync(row)
      {:error, why} when why in [:closed, :newer] -> :lost
      {:error, _silent} -> :silent
    end
  end

  defp sync(row) do
    case Bw.sync(@actor, row.ticket_board) do
      {:ok, _said} -> :ok
      {:error, _why} -> :silent
    end
  end

  defp bring(link, row, now) do
    case bring(link, row) do
      # What was just written also has to reach the other machines.
      {:wrote, saved} ->
        if sync(row) == :ok,
          do: save(link, row, Map.put_new(saved, :ticket_error, nil), :done, now),
          else: save(link, row, Map.put(saved, :ticket_error, @silent), :again, now)

      {:as_is, saved} ->
        save(link, row, Map.put_new(saved, :ticket_error, nil), :done, now)

      :silent ->
        save(link, row, %{ticket_error: @silent}, :again, now)
    end
  end

  defp bring(link, %{ticket_id: nil} = row) do
    with {:ok, found} <- named(link, row) do
      case found do
        [] when row.ticket_want == :closed ->
          {:as_is, %{}}

        [] ->
          create(link, row)

        [%{"id" => id} = ticket] ->
          if ours?(ticket, row),
            do: named!(link, %{row | ticket_id: id}, ticket, %{ticket_id: id}),
            else: {:as_is, %{ticket_error: "#{id} names this issue already."}}

        several ->
          ids = Enum.map_join(several, ", ", & &1["id"])
          {:as_is, %{ticket_error: "Several tickets name this issue already: #{ids}."}}
      end
    end
  end

  defp bring(link, row) do
    case Bw.show(@actor, row.ticket_board, row.ticket_id, links: false) do
      {:ok, ticket} ->
        named!(link, row, ticket, %{})

      {:error, why} ->
        if Bw.no_ticket?(why),
          do: {:as_is, %{ticket_error: "#{row.ticket_id} is not on the board any more."}},
          else: :silent
    end
  end

  # bw finds a part of a line, and a longer number holds a shorter one.
  defp named(link, row) do
    marker = Facts.marker(link, row.sentry_issue_id)

    case Bw.list(@actor, row.ticket_board, %{grep: marker, all: true, links: false}) do
      {:ok, tickets} ->
        {:ok, for(t <- tickets, marker in lines(t["description"]), do: t)}

      {:error, _why} ->
        :silent
    end
  end

  defp lines(text), do: (text || "") |> String.split("\n") |> Enum.map(&String.trim/1)

  # bw keeps whole seconds.
  defp ours?(ticket, row) do
    case DateTime.from_iso8601(ticket["created"] || "") do
      {:ok, created, _offset} ->
        not DateTime.before?(created, DateTime.truncate(row.ticket_tried_at, :second))

      _none ->
        false
    end
  end

  defp create(link, row) do
    attrs = %{
      title: "Sentry issue #{row.short_id}",
      description: """
      #{Ask.about(row, link)}#{note(row)}

      Ontic opened this ticket, since the issue has nobody yet. It closes it when the issue was fixed and stayed quiet.

      #{link |> markers(row) |> Enum.join("\n")}
      """
    }

    case Bw.create(@actor, row.ticket_board, attrs, links: false) do
      {:ok, %{"id" => id}} -> {:wrote, %{ticket_id: id}}
      {:error, {:partial_create, %{"id" => id}, _why}} -> {:wrote, %{ticket_id: id}}
      # It may be there all the same. The next try looks.
      {:error, _why} -> :silent
    end
  end

  # Each incident on the ticket has its line there, also one that joined later.
  defp named!(link, row, ticket, saved) do
    text = ticket["description"] || ""

    case markers(link, row) -- lines(text) do
      [] ->
        toward(link, row, ticket, saved)

      missing ->
        text = String.trim_trailing(text) <> "\n\n" <> Enum.join(missing, "\n") <> "\n"

        with {:ok, _ticket} <-
               Bw.update(@actor, row.ticket_board, row.ticket_id, %{description: text},
                 links: false
               ),
             {_as_is, saved} <- toward(link, row, ticket, saved) do
          {:wrote, saved}
        else
          _silent -> :silent
        end
    end
  end

  defp markers(link, row) do
    issues =
      Repo.all(from i in Incident, where: i.same_as_id == ^row.id, select: i.sentry_issue_id)

    for issue <- [row.sentry_issue_id | issues], do: Facts.marker(link, issue)
  end

  defp note(%{answer: %{"note" => "" <> _ = note}}), do: "\n\nThe PM's note: #{note}"
  defp note(_none), do: ""

  defp toward(link, %{ticket_want: :open} = row, %{"status" => "closed"}, saved),
    do: ran(Bw.reopen(@actor, row.ticket_board, row.ticket_id, links: false), link, saved)

  defp toward(link, %{ticket_want: :closed} = row, %{"status" => status} = ticket, saved)
       when status != "closed" do
    case still(link, row) do
      {:ok, []} ->
        close = [reason: "Its Sentry issue is closed in Ontic.", links: false]
        ran(Bw.close(@actor, row.ticket_board, row.ticket_id, close), link, saved)

      {:ok, why} ->
        left(row, ticket, "Left open. " <> Enum.join(why, " "), saved)

      :silent ->
        :silent
    end
  end

  # Also one that was just found. It may never have left this machine.
  defp toward(_link, _row, _ticket, saved),
    do: {if(saved == %{}, do: :as_is, else: :wrote), saved}

  defp ran({:ok, _answer}, _link, saved), do: {:wrote, saved}
  defp ran({:error, _why}, _link, _saved), do: :silent

  defp left(row, ticket, words, saved) do
    said? = Enum.any?(ticket["comments"] || [], &(&1["text"] == words))
    say = [author: "ontic", links: false]

    if said? or match?({:ok, _}, Bw.comment(@actor, row.ticket_board, row.ticket_id, words, say)),
      do: {:wrote, Map.put(saved, :ticket_error, words)},
      else: :silent
  end

  # What speaks against closing a ticket whose issue is closed.
  defp still(link, row) do
    with {:ok, below} <-
           Bw.list(@actor, row.ticket_board, %{parent: row.ticket_id, all: true, links: false}),
         {:ok, reopened?} <- reopened?(row) do
      workers =
        for %{"ticket" => id, "ref" => ref} when id == row.ticket_id <- Facts.workers(link),
            do: "The worker #{ref} is on it."

      open = for %{"id" => id, "status" => status} <- below, status != "closed", do: id

      below =
        if open != [], do: ["Tickets below it are open: #{Enum.join(open, ", ")}."], else: []

      again = if reopened?, do: ["Somebody opened it again after the issue was quiet."], else: []
      {:ok, workers ++ below ++ again}
    else
      {:error, _why} -> :silent
    end
  end

  # Ontic opens it again only when the issue comes back, so later than the quiet time it was a person.
  defp reopened?(%{watch_until: nil}), do: {:ok, false}

  defp reopened?(row) do
    with {:ok, lines} <- Bw.history(@actor, row.ticket_board, row.ticket_id) do
      after_it? = fn at ->
        case NaiveDateTime.from_iso8601(String.replace(at || "", " ", "T") <> ":59") do
          {:ok, at} -> DateTime.after?(DateTime.from_naive!(at, "Etc/UTC"), row.watch_until)
          _other -> false
        end
      end

      {:ok, Enum.any?(lines, &(reopen?(&1["intent"]) and after_it?.(&1["timestamp"])))}
    end
  end

  defp reopen?("reopen " <> _rest), do: true
  defp reopen?(_other), do: false

  # A wish that changed meanwhile is done next, with the ticket that is there now.
  defp save(link, row, changes, how, now) do
    saved =
      Sentry.write(link.id, link.home_gen, fn _link ->
        is = Repo.get_by(Incident, id: row.id, ticket_key: row.ticket_key)

        cond do
          is == nil ->
            :gone

          changes[:ticket_id] && is.ticket_id not in [nil, changes.ticket_id] ->
            update!(is, %{ticket_error: "Ontic also wrote #{changes.ticket_id} for this issue."})
            :gone

          how == :done and is.ticket_gen == row.ticket_gen ->
            update!(is, Map.put(changes, :ticket_done_gen, row.ticket_gen))
            :done

          true ->
            update!(is, changes)
            how
        end
      end)

    case {saved, how} do
      {{:ok, :done}, _how} -> if undone?(row), do: write(row.ticket_key, now), else: :ok
      {{:ok, :again}, _how} -> :again
      _gone_or_not_home -> :ok
    end
  end

  defp undone?(row) do
    Repo.exists?(from i in Incident, where: i.id == ^row.id and i.ticket_gen > i.ticket_done_gen)
  end

  defp update!(row, changes),
    do: Repo.update!(Ecto.Changeset.change(row, Map.put(changes, :revision, row.revision + 1)))
end
