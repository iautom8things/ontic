defmodule OnticWeb.ThreadLive.RemoteUsage do
  @moduledoc """
  The quota numbers of the login a linked machine's thread runs on
  (ontic.web.threads.req.remote_thread_usage), both ends of it.

  The machine that runs the thread measures its login with `json/2` while the
  thread is open, and answers only a machine whose key serves that login's
  domain.

  The machine the owner looks from draws that machine's logins with `profiles/4`,
  each with the newest reading any machine has of its account (`Ontic.Logins`). A
  login sent on the stream that is not the one the thread runs on now gives nothing,
  so no ring ever shows another account's numbers.
  """

  alias Ontic.{Domains, Logins}
  alias OnticWeb.ThreadLive.{Quota, Thread}

  @harnesses [:claude, :codex, :antigravity, :grok]
  @domains [:work, :personal]

  @doc """
  The login `thread` runs on, with its numbers when there are any, for a
  machine whose key serves `domains`, or nil when that machine may not see
  it. It may run the usage command, so call it off the stream.
  """
  @spec json(Thread.t(), [:work | :personal]) :: map() | nil
  def json(%Thread{runs: %{harness: harness, profile: name}}, domains)
      when harness in @harnesses and is_binary(name) do
    login =
      [only: [harness]]
      |> Logins.measure()
      |> Logins.here(Domains.snapshot(nil))
      |> Enum.find(&(Logins.pair(&1) == Logins.pair({harness, name})))

    if login && visible?(login.domain, domains), do: Logins.login_json(login)
  end

  def json(_thread, _domains), do: nil

  # A login with no domain shows only to a machine that serves both.
  defp visible?(nil, domains), do: Enum.all?(@domains, &(&1 in domains))
  defp visible?(domain, domains), do: domain in domains

  @doc """
  The logins of the linked machine `instance`, each account once, as the toolbar's
  rings and the Usage panel draw them, one with no numbers with an `error` and so without a
  ring. The other logins of a program that gives no numbers at all are left out, as in
  `Ontic.Logins.windows/1`: the one a thread there `runs` on first, whatever
  its domain, then the others under `wall` (`OnticWeb.DomainFocus.wall/1`). `sent`
  is what `instance` sent on the thread's stream, if anything.
  """
  @spec profiles(map() | nil, map() | nil, String.t(), :all | :work | :personal) :: [map()]
  def profiles(sent, runs, instance, wall) do
    pair = Logins.pair({runs[:harness], runs[:profile]})
    linked = Logins.linked()

    stream =
      with %{} = login <- Logins.from_json(sent, instance),
           true <- Logins.pair(login) == pair,
           do: login,
           else: (_other_login -> nil)

    all = Enum.reject([stream | Logins.here() ++ linked], &is_nil/1)
    there = Enum.filter(all, &(&1.machine == instance))
    measured = for login <- there, login.usage || Logins.newest(login.key, all), do: login.harness

    there
    |> Enum.filter(&(&1.harness in measured or Logins.pair(&1) == pair))
    |> Enum.uniq_by(&Logins.pair/1)
    |> Enum.filter(&(Logins.pair(&1) == pair or Quota.in_focus?(&1, wall)))
    |> Enum.sort_by(&(Logins.pair(&1) != pair))
    |> Enum.map(fn login ->
      login.key
      |> Logins.newest(all)
      |> Kernel.||(login.usage)
      |> Kernel.||(%{fetched_at: nil, windows: [], extra: [], error: "No limits reported"})
      |> Map.put_new(:error, nil)
      |> Map.merge(Map.take(login, [:harness, :profile, :domain, :account, :key, :machine]))
      |> Map.put(:signed_in, Logins.places(login, all))
    end)
    |> Logins.one_reading_each(pair)
  end

  @doc "The one of `profiles/4` that a thread `runs` on, as a list."
  @spec own([map()], map()) :: [map()]
  def own(profiles, runs),
    do: Enum.filter(profiles, &(Logins.pair(&1) == Logins.pair({runs[:harness], runs[:profile]})))
end
