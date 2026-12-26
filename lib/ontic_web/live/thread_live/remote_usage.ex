defmodule OnticWeb.ThreadLive.RemoteUsage do
  @moduledoc """
  The quota numbers of the login a linked machine's thread runs on
  (ontic.web.threads.req.remote_thread_usage), both ends of it.

  The machine that runs the thread measures its login with `json/2` while the
  thread is open, and answers only a machine whose key serves that login's
  domain.

  The machine the owner looks from draws the login's account with `profiles/3`:
  the newest reading any machine has of it (`Ontic.Logins`). A login that is not
  the one the thread runs on now gives nothing, so no ring ever shows another
  account's numbers.
  """

  alias Ontic.{Logins, Usage}
  alias OnticWeb.ThreadLive.Thread

  @harnesses [:claude, :codex, :antigravity, :grok]
  @domains [:work, :personal]

  @doc """
  The numbers of `thread`'s login for a machine whose key serves
  `domains`, or nil when that machine may not see the login or nothing
  was measured. It may run the usage command, so call it off the stream.
  """
  @spec json(Thread.t(), [:work | :personal]) :: map() | nil
  def json(%Thread{runs: %{harness: harness, profile: name}}, domains)
      when harness in @harnesses and is_binary(name) do
    with [%{profiles: _}] = measured <- Usage.windows(only: [harness]),
         %{usage: %{}} = login <-
           Enum.find(Logins.here(measured), &(&1.harness == harness and &1.profile == name)),
         true <- visible?(login.domain, domains) do
      Logins.login_json(login)
    else
      _hidden_or_unread -> nil
    end
  end

  def json(_thread, _domains), do: nil

  # A login with no domain shows only to a machine that serves both.
  defp visible?(nil, domains), do: Enum.all?(@domains, &(&1 in domains))
  defp visible?(domain, domains), do: domain in domains

  @doc """
  The one profile the thread's ring and panel draw, as a list. `sent` is what
  `instance` sent on the thread's stream, if anything. Empty when no machine
  has numbers for the account the thread's `runs` are signed in to.
  """
  @spec profiles(map() | nil, map(), String.t()) :: [map()]
  def profiles(sent, %{harness: harness, profile: profile}, instance)
      when is_atom(harness) and is_binary(profile) do
    linked = Logins.linked()

    stream =
      with %{harness: ^harness, profile: ^profile} = login <- Logins.from_json(sent, instance),
           do: login,
           else: (_other_login -> nil)

    case stream || Logins.find(linked, instance, harness, profile) do
      nil ->
        []

      login ->
        all = Enum.reject([stream | Logins.here() ++ linked], &is_nil/1)

        for %{} = reading <- [Logins.newest(login.key, all) || login.usage] do
          Map.merge(reading, %{
            harness: harness,
            profile: profile,
            domain: login.domain,
            account: login.account,
            machine: instance,
            signed_in: Logins.places(login, all),
            error: nil
          })
        end
    end
  end

  def profiles(_sent, _runs, _instance), do: []
end
