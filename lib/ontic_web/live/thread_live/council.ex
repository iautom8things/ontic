defmodule OnticWeb.ThreadLive.Council do
  @moduledoc """
  The members of a council as its thread's page draws them, and what each answered
  (ontic.web.threads.req.council_card, req.council_reader). `OnticWeb.ThreadLive.RemoteCouncil`
  sends the same to a linked machine.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.Presence
  alias Ontic.Helpers.Away
  alias Ontic.Holds.Hold
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.Thread

  @doc """
  The members of the council `id` that `thread` asked, in seat order. `only` keeps those that a link
  for that domain may see. One query for the seats, and one for the holds of those still running.
  """
  @spec members(Thread.t(), String.t(), atom()) :: [map()]
  def members(thread, id, only \\ nil) do
    seats = Repo.all(Thread.council_seats(thread, id))
    seats = if only, do: Scope.seats(seats, thread, only), else: seats

    held = held_seats(for s <- seats, s.council_outcome == :running, do: s.id)
    here = Enum.map(seats, &member(&1, Map.get(held, &1.id, 0)))
    away = thread |> away(id) |> Enum.filter(&(only in [nil, &1.domain]))

    Enum.sort_by(here ++ Enum.map(away, &away_member(&1, only)), & &1.position)
  end

  defp away(thread, id) do
    asked = from s in Thread.asking(thread), select: s.id

    Repo.all(
      from a in Away, where: a.council_id == ^id and a.parent_session_id in subquery(asked)
    )
  end

  # It runs on another machine and opens there. What it does meanwhile stays there. A link for
  # one domain hears of no third machine, also not in why a seat ended.
  defp away_member(row, only) do
    stopped? = row.why == Ontic.Helpers.why(:ended_by_owner)
    why = if row.council_outcome == :ended, do: away_why(row, stopped?, only)
    label = if only, do: row.label || "Helper", else: Away.name(row)

    %{
      id: row.session_id || row.id,
      position: row.council_position,
      away: true,
      linked: if(!only, do: row.instance),
      opens?: is_nil(only) and row.session_id != nil,
      council_id: row.council_id,
      topic: row.council_topic,
      role: row.council_role,
      label: label,
      harness: String.to_existing_atom(row.harness),
      model: nil,
      effort: nil,
      profile: row.profile,
      domain: row.domain,
      pointer: nil,
      text: row.council_answer_text,
      outcome: row.council_outcome,
      presence: if(row.council_outcome == :running, do: :working, else: :off),
      since: row.inserted_at,
      why: why,
      failure:
        why && !stopped? &&
          %{
            what: "#{label} on the council on #{row.council_topic}",
            error: why,
            at: row.ended_at || row.updated_at,
            records: [{"council", row.council_id}, {"parent", row.parent_session_id}],
            modules: ["Ontic.Helpers", "Ontic.Helpers.Away"]
          }
    }
  end

  defp away_why(_row, true, _only), do: ended_why(:ended_by_owner)
  defp away_why(%{why: "" <> _ = why}, _stopped?, nil), do: upcase_first(why) <> "."
  defp away_why(_row, _stopped?, _only), do: "It ended without an answer."

  defp held_seats([]), do: %{}

  defp held_seats(ids) do
    Map.new(
      Repo.all(
        from h in Hold,
          where: ^Hold.asking(),
          where:
            h.session_id in ^ids and
              h.kind in ^Presence.hold_kinds(),
          group_by: h.session_id,
          select: {h.session_id, count(h.id)}
      )
    )
  end

  defp member(%Session{} = s, held) do
    why = seat_why(s)

    %{
      id: s.id,
      position: s.council_position,
      council_id: s.council_id,
      topic: s.council_topic,
      role: s.council_role,
      label: Ontic.Helpers.label(s),
      harness: s.harness,
      model: s.model,
      effort: s.effort && Atom.to_string(s.effort),
      profile: s.profile,
      domain: s.domain,
      pointer: s.pointer,
      outcome: s.council_outcome,
      presence: Presence.of(s, held),
      since: s.started_at || s.inserted_at,
      why: why,
      failure: seat_failure(s, why)
    }
  end

  defp seat_why(%Session{council_outcome: :ended, end_reason: reason}),
    do: ended_why(reason || :no_text)

  defp seat_why(_seat), do: nil

  # Why a seat never answered, in one plain sentence. A reason that reads
  # as an event takes "before it answered"; one that already says it ended
  # with nothing stands alone.
  @before_answer [:host_restarted, :crashed, :quota, :login_expired, :hung] ++
                   [:harness_switched, :idle, :cancelled]

  defp ended_why(:ended_by_owner),
    do: "You stopped it before it answered."

  defp ended_why(reason) when reason in @before_answer,
    do: upcase_first(Ontic.Helpers.why(reason)) <> " before it answered."

  defp ended_why(reason), do: upcase_first(Ontic.Helpers.why(reason)) <> "."

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(text), do: text

  # A seat that ended without an answer failed, unless the owner ended it.
  defp seat_failure(%Session{end_reason: :ended_by_owner}, _why), do: nil

  defp seat_failure(_seat, nil), do: nil

  defp seat_failure(%Session{} = s, why) do
    %{
      what: "#{Ontic.Helpers.label(s)} on the council on #{s.council_topic}",
      error: why,
      at: s.ended_at || s.updated_at,
      records: [{"session", s.id}, {"council", s.council_id}, {"parent", s.parent_session_id}],
      modules: ["Ontic.Helpers", "Ontic.Helpers.Watcher"]
    }
  end

  @doc "The last message with text of a `members/3` member, as its harness stored it, or nil."
  @spec answer(map()) :: {:ok, String.t() | nil} | {:error, term()}
  def answer(%{away: true, text: text}), do: {:ok, text}

  def answer(%{harness: harness, pointer: pointer}) when is_map(pointer) do
    with {:ok, messages} <- Ontic.Harness.module(harness).history(pointer) do
      {:ok,
       messages
       |> Enum.reverse()
       |> Enum.find_value(fn
         %{role: :assistant, stopped: true} ->
           nil

         %{role: :assistant, text: text} when is_binary(text) ->
           if String.trim(text) != "", do: String.trim(text)

         _other ->
           nil
       end)}
    end
  end

  def answer(_member), do: {:ok, nil}
end
