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
  alias Ontic.Fleet.Copies.{Files, OutsideDomain, Receipt, Receipts}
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

    case locate(harness, id) do
      {path, login} -> found(%{key: key, path: path, login: login}, domains)
      nil -> {:error, :gone}
    end
  end

  @doc "As `find/2`, for a row of `first/5`, whose file is known."
  @spec found(map(), [atom()]) :: {:ok, Files.found()} | {:error, :closed | :unknown}
  def found(%{key: key, path: path, login: login}, domains) do
    [harness, _id] = String.split(key, ":")

    case OutsideDomain.of(harness, path, login) do
      {_place, {:ok, domain}} ->
        if domain in domains, do: {:ok, %{path: path, domain: domain}}, else: {:error, :closed}

      {_place, {:unknown, _why}} ->
        {:error, :unknown}
    end
  end

  @doc """
  What `look` first answers, other than nil, for a conversation of `harnesses` that was not
  looked at for an hour, the newest file first. As `Ontic.Fleet.Copies.Conversations.first/4`,
  and its row has the `path` and `size` of the file too. Those of which `same?` says that
  nothing changed are only noted, since there can be thousands.
  """
  @spec first(
          Files.ask(),
          String.t(),
          [atom()],
          (map() -> boolean()),
          (map() -> String.t() | nil)
        ) :: String.t() | :late | nil
  def first(ask, kind, harnesses, same?, look) do
    now = Receipts.looked_at()
    receipts = receipts(ask.keeper, kind)
    before = DateTime.add(DateTime.utc_now(), -@again_s)

    due =
      for {key, path, login} <- all(harnesses),
          {version, at} = Map.get(receipts, key, {nil, before}),
          DateTime.compare(at, before) != :gt,
          {:ok, stat} <- [File.stat(path, time: :posix)] do
        file = %{path: path, login: login, size: to_string(stat.size), changed_at: stat.mtime}
        Map.merge(file, %{key: key, version: version, outside?: true})
      end

    {same, changed} = Enum.split_with(due, same?)
    Receipts.looked_all(ask.keeper, kind, Enum.map(same, & &1.key), now)

    changed
    |> Enum.sort_by(& &1.changed_at, :desc)
    |> Enum.find_value(&if(Files.late?(ask), do: :late, else: look.(&1)))
  end

  @doc "The places whose domain is not known, with what would be lost there."
  @spec unknown() :: [place()]
  def unknown do
    facts = OutsideDomain.facts()

    for(
      {key, path, login} <- all([:claude, :codex, :antigravity, :grok]),
      [harness, _id] = String.split(key, ":"),
      {place, {:unknown, why}} <- [OutsideDomain.of(harness, path, login, facts)],
      do: {{place, harness, why}, size(path)}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {{place, harness, why}, sizes} ->
      %{place: place, harness: harness, why: why, count: length(sizes), bytes: Enum.sum(sizes)}
    end)
    |> Enum.sort_by(& &1.bytes, :desc)
  end

  # Each conversation of `harnesses` that no session names.
  defp all(harnesses) do
    named = named(harnesses)
    for {key, _path, _login} = one <- listing(harnesses), key not in named, do: one
  end

  @doc """
  Each conversation in the folders of the logins of `harnesses`, by key, with its file and the
  domain of its login.
  """
  @spec listing([atom()]) :: [{String.t(), Path.t(), :work | :personal | nil}]
  def listing(harnesses) do
    for harness <- harnesses,
        %{home: home, domain: login} <- ExternalSessions.homes(harness),
        {id, path} <- files(harness, home),
        uniq: true,
        do: {"#{harness}:#{id}", path, login}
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

  defp size(path) do
    case File.stat(path) do
      {:ok, stat} -> stat.size
      {:error, _gone} -> 0
    end
  end
end
