defmodule Ontic.Fleet.Copies.Outside do
  @moduledoc """
  The conversations on this temporary machine that no session of Ontic names
  (ontic.platform.copy_outside_conversations): those run in a terminal, and those that a
  subagent of Codex has in a file of its own. They lie in the folders of the programs' logins.
  `Ontic.Fleet.Copies.OutsideDomain` tells the domain of each.

  Nothing tells Ontic when one goes on, so each is looked at once an hour.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.ExternalSessions
  alias Ontic.Fleet.Copies.{Files, OutsideDomain, Receipt}
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.{Grok, History}
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @again_s 3_600
  @id "[A-Za-z0-9][A-Za-z0-9-]*"
  @plain Regex.compile!("\\A#{@id}\\z")
  @rollout ~r/\Arollout-.*-([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})\.jsonl\z/

  @type place :: %{
          place: String.t(),
          harness: String.t(),
          why: :no_folder | :folder | :mixed,
          count: pos_integer(),
          bytes: non_neg_integer()
        }

  @doc "The file of `key` when no session names it."
  @spec find(String.t(), [atom()]) :: {:ok, Files.found()} | {:error, :gone | :closed | :unknown}
  def find(key, domains) do
    [harness, id] = String.split(key, ":")

    with {path, login} <- locate(harness, id),
         {_place, {:ok, domain}} <- OutsideDomain.of(harness, path, login) do
      if domain in domains, do: {:ok, %{path: path, domain: domain}}, else: {:error, :closed}
    else
      nil -> {:error, :gone}
      {_place, {:unknown, _why}} -> {:error, :unknown}
    end
  end

  @doc """
  What `look` first answers, other than nil, for a conversation of `harnesses` that was not
  looked at for an hour, the newest file first. As `Ontic.Fleet.Copies.Conversations.first/4`.
  """
  @spec first(Files.ask(), String.t(), [atom()], (map() -> String.t() | nil)) ::
          String.t() | :late | nil
  def first(ask, kind, harnesses, look) do
    receipts = receipts(ask.keeper, kind)
    before = DateTime.add(DateTime.utc_now(), -@again_s)

    due =
      for {key, path} <- all(harnesses),
          {version, at} = Map.get(receipts, key, {nil, before}),
          DateTime.compare(at, before) != :gt,
          do: {changed_at(path), %{key: key, version: version, outside?: true}}

    due
    |> Enum.sort(:desc)
    |> Enum.find_value(fn {_at, row} -> if Files.late?(ask), do: :late, else: look.(row) end)
  end

  @doc "The places whose domain is not known, with what would be lost there."
  @spec unknown() :: [place()]
  def unknown do
    for(
      {key, path} <- all([:claude, :codex, :antigravity, :grok]),
      [harness, id] = String.split(key, ":"),
      {_path, login} <- [locate(harness, id)],
      {place, {:unknown, why}} <- [OutsideDomain.of(harness, path, login)],
      do: {{place, harness, why}, size(path)}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {{place, harness, why}, sizes} ->
      %{place: place, harness: harness, why: why, count: length(sizes), bytes: Enum.sum(sizes)}
    end)
    |> Enum.sort_by(& &1.bytes, :desc)
  end

  # Each conversation of `harnesses` that no session names, by key, with its file.
  defp all(harnesses) do
    named = named(harnesses)

    for harness <- harnesses,
        %{home: home} <- ExternalSessions.homes(harness),
        {id, path} <- files(harness, home),
        key = "#{harness}:#{id}",
        key not in named,
        uniq: true,
        do: {key, path}
  end

  defp named(harnesses) do
    from(s in Session,
      where: s.harness in ^harnesses and not is_nil(s.harness_session_id),
      distinct: true,
      select: {s.harness, s.harness_session_id}
    )
    |> Repo.all()
    |> MapSet.new(fn {harness, id} -> "#{harness}:#{id}" end)
  end

  defp files(:claude, home) do
    for path <- wildcard([home, "projects", "*", "*.jsonl"]),
        id = Path.basename(path, ".jsonl"),
        plain?(id),
        do: {id, path}
  end

  defp files(:codex, home) do
    for folder <- [["sessions", "**"], ["archived_sessions"]],
        path <- wildcard([home | folder] ++ ["rollout-*.jsonl"]),
        [_all, id] <- [Regex.run(@rollout, Path.basename(path))],
        do: {id, path}
  end

  defp files(:antigravity, home) do
    for folder <- wildcard([home, "antigravity-cli", "brain", "*"]),
        id = Path.basename(folder),
        path = AgyStore.transcript_jsonl_path(home, id),
        do: {id, path}
  end

  defp files(:grok, home) do
    for path <- wildcard([home, "sessions", "*", "*", "updates.jsonl"]),
        id = path |> Path.dirname() |> Path.basename(),
        plain?(id),
        do: {id, path}
  end

  defp wildcard(parts), do: parts |> Path.join() |> Path.wildcard()
  defp plain?(id), do: Regex.match?(@plain, id)

  # Its path, and the domain of the login whose folder holds it.
  defp locate(harness, id) do
    harness = String.to_existing_atom(harness)

    Enum.find_value(ExternalSessions.homes(harness), fn %{home: home, domain: login} ->
      if path = path(harness, %{"home" => home, "id" => id}), do: {path, login}
    end)
  end

  defp path(:antigravity, %{"home" => home, "id" => id}),
    do: AgyStore.transcript_jsonl_path(home, id)

  defp path(harness, pointer) do
    with {:ok, path} <- reader(harness).locate(pointer), do: path, else: (_gone -> nil)
  end

  defp reader(:claude), do: History.Claude
  defp reader(:codex), do: History.Codex
  defp reader(:grok), do: Grok.Store

  defp receipts(keeper, kind) do
    from(r in Receipt,
      where: r.keeper == ^keeper and r.kind == ^kind,
      select: {r.key, {r.version, r.at}}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp changed_at(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> stat.mtime
      {:error, _gone} -> 0
    end
  end

  defp size(path) do
    case File.stat(path) do
      {:ok, stat} -> stat.size
      {:error, _gone} -> 0
    end
  end
end
