defmodule Ontic.Workers.Signs do
  @moduledoc """
  What a live worker shows of itself, for `workers.status`: since when it runs, how long
  nothing came from it, the call it is in, what it runs in the background and its last words
  (ontic.workers.status_from_records).

  These are facts. Whether a worker is stuck is for the reader to say. The words and the call
  come from the session's memory, so after a restart of Ontic they are there from its next
  event on.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Runtime, Secrets}
  alias Ontic.Sessions.{Session, Turn}

  # Screened whole and then cut, so no secret loses the part it is known by.
  @screened 2_000
  @shown 200

  @doc "The signs of `session` at `now`. With `work_only?` a personal session keeps its output."
  @spec of(Session.t() | nil, DateTime.t(), boolean()) :: map()
  def of(%Session{status: status} = session, now, work_only?) when status != :ended do
    case Runtime.info(session.id) do
      %{recent_events: events} = info ->
        %{
          started_at: session.started_at,
          silent_minutes: silent(List.last(events), session, now)
        }
        |> Map.merge(
          if work_only? and session.domain == :personal, do: %{}, else: output(info, now)
        )
        |> Map.reject(fn {_key, value} -> value in [nil, []] end)

      {:error, _not_live} ->
        %{started_at: session.started_at}
    end
  end

  def of(_ended, _now, _work_only?), do: %{}

  defp output(info, now) do
    %{
      in_call: call(info.recent_calls, now),
      background: info.background,
      last_words: words(info.recent_events)
    }
  end

  # With no event since Ontic started, its last turn's end is the last sign.
  defp silent(nil, session, now) do
    ended = Repo.one(from t in Turn, where: t.session_id == ^session.id, select: max(t.ended_at))
    ended && minutes(ended, now)
  end

  defp silent(%{at: at}, _session, now), do: minutes(at, now)

  defp call(calls, now) do
    with %{} = call <- calls |> Enum.reverse() |> Enum.find(&(&1.status == :running)),
         do: %{name: call.name, minutes: minutes(call.started_at, now)}
  end

  defp words(events) do
    text =
      for %{event: {:text_delta, %{text: text}}} <- events, is_binary(text), into: "", do: text

    case text |> String.slice(-@screened, @screened) |> screened() |> String.split() do
      [] -> nil
      words -> words |> Enum.join(" ") |> tail()
    end
  end

  defp screened(text) do
    case Secrets.screen(text) do
      :clean -> text
      {:found, findings} -> Secrets.redact(text, findings)
      {:error, _reason} -> "[withheld: the secret screen gave no answer]"
    end
  end

  defp tail(text) do
    if String.length(text) > @shown,
      do: "…" <> String.slice(text, -@shown, @shown),
      else: text
  end

  defp minutes(at, now), do: max(DateTime.diff(now, at, :minute), 0)
end
