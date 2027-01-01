defmodule Ontic.Fleet.Copies.SessionFiles do
  @moduledoc """
  What Claude saved beside a conversation of this temporary machine, for the one that keeps its
  copies: the transcripts of its subagents, the tool results it put in files and its workflows.
  They lie in a folder with the name of the conversation, and a file goes by
  `claude-file:ID:NAME`, with its place in that folder as the name.

  The folder is looked at again once a session of the conversation changed, and a file goes
  when its size is not what its receipt says. The receipt under `claude:ID` says what the last
  look found: `seen`, `gone` with no transcript, or `closed` when the folder holds something that is
  not copied, such as a link or a file with an unusual name.
  """
  @behaviour Ontic.Fleet.Copies.Files

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Conversations, Inventory, Outside, Receipt, Receipts, Transcripts}
  alias Ontic.Harness.Subagent
  alias Ontic.Repo

  @kind "session_file"
  # No part of a name starts with a dot, so none leads out of the folder.
  @part "[A-Za-z0-9_][A-Za-z0-9._-]*"
  @plain Regex.compile!("\\A#{@part}\\z")
  @key Regex.compile!("\\Aclaude-file:([A-Za-z0-9][A-Za-z0-9-]*):(#{@part}(?:/#{@part})*)\\z")

  @impl true
  def kind, do: @kind

  @impl true
  def key?(key), do: Regex.match?(@key, key)

  @impl true
  def find(key, domains) do
    [_all, id, name] = Regex.run(@key, key)

    with {:ok, %{path: transcript, domain: domain}} <- Transcripts.find("claude:" <> id, domains),
         folder = Path.rootname(transcript),
         {:ok, path} <- Subagent.contained_file(Path.join(folder, name), [folder]) do
      {:ok, %{path: path, domain: domain}}
    else
      {:error, why} when why in [:closed, :unknown] -> {:error, why}
      _gone -> {:error, :gone}
    end
  end

  @doc "The file that waits, of the conversation used last first."
  @impl true
  def next(ask) do
    look = &waits(ask, &1)

    Conversations.first(ask, @kind, [:claude], look) ||
      Outside.first(ask, @kind, [:claude], &alone?/1, look)
  end

  defp waits(%{keeper: keeper, domains: domains, skip: skip}, %{key: "claude:" <> id = key} = row) do
    at = Receipts.looked_at()

    found =
      if row[:outside?], do: Outside.found(row, domains), else: Transcripts.find(key, domains)

    case found do
      {:ok, %{path: transcript}} ->
        prefix = "claude-file:#{id}:"
        {files, others?} = files(Path.rootname(transcript), "")
        known = known(keeper, prefix)
        waiting = for {name, size} <- files, known[prefix <> name] != size, do: prefix <> name

        if waiting == [],
          do: Receipts.looked(keeper, @kind, key, if(others?, do: "closed", else: "seen"), at)

        Enum.find(waiting, &(&1 not in skip))

      {:error, why} ->
        if row[:outside?] || why == :gone,
          do: Receipts.looked(keeper, @kind, key, to_string(why), at)

        nil
    end
  end

  @doc "What lies beside each of the `transcripts` of `Ontic.Fleet.Copies.Inventory`."
  @spec all([Inventory.item()]) :: [Inventory.item()]
  def all(transcripts) do
    for %{key: "claude:" <> id, path: "/" <> _ = path, domain: domain} <- transcripts,
        folder = Path.rootname(path),
        {files, others?} = files(folder, ""),
        item <-
          for({name, _size} <- files, do: {name, domain}) ++
            if(others?, do: [:others], else: []) do
      case item do
        {name, nil} ->
          Inventory.missed("claude-file:#{id}:#{name}", Path.join(folder, name), :unknown)

        {name, domain} ->
          Inventory.file("claude-file:#{id}:#{name}", Path.join(folder, name), domain)

        :others ->
          Inventory.missed("claude-folder:#{id}", folder, :closed)
      end
    end
  end

  # A conversation with nothing beside it, as the last look found too.
  defp alone?(%{path: path, version: version}),
    do: version == "seen" and not File.dir?(Path.rootname(path))

  # The files under `folder` with their sizes, and whether there is something else too.
  defp files(folder, above) do
    case File.ls(folder) do
      {:ok, names} ->
        Enum.reduce(names, {[], false}, fn name, {files, others?} ->
          {more, other?} = entry(Path.join(folder, name), name, above)
          {more ++ files, others? or other?}
        end)

      {:error, _none} ->
        {[], false}
    end
  end

  defp entry(path, name, above) do
    with true <- Regex.match?(@plain, name),
         {:ok, %File.Stat{type: type, size: size}} when type in [:regular, :directory] <-
           File.lstat(path) do
      if type == :directory,
        do: files(path, above <> name <> "/"),
        else: {[{above <> name, to_string(size)}], false}
    else
      _link_or_unusual -> {[], true}
    end
  end

  defp known(keeper, prefix) do
    Repo.all(
      from r in Receipt,
        where: r.keeper == ^keeper and r.kind == @kind,
        where: fragment("substr(?, 1, ?)", r.key, ^String.length(prefix)) == ^prefix,
        select: {r.key, r.version}
    )
    |> Map.new()
  end
end
