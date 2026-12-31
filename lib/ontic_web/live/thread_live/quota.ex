defmodule OnticWeb.ThreadLive.Quota do
  @moduledoc """
  The composer's quota gauge (ontic.web.threads.req.composer_quota): what
  a thread's own harness and profile have left, read off the main render
  by `read/3` from the cached agent-usage rows (`Ontic.Usage.windows/1`).

  The gauge shows for a default window near its limit or used up, or a 7d
  window ahead of pace (`Ontic.Usage.Pace.warns?/1`), closest first. The
  same read gives the profile's default windows for the gauge's popover
  and each of the harness's profiles its headroom, so the popover and the
  model switch list the roomiest first.
  """

  alias Ontic.Usage
  alias Ontic.Usage.Pace

  @type t :: %{
          warning: Usage.window() | nil,
          windows: [Usage.window()],
          domain: atom() | nil,
          headroom: %{String.t() => number()}
        }

  @doc """
  Reads `harness`'s windows and returns `profile`'s window that warns, or
  nil, its default windows, and every measured profile's headroom in
  percent. A harness agent-usage cannot read gives no warning and no
  headroom.
  """
  @spec read(atom(), String.t(), keyword()) :: t()
  def read(harness, profile, opts \\ []) do
    Ontic.Logins.windows(Keyword.put(opts, :only, [harness]))
    |> Enum.flat_map(& &1.profiles)
    |> for_pair(harness, profile)
  end

  def for_pair(all, harness, profile) do
    profiles = Enum.filter(all, &(&1.harness == harness))
    own = Enum.find(profiles, &Ontic.Runtime.Profiles.same_login?(harness, &1.profile, profile))

    %{
      pair: {harness, profile},
      warning: own && warning(own.windows),
      windows: (own && own.windows) || [],
      domain: own && own.domain,
      headroom: headroom(profiles)
    }
  end

  @doc "The `profiles` that show under `wall` (`OnticWeb.DomainFocus.wall/1`)."
  @spec focused([map()], :all | :work | :personal) :: [map()]
  def focused(profiles, wall), do: Enum.filter(profiles, &in_focus?(&1, wall))

  @doc """
  Whether the login `profile` shows under `wall`. One with no mark counts as
  work (`Ontic.Domains.domain_of/1`), so it never shows under Personal.
  """
  @spec in_focus?(map(), :all | :work | :personal) :: boolean()
  def in_focus?(_profile, :all), do: true
  def in_focus?(profile, wall), do: (profile.domain || :work) == wall

  def pin(requested, :all), do: requested
  def pin(requested, domain), do: if(requested == to_string(domain), do: requested, else: "auto")

  def visible(profiles, thread, pin) do
    domain =
      if pin == "auto",
        do: (thread.project && thread.project.domain) || thread.runs[:domain],
        else: pin

    Enum.filter(profiles, fn p ->
      running? =
        p.harness == thread.runs[:harness] and
          Ontic.Runtime.Profiles.same_login?(p.harness, p.profile, thread.runs[:profile])

      domain in [nil, "all"] or to_string(domain) == to_string(p.domain || :work) or
        (pin == "auto" and running? and is_nil(p.domain))
    end)
  end

  @doc "The window that warns closest to its limit, or nil."
  @spec warning([Usage.window()]) :: Usage.window() | nil
  def warning(windows) do
    windows
    |> Enum.filter(&Pace.warns?/1)
    |> Pace.closest_first()
    |> List.first()
  end

  # 100 less the most used default window, as Usage.headroom/2 reads it.
  defp headroom(profiles) do
    for profile <- profiles,
        used = for(w <- profile.windows, percent = Pace.percent(w), do: percent),
        used != [],
        into: %{},
        do: {profile.profile, max(100 - Enum.max(used), 0)}
  end

  @doc """
  The profiles a one-tap switch offers from the gauge's popover: the
  thread's other `pairs` on its harness with more headroom than its
  own, roomiest first, each `%{profile, left}`.
  """
  @spec roomier([map()], atom(), String.t(), %{String.t() => number()}) :: [map()]
  def roomier(pairs, harness, profile, headroom) do
    own = Map.get(headroom, profile, 0)

    for %{harness: ^harness, profile: other} <- pairs,
        other != profile,
        left = Map.get(headroom, other),
        is_number(left) and left > own do
      %{profile: other, left: left}
    end
    |> Enum.sort_by(& &1.left, :desc)
  end
end
