defmodule OnticWeb.ThreadLive.RemoteDiff do
  @moduledoc """
  The Diff of a thread on another of the owner's machines, both ends of it
  (ontic.web.threads.req.linked_diff).

  The machine that runs the thread reads git (`Ontic.Worktrees.Diff`) in the folder it finds
  for the thread itself: the changed files with `files_json/2`, then the lines of one of them
  with `lines_json/2`. It holds back and screens what its own drawer does.

  The machine the owner looks from turns the answers into the listing and the lines
  `OnticWeb.DiffDrawer` draws, with `files/4` and `lines/5`.
  """

  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Runtime
  alias Ontic.Worktrees.Diff
  alias OnticWeb.DiffDrawer
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{Remote, Thread}

  @statuses [:modified, :added, :deleted, :renamed, :copied, :untracked, :conflict]
  @holds [:secret, :binary, :link, :outside, :special, :large]
  @kinds [:hunk, :ctx, :add, :del, :note]
  @most 100_000
  @unreadable "Ontic could not read what it sent."

  ## The machine that runs the thread

  @doc """
  The changed files of `thread`'s folder, for the `scope` and `limit` of the request, as far as a
  link that serves `only` one domain may read the folder.
  """
  @spec files_json(Thread.t(), map(), atom()) :: {:ok, map()} | {:error, String.t()}
  def files_json(thread, params, only \\ nil) do
    with {:ok, root, listing} <-
           listing(thread, params, only, count(params["limit"], Diff.max_files())) do
      {:ok,
       %{
         "files" =>
           Enum.map(listing.files, &Map.take(&1, [:path, :old, :status, :added, :deleted, :hold])),
         "more" => listing.more,
         "capped" => listing.capped?,
         "folder" => Path.basename(root),
         # Where it is goes over a link with both domains alone, as the thread's folder does.
         "root" => if(only == nil, do: root),
         "head" => listing.head,
         "base" => listing.base
       }}
    end
  end

  @doc "The lines of the file `path`, which must be among the first `files` changed ones."
  @spec lines_json(Thread.t(), map(), atom()) :: {:ok, map()} | {:error, String.t()}
  def lines_json(thread, params, only \\ nil)

  def lines_json(thread, %{"path" => path} = params, only) when is_binary(path) do
    # What git answers is bounded in bytes, so each tap on more lines gets further.
    limit = count(params["limit"], Diff.max_lines(), :infinity)

    with {:ok, root, listing} <-
           listing(thread, params, only, count(params["files"], Diff.max_files())) do
      case Diff.hunks(root, listing, path, limit) do
        {:ok, %{lines: lines, cut: cut}} ->
          {:ok, %{"lines" => for(l <- lines, do: [l.kind, l.old, l.new, l.text]), "cut" => cut}}

        {:error, hold} when is_atom(hold) ->
          {:ok, %{"hold" => hold}}

        {:error, words} ->
          {:error, words}
      end
    end
  end

  def lines_json(_thread, _params, _only), do: {:error, "Name the file to read."}

  defp listing(thread, params, only, limit) do
    scope = if params["scope"] == "branch", do: :branch, else: :uncommitted

    if root = root(thread, only) do
      with {:ok, listing} <- Diff.files(root, scope, limit) do
        # JSON holds text alone, and git takes any bytes as a file's name.
        files =
          Enum.filter(listing.files, &(String.valid?(&1.path) and String.valid?(&1.old || "")))

        {:ok, root, %{listing | files: files}}
      end
    else
      {:error, "This thread has no folder with a git repository any more."}
    end
  end

  @doc """
  The JSON `entries` with only the changed files that are in `root`, each by its path there, and none
  without a `root`. A turn can edit anywhere on the machine, and its diff shows that folder alone.

  It goes by the whole path alone. The names a page shows are cut to two parts, so `plans/x.md` can
  be in any project. A file with no whole path, or a turn with one, is left out. The lines are of
  all files of the turn, so they go only when all of them do.
  """
  @spec within([map()], Path.t() | nil) :: [map()]
  def within(entries, root) do
    Enum.map(entries, fn
      %{"edited" => %{} = edited} = entry ->
        all = entry["edited_paths"] || []
        files = for file <- all, path = root && relative(file, root), do: path
        lines = if length(files) == length(all), do: %{}, else: %{adds: 0, dels: 0}

        edited =
          if files != [],
            do: edited |> Map.merge(%{files: files, count: length(files)}) |> Map.merge(lines)

        %{entry | "edited" => edited}

      entry ->
        entry
    end)
  end

  @doc """
  The JSON `entries` as a link gets them. The whole paths of a turn's files name folders of this
  machine, so they are for `within/2` alone and never leave it.
  """
  @spec without_paths([map()]) :: [map()]
  def without_paths(entries), do: Enum.map(entries, &Map.delete(&1, "edited_paths"))

  defp relative(file, root) do
    with :absolute <- Path.type(file),
         path = file |> Path.expand() |> Path.relative_to(root),
         :relative <- Path.type(path),
         do: path,
         else: (_outside_or_unknown -> nil)
  end

  @doc "The folder of `thread` that a link which serves `only` one domain may read, or nil."
  @spec root(Thread.t(), atom()) :: Path.t() | nil
  def root(thread, only) do
    root = DiffDrawer.root(thread, Remote.session(thread, Runtime.lookup(thread.key)))
    if root && Scope.thread_folder?(thread, only, root), do: root
  end

  defp count(text, default, most \\ @most) do
    case Integer.parse(to_string(text)) do
      {n, ""} when n > 0 -> min(n, most)
      _other -> default
    end
  end

  ## The machine the owner looks from

  @doc "The changed files of the thread `slug` on `instance`, as `Diff.files/3` answers them."
  @spec files(String.t(), String.t(), Diff.scope(), pos_integer()) ::
          {:ok, Diff.listing()} | {:error, String.t()}
  def files(instance, slug, scope, limit) do
    case read(instance, slug, ["diff"], scope: scope, limit: limit) do
      {:ok, %{"files" => files} = json} when is_list(files) ->
        {:ok,
         %{
           scope: scope,
           files: Enum.flat_map(files, &file/1),
           more: number(json["more"]) || 0,
           capped?: json["capped"] == true,
           folder: text(json["folder"]),
           root: with("/" <> _ = root <- text(json["root"]), do: root, else: (_none -> nil)),
           head: text(json["head"]),
           base: text(json["base"]),
           git: []
         }}

      other ->
        unread(other)
    end
  end

  @doc "The lines of one file of `listing`, as `Diff.hunks/4` answers them."
  @spec lines(String.t(), String.t(), Diff.listing(), String.t(), pos_integer()) ::
          {:ok, map()} | {:error, Diff.hold() | String.t()}
  def lines(instance, slug, listing, path, limit) do
    files = max(length(listing.files), Diff.max_files())
    params = [scope: listing.scope, files: files, path: path, limit: limit]

    case read(instance, slug, ["diff", "file"], params) do
      {:ok, %{"lines" => lines} = json} when is_list(lines) ->
        {:ok,
         %{lines: Enum.flat_map(lines, &line/1), cut: number(json["cut"]) || 0, limit: limit}}

      {:ok, %{"hold" => hold}} ->
        {:error, atom(hold, @holds) || :special}

      other ->
        unread(other)
    end
  end

  defp read(instance, slug, path, params) do
    with {:error, reason} <- Fleet.read_thread(instance, slug, path, params),
         do: {:error, Remote.act_words(reason, instance)}
  end

  defp unread({:error, words}), do: {:error, words}
  defp unread({:ok, _other}), do: {:error, @unreadable}

  @doc "The changed file that a machine sent, as a list of one, or none when it is unreadable."
  @spec file(term()) :: [map()]
  def file(%{"path" => "" <> _ = path} = json) do
    [
      %{
        path: path,
        old: text(json["old"]),
        status: atom(json["status"], @statuses) || :modified,
        added: number(json["added"]),
        deleted: number(json["deleted"]),
        # A reason this Ontic does not know still holds the file back.
        hold: json["hold"] && (atom(json["hold"], @holds) || :special)
      }
    ]
  end

  def file(_unreadable), do: []

  @doc "The line of a file that a machine sent, as a list of one, or none when it is unreadable."
  @spec line(term()) :: [map()]
  def line([kind, old, new, "" <> _ = text]) do
    case atom(kind, @kinds) do
      nil -> []
      kind -> [%{kind: kind, text: text, old: number(old), new: number(new)}]
    end
  end

  def line(_unreadable), do: []

  defp atom(value, allowed), do: Enum.find(allowed, &(to_string(&1) == value))
  defp number(value), do: if(is_integer(value) and value >= 0, do: value)
  defp text(value), do: if(is_binary(value), do: value)
end
