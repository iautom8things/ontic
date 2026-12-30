defmodule Ontic.HostCatalog.Transcripts do
  @moduledoc """
  Which programs on this machine are set to delete their own transcripts, read for
  `Ontic.HostCatalog` (ontic.platform.transcripts_kept).

  Claude Code deletes them after `cleanupPeriodDays`, 30 days when it is not set. Each
  folder in the home that looks like a profile is read, and the home of each profile Ontic
  knows, but no archived one. Gemini CLI deletes them unless
  `general.sessionRetention.enabled` is false.

  It only tells. Ontic writes no setting. A settings.json can hold keys, so only the
  values named here leave the file, and no log line quotes it.
  """

  alias Ontic.HostCatalog
  alias Ontic.Paths
  alias Ontic.Runtime.Profiles

  require Logger

  @limit 1_048_576
  @kept_days 3_650
  @marks ~w(.claude.json projects sessions settings.json)
  @states ~w(missing unreadable unset days on)a

  @typedoc """
  One program that deletes transcripts. `place` is its folder as a person reads it, nil
  when a linked machine keeps the name to itself. `profile` is its name in the registry.
  """
  @type finding :: %{
          program: :claude | :gemini,
          place: String.t() | nil,
          profile: String.t() | nil,
          state: :missing | :unreadable | :unset | :days | :on,
          days: integer() | nil
        }

  @doc "What deletes transcripts here. `names` are the active Claude profiles. A failure finds nothing."
  @spec scan([String.t()], HostCatalog.io()) :: [finding()]
  def scan(names, io) do
    home = Ontic.Env.get(__MODULE__, [])[:home] || Paths.home()
    claude(home, names, io) ++ gemini(home, io)
  rescue
    # Only the error's kind: its text could quote a file.
    error ->
      Logger.warning(
        "Ontic.HostCatalog.Transcripts: the check failed: #{inspect(error.__struct__)}"
      )

      []
  end

  defp claude(home, names, io) do
    registry = Profiles.registry_path(:claude)

    {known, archived} =
      io.(registry, fn ->
        {for(
           name <- names,
           {:ok, %{home: "/" <> _ = dir}} <- [Profiles.fetch(:claude, name)],
           do: {dir, name}
         ), Profiles.Registry.archived_homes(:claude)}
      end)

    archived = for dir <- archived, id = folder(dir, io), do: id
    known = for {dir, name} <- known, id = folder(dir, io), do: {id, dir, name}

    found =
      for dir <- candidates(home, io),
          id = folder(dir, io),
          id not in archived,
          profile?(dir, io),
          do: {id, dir, nil}

    # Two paths can lead to one folder. A profile's own name goes first.
    for {_id, dir, name} <- Enum.uniq_by(known ++ found, &elem(&1, 0)),
        {state, days} <- [dir |> Path.join("settings.json") |> json(io) |> claude_state()],
        state != :kept,
        do: finding(:claude, Paths.condense(dir, home), name, state, days)
  end

  defp claude_state({:error, :enoent}), do: {:missing, nil}
  defp claude_state({:error, _reason}), do: {:unreadable, nil}

  defp claude_state({:ok, settings}) do
    case settings["cleanupPeriodDays"] do
      days when is_number(days) and days >= @kept_days -> {:kept, nil}
      days when is_number(days) -> {:days, trunc(days)}
      _not_a_number -> {:unset, nil}
    end
  end

  defp gemini(home, io) do
    dir = Path.join(home, ".gemini")

    case dir |> Path.join("settings.json") |> json(io, &without_comments/1) |> gemini_state() do
      {:kept, nil} ->
        []

      {:missing, nil} ->
        if gemini_used?(dir, io),
          do: [finding(:gemini, Paths.condense(dir, home), nil, :missing, nil)],
          else: []

      {state, days} ->
        [finding(:gemini, Paths.condense(dir, home), nil, state, days)]
    end
  end

  defp gemini_state({:error, :enoent}), do: {:missing, nil}
  defp gemini_state({:error, _reason}), do: {:unreadable, nil}

  # On by default, so only an explicit false keeps them.
  defp gemini_state({:ok, settings}) do
    general = with %{"general" => %{} = general} <- settings, do: general

    case general["sessionRetention"] do
      %{"enabled" => false} -> {:kept, nil}
      %{"enabled" => true} = retention -> {:on, max_days(retention["maxAge"])}
      %{} = retention -> {:unset, max_days(retention["maxAge"])}
      _none -> {:unset, nil}
    end
  end

  # Antigravity keeps its data in the same folder. Only Gemini CLI keeps chats in tmp.
  defp gemini_used?(dir, io) do
    tmp = Path.join(dir, "tmp")

    case io.(tmp, fn -> :prim_file.list_dir(tmp) end) do
      {:ok, names} -> Enum.any?(names, &folder(Path.join([tmp, to_string(&1), "chats"]), io))
      {:error, _reason} -> false
    end
  end

  # Gemini CLI takes comments in its settings. A string is matched first, so a // in one stays.
  defp without_comments(text) do
    Regex.replace(~r{"(?:\\.|[^"\\])*+"|//[^\n]*|/\*.*?\*/}s, text, fn
      "\"" <> _ = string -> string
      _comment -> " "
    end)
  end

  defp max_days(age) when is_binary(age) do
    case Regex.run(~r/\A(\d{1,6})([dw])\z/, age) do
      [_, days, "d"] -> String.to_integer(days)
      [_, weeks, "w"] -> String.to_integer(weeks) * 7
      nil -> nil
    end
  end

  defp max_days(_age), do: nil

  defp finding(program, place, profile, state, days),
    do: %{program: program, place: place, profile: profile, state: state, days: days}

  defp candidates(home, io) do
    case io.(home, fn -> :prim_file.list_dir(home) end) do
      {:ok, names} ->
        for name <- names |> Enum.map(&IO.chardata_to_string/1) |> Enum.sort(),
            name == ".claude" or String.starts_with?(name, ".claude-"),
            do: Path.join(home, name)

      {:error, _reason} ->
        []
    end
  end

  # What tells one folder from another, whatever path leads to it. Nil when there is none.
  defp folder(dir, io) do
    case io.(dir, fn -> File.stat(dir, [:raw]) end) do
      {:ok, %{type: :directory} = stat} -> {stat.major_device, stat.inode}
      _none -> nil
    end
  end

  defp profile?(dir, io) do
    case io.(dir, fn -> :prim_file.list_dir(dir) end) do
      {:ok, names} -> Enum.any?(names, &(to_string(&1) in @marks))
      {:error, _reason} -> false
    end
  end

  defp json(path, io, clean \\ & &1) do
    case HostCatalog.read_head(path, @limit, io) do
      {:ok, bytes} ->
        case bytes |> clean.() |> Jason.decode() do
          {:ok, %{} = map} -> {:ok, map}
          _error -> {:error, :unreadable}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  `findings` as a linked machine reads them, whose key serves `key_focus`. A link for one
  domain gets no profile of the other, and a folder that no profile names goes without its name.
  """
  @spec to_json([finding()], atom(), map()) :: [map()]
  def to_json(_findings, :none, _domains), do: []

  def to_json(findings, key_focus, domains) do
    for finding <- findings, shown = shown(finding, key_focus, domains) do
      %{
        "program" => Atom.to_string(shown.program),
        "place" => shown.place,
        "state" => Atom.to_string(shown.state),
        "days" => shown.days
      }
    end
  end

  defp shown(finding, :all, _domains), do: finding
  defp shown(%{program: :gemini} = finding, _domain, _domains), do: finding
  defp shown(%{profile: nil} = finding, _domain, _domains), do: %{finding | place: nil}

  defp shown(%{profile: name} = finding, domain, domains) do
    if (Ontic.Domains.mapped_domain(domains, {:claude, name}) || :work) == domain, do: finding
  end

  @doc "The findings in a linked machine's `snapshot`. One on an older Ontic sends none."
  @spec from_snapshot(map() | nil) :: [finding()]
  def from_snapshot(%{"transcripts" => rows}) when is_list(rows) do
    for %{"program" => program, "state" => state} = row <- rows,
        program in ["claude", "gemini"],
        state = Enum.find(@states, &(Atom.to_string(&1) == state)) do
      days = if is_integer(row["days"]), do: row["days"]
      place = if is_binary(row["place"]), do: row["place"]
      finding(if(program == "claude", do: :claude, else: :gemini), place, nil, state, days)
    end
  end

  def from_snapshot(_older), do: []
end
