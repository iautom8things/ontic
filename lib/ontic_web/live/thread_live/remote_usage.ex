defmodule OnticWeb.ThreadLive.RemoteUsage do
  @moduledoc """
  The quota numbers of the login a linked machine's thread runs on
  (ontic.web.threads.req.remote_thread_usage), both ends of it.

  The machine that runs the thread reads them with `json/2`, for the
  thread's own login and only for a machine whose key serves that login's
  domain. It sends the account's name and the numbers, never a login file,
  a token or the words of a failed read.

  The machine the owner looks from turns them into the profile map the
  ring and the Usage panel draw with `profiles/3`. A login that is not the
  one the thread runs on now gives none, so no ring ever shows another
  account's numbers.
  """

  alias Ontic.{HostCatalog, Usage}
  alias OnticWeb.ThreadLive.Thread

  @harnesses [:claude, :codex, :antigravity, :grok]
  @states [:ok, :inactive, :blocked, :error]
  @domains [:work, :personal]

  @doc """
  The numbers of `thread`'s login for a machine whose key serves
  `domains`, or nil when that machine may not see the login or nothing
  was measured. It may run the usage command, so call it off the stream.
  """
  @spec json(Thread.t(), [:work | :personal]) :: map() | nil
  def json(%Thread{runs: %{harness: harness, profile: name}}, domains)
      when harness in @harnesses and is_binary(name) do
    with [%{profiles: profiles}] <- Usage.windows(only: [harness]),
         %{error: nil} = profile <- Enum.find(profiles, &(&1.profile == name)),
         true <- visible?(profile.domain, domains) do
      %{
        "harness" => harness,
        "profile" => name,
        "domain" => profile.domain,
        "account" => account(harness, name),
        "windows" => Enum.map(profile.windows, &window_json/1),
        "extra" => Enum.map(profile.extra, &window_json/1)
      }
    else
      _hidden_or_unread -> nil
    end
  end

  def json(_thread, _domains), do: nil

  # A login with no domain shows only to a machine that serves both.
  defp visible?(nil, domains), do: Enum.all?(@domains, &(&1 in domains))
  defp visible?(domain, domains), do: domain in domains

  defp account(harness, name) do
    with %{name: account} <- HostCatalog.account(HostCatalog.snapshot(), harness, name),
         do: account
  end

  # Only credits show their detail, and a failed window's can hold an error's text.
  defp window_json(%{state: :error} = window), do: window_json(%{window | state: nil, detail: ""})

  defp window_json(window),
    do: Map.take(window, [:window, :limit, :state, :used, :elapsed, :ends_at, :detail])

  @doc """
  The one profile the thread's ring and panel draw, from what `instance`
  sent, as a list. Empty when it sent nothing, as an older release does, or
  when the numbers belong to another login than the thread's `runs`.
  """
  @spec profiles(map() | nil, map(), String.t()) :: [map()]
  def profiles(%{"windows" => windows} = json, runs, instance) when is_list(windows) do
    harness = atom(json["harness"], @harnesses)

    if harness != nil and harness == runs[:harness] and is_binary(json["profile"]) and
         json["profile"] == runs[:profile] do
      [
        %{
          harness: harness,
          profile: json["profile"],
          domain: atom(json["domain"], @domains),
          account: text(json["account"]),
          machine: instance,
          fetched_at: nil,
          error: nil,
          windows: windows(windows),
          extra: windows(json["extra"])
        }
      ]
    else
      []
    end
  end

  def profiles(_none, _runs, _instance), do: []

  defp windows(list) do
    for %{"window" => name} = window when is_binary(name) <- List.wrap(list) do
      %{
        window: name,
        limit: text(window["limit"]) || "default",
        state: atom(window["state"], @states) || :error,
        used: number(window["used"]),
        elapsed: number(window["elapsed"]),
        ends_at: time(window["ends_at"]),
        fetched_at: nil,
        detail: text(window["detail"]) || ""
      }
    end
  end

  defp atom(value, allowed), do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_other), do: nil

  # JSON carries integers of any size, and one too big for a float raises.
  defp number(n) when is_number(n) and n >= 0 and n <= 1_000_000, do: n
  defp number(_other), do: nil

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _bad -> nil
    end
  end

  defp time(_none), do: nil
end
