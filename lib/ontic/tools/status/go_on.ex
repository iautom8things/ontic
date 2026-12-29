defmodule Ontic.Tools.Status.GoOn do
  @moduledoc """
  Whether an ended session can go on, in a word or two (ontic.tools.status_sessions).
  """
  alias Ontic.{Domains, Runtime}
  alias Ontic.Agents.Presence
  alias Ontic.Sessions.Session

  @kinds [:chat, :worker, :helper]

  @doc """
  What to weigh `sessions` by, in one read: the newest session of each thread and worker among
  them, `held`, how many holds wait in each, and the logins that are switched off.
  """
  @spec weigh([Session.t()], map(), DateTime.t()) :: map()
  def weigh(sessions, held, now) do
    newest =
      sessions
      |> Enum.filter(&(&1.kind in [:chat, :worker]))
      |> Enum.group_by(&Presence.key/1)
      |> Map.new(fn {key, own} -> {key, Enum.max_by(own, & &1.inserted_at, DateTime).id} end)

    %{newest: newest, held: held, logins: Domains.snapshot(nil), now: now}
  end

  @doc "The words for one ended session. They look at its files, so ask only for those shown."
  @spec words(Session.t(), map()) :: String.t()
  def words(%Session{} = session, by) do
    key = Presence.key(session)

    cond do
      session.kind not in @kinds -> "no"
      session.kind != :helper and by.newest[key] != session.id -> "went on already"
      session.kind != :helper and Map.get(by.held, key, 0) > 0 -> "waits for the owner"
      not Runtime.can_resume?(session) -> "no"
      Domains.disabled?(by.logins, {session.harness, session.profile}) -> "no"
      session.end_reason == :login_expired -> "sign in"
      used_up?(session, by.now) -> "after the limit resets"
      true -> "resume"
    end
  end

  defp used_up?(%{end_reason: :quota, reset_at: %DateTime{} = at}, now),
    do: DateTime.after?(at, now)

  defp used_up?(_session, _now), do: false
end
