defmodule Ontic.Worktrees.Diff do
  @moduledoc """
  What changed in a worktree, read on demand for the thread's diff drawer
  (ontic.git_diff) and the Changes of its workbench. Nothing here runs until
  the owner opens one of them.

  Two scopes, and neither ever fetches:

    * `:uncommitted`, the worktree against HEAD: `git status
      --porcelain=v1 -z` lists the files, untracked ones included, and
      `git diff --numstat -z HEAD` counts their lines;
    * `:branch`, HEAD against the base as last fetched, `origin/HEAD`'s
      branch read from disk (`base/1`), with `git diff --merge-base`.

  The list comes first (`files/2`), initially showing 80 files. One file's hunks
  load when they open it (`hunks/3`), initially showing 1,500 lines.

  Every git call goes through `Ontic.Worktrees.run/6` with a 5 second
  limit and a 512 KiB stdout cap that stops git at the byte past it, and
  passes `--no-optional-locks` and `-c diff.autoRefreshIndex=false` (never
  index.lock, so a live agent's commit never breaks: git diff heeds only the
  second), `-c core.fsmonitor=false`, an empty command for each
  content filter the repo's config names (so a repo's config runs nothing
  in Ontic), and on diff `--no-ext-diff --no-textconv --no-color
  --submodule=short`. Revisions follow `--end-of-options` and paths
  follow `--` under `--literal-pathspecs`. `files/2` first checks that
  `git rev-parse --show-toplevel` is the worktree itself, so a folder
  inside another repo never diffs that repo (ontic.git_diff.git_safety).

  A path that `Ontic.Tools.Thread.secret?/1` matches on either side of a
  rename or copy is held as `:secret` and never diffed. An untracked file
  must be a regular file whose real path stays inside the worktree, read
  with a bound. A binary or non-UTF-8 file is held as `:binary`. The
  hunks pass through `Ontic.Secrets` before they leave this module, and so
  does each excerpt `excerpt/3` builds for a composer chip
  (ontic.git_diff.secret_safety).

  `list/4` and `patch/3` are the behaviour's callbacks, so tests can put
  `Ontic.Worktrees.Diff.Stub` in place with `config :ontic,
  Ontic.Worktrees.Diff, impl: module`; the public functions around them
  hold the caps, the secret paths and the screening for any implementation.
  """

  alias Ontic.{Files, Secrets, Worktrees}
  alias Ontic.Ops.Disk
  alias Ontic.Tools.Thread, as: ThreadTools

  require Logger

  @type scope :: :uncommitted | :branch
  @type hold :: nil | :secret | :binary | :link | :outside | :special | :large
  @type entry :: %{
          path: String.t(),
          old: String.t() | nil,
          status: :modified | :added | :deleted | :renamed | :copied | :untracked | :conflict,
          added: non_neg_integer() | nil,
          deleted: non_neg_integer() | nil,
          hold: hold()
        }
  @type listing :: %{
          scope: scope(),
          files: [entry()],
          more: non_neg_integer(),
          capped?: boolean(),
          head: String.t() | nil,
          base: String.t(),
          git: [String.t()]
        }
  @type line :: %{
          kind: :hunk | :ctx | :add | :del | :note,
          text: String.t(),
          old: pos_integer() | nil,
          new: pos_integer() | nil
        }

  @doc "The changed files of the worktree at `root` in `scope`, against `base` for `:branch`."
  @callback list(root :: Path.t(), scope(), base :: String.t(), limit :: pos_integer()) ::
              {:ok, listing()} | {:error, String.t()}

  @doc "One listed file's unified diff, or why it is held back."
  @callback patch(root :: Path.t(), listing(), entry()) ::
              {:ok, String.t()} | {:error, hold() | String.t()}

  @behaviour __MODULE__

  @max_files 80
  @max_lines 1_500
  @max_bytes 512 * 1024
  @timeout to_timeout(second: 5)
  @safe ~w(--no-pager --no-optional-locks -c core.fsmonitor=false -c diff.autoRefreshIndex=false)
  @diff ~w(--no-ext-diff --no-textconv --no-color --submodule=short --find-renames)
  @filter_keys ~w(clean smudge process required)

  @doc "How many files a list shows."
  def max_files, do: @max_files

  @doc "How many lines of one file's diff show."
  def max_lines, do: @max_lines

  @doc """
  The branch `:branch` compares with: `origin/HEAD`'s target as last
  fetched, read from the repo's files with no command, as `origin/<name>`.
  A missing or odd ref reads `origin/main`, and a name outside
  `Ontic.Worktrees.valid_branch?/1` never reaches git.
  """
  @spec base(Path.t()) :: String.t()
  def base(root) do
    with {:ok, common} <- Worktrees.common_dir(root),
         {:ok, "ref: refs/remotes/origin/" <> name} <-
           Disk.read_bounded(Path.join(common, "refs/remotes/origin/HEAD"), 1_024),
         name = String.trim(name),
         true <- Worktrees.valid_branch?(name) do
      "origin/" <> name
    else
      _ -> "origin/main"
    end
  end

  @doc """
  The changed files in `scope`, initially `max_files/0` with the rest
  counted in `more`. A path that may hold secrets, on either side of a
  rename or copy, is held as `:secret` with no counts.
  """
  @spec files(Path.t(), scope(), pos_integer()) :: {:ok, listing()} | {:error, String.t()}
  def files(root, scope, limit \\ @max_files)
      when scope in [:uncommitted, :branch] and is_integer(limit) and limit > 0 do
    with {:ok, listing} <- impl().list(root, scope, base(root), limit) do
      {shown, rest} = Enum.split(listing.files, limit)

      {:ok,
       %{
         listing
         | files: Enum.map(shown, &screen_path(&1, root)),
           more: listing.more + length(rest)
       }}
    end
  end

  defp screen_path(%{path: path, old: old} = entry, root) do
    if Enum.any?([path, old], &(is_binary(&1) and ThreadTools.secret?(Path.join(root, &1)))),
      do: %{entry | hold: :secret, added: nil, deleted: nil},
      else: entry
  end

  @doc """
  The lines of the listed file at `path`, screened for secrets, initially
  `max_lines/0` with the rest counted in `cut`. A held file answers its
  hold; a file whose secrets could not be checked stays hidden.
  """
  @spec hunks(Path.t(), listing(), String.t(), pos_integer()) ::
          {:ok, %{lines: [line()], cut: non_neg_integer(), limit: pos_integer()}}
          | {:error, hold() | String.t()}
  def hunks(root, listing, path, limit \\ @max_lines) when is_integer(limit) and limit > 0 do
    case Enum.find(listing.files, &(&1.path == path)) do
      nil ->
        {:error, "This file is no longer in the list. Refresh to read it again."}

      %{hold: hold} when hold != nil ->
        {:error, hold}

      entry ->
        with {:ok, text} <- impl().patch(root, listing, entry),
             :ok <- text?(text),
             {text, cut} = bound(text, limit),
             {:ok, text} <- screen(text) do
          {:ok, %{lines: parse(text), cut: cut, limit: limit}}
        end
    end
  end

  defp text?(text) do
    if String.valid?(text) and not String.contains?(text, <<0>>),
      do: :ok,
      else: {:error, :binary}
  end

  defp bound(text, limit) do
    lines = String.split(text, "\n")

    case length(lines) - limit do
      cut when cut > 0 -> {lines |> Enum.take(limit) |> Enum.join("\n"), cut}
      _ -> {text, 0}
    end
  end

  @doc """
  Screens `text` with `Ontic.Secrets` and redacts what it finds. A screen
  that gives no verdict answers an error, so the text never shows.
  """
  @spec screen(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def screen(text) do
    case Secrets.screen(text) do
      :clean ->
        {:ok, text}

      {:found, findings} ->
        {:ok, Secrets.redact(text, findings)}

      {:error, reason} ->
        Logger.warning("diff screen gave no verdict: #{inspect(reason)}")
        {:error, "Ontic could not check this diff for secrets, so it stays hidden."}
    end
  end

  @doc """
  Reads a unified diff into lines: each hunk's `@@` header, then its
  context, added and removed lines with their old and new numbers, and
  git's notes. A second file's header ends the hunk before it.
  """
  @spec parse(String.t()) :: [line()]
  def parse(text) do
    text
    |> String.split("\n")
    |> Enum.reduce({:head, 0, 0, []}, &read_line/2)
    |> elem(3)
    |> Enum.reverse()
  end

  @hunk ~r/\A@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/

  defp read_line("@@" <> _ = line, {_state, o, n, acc}) do
    case Regex.run(@hunk, line, capture: :all_but_first) do
      [old, new] ->
        hunk = %{kind: :hunk, text: line, old: nil, new: nil}
        {:body, String.to_integer(old), String.to_integer(new), [hunk | acc]}

      nil ->
        {:head, o, n, acc}
    end
  end

  defp read_line(_line, {:head, o, n, acc}), do: {:head, o, n, acc}
  defp read_line("diff " <> _, {:body, o, n, acc}), do: {:head, o, n, acc}

  defp read_line("+" <> text, {:body, o, n, acc}),
    do: {:body, o, n + 1, [%{kind: :add, text: text, old: nil, new: n} | acc]}

  defp read_line("-" <> text, {:body, o, n, acc}),
    do: {:body, o + 1, n, [%{kind: :del, text: text, old: o, new: nil} | acc]}

  defp read_line(" " <> text, {:body, o, n, acc}),
    do: {:body, o + 1, n + 1, [%{kind: :ctx, text: text, old: o, new: n} | acc]}

  defp read_line("\\" <> text, {:body, o, n, acc}),
    do: {:body, o, n, [%{kind: :note, text: String.trim(text), old: nil, new: nil} | acc]}

  defp read_line(_line, state), do: state

  @doc """
  The excerpt a composer chip carries for the lines `i` to `j` of a file's
  `lines`, built here from what the server showed, never from text the
  browser sent: its side (`:new` unless every picked line was removed),
  the first and last line numbers on that side and the lines as a diff,
  screened again. A pick on a hunk header takes the whole hunk, and a
  pick across two hunks takes nothing (`span/3`).
  """
  @spec excerpt([line()], non_neg_integer(), non_neg_integer()) ::
          {:ok, %{from: pos_integer(), to: pos_integer(), side: :old | :new, body: String.t()}}
          | :error
          | {:error, String.t()}
  def excerpt(lines, i, j) when is_integer(i) and is_integer(j) do
    with {i, j} <- span(lines, i, j),
         picked = lines |> Enum.slice(i..j//1) |> Enum.filter(&(&1.kind in [:add, :del, :ctx])),
         true <- picked != [] do
      side = if Enum.all?(picked, &(&1.kind == :del)), do: :old, else: :new
      numbers = picked |> Enum.map(&Map.fetch!(&1, side)) |> Enum.reject(&is_nil/1)
      body = Enum.map_join(picked, "\n", &(sign(&1.kind) <> &1.text))

      with {:ok, body} <- screen(body) do
        {:ok, %{from: List.first(numbers), to: List.last(numbers), side: side, body: body}}
      end
    else
      _ -> :error
    end
  end

  def excerpt(_lines, _i, _j), do: :error

  @doc """
  The span of a pick from `i` to `j`, in order, or `:error` when either is
  out of range or they sit in two hunks. A pick of a hunk's header alone
  spans the whole hunk.
  """
  @spec span([line()], integer(), integer()) :: {non_neg_integer(), non_neg_integer()} | :error
  def span(lines, i, j) do
    count = length(lines)

    if i in 0..(count - 1)//1 and j in 0..(count - 1)//1 do
      {i, j} = {min(i, j), max(i, j)}
      hunks = lines |> Enum.with_index() |> Enum.filter(&(elem(&1, 0).kind == :hunk))
      start = fn at -> hunks |> Enum.filter(&(elem(&1, 1) <= at)) |> List.last({nil, 0}) end
      {_, j_start} = start.(j)

      cond do
        i == j and Enum.at(lines, i).kind == :hunk -> {i, hunk_end(hunks, i, count)}
        elem(start.(i), 1) == j_start -> {i, j}
        true -> :error
      end
    else
      :error
    end
  end

  defp hunk_end(hunks, at, count) do
    case Enum.find(hunks, &(elem(&1, 1) > at)) do
      {_, next} -> next - 1
      nil -> count - 1
    end
  end

  defp sign(:add), do: "+"
  defp sign(:del), do: "-"
  defp sign(:ctx), do: " "

  ## The real implementation: git in the worktree.

  @impl __MODULE__
  def list(root, scope, base, limit) do
    with {:ok, real, head} <- checkout(root),
         {:ok, git} <- guard(root) do
      case changed(root, real, git, scope, base, limit) do
        {:ok, files, more, capped?} ->
          {:ok,
           %{
             scope: scope,
             files: files,
             more: more,
             capped?: capped?,
             head: head,
             base: base,
             git: git
           }}

        {:error, _} = error ->
          error
      end
    end
  end

  # The worktree is its own checkout: git's top level is the folder itself.
  defp checkout(root) do
    with true <- File.dir?(root),
         {:ok, real} <- Files.realpath(root),
         {:ok, out} <- git(root, @safe, ["rev-parse", "--show-toplevel", "HEAD"]),
         [top, head] <- String.split(out, "\n", trim: true),
         {:ok, ^real} <- Files.realpath(top) do
      {:ok, real, head}
    else
      false ->
        {:error, "The worktree's folder is gone."}

      {:error, %{log: log}} ->
        Logger.warning("diff checkout of #{root} failed: #{log}")
        {:error, "Git could not read this worktree."}

      _ ->
        {:error, "This folder is not the worktree's own checkout, so Ontic did not read it."}
    end
  end

  # Each content filter the repo's config names gets an empty command, so
  # diff and status run none. A name -c could misread refuses the read.
  defp guard(root) do
    case git(root, @safe, ["config", "--list", "--name-only", "-z"]) do
      {:ok, out} ->
        out
        |> String.split(<<0>>, trim: true)
        |> Enum.flat_map(&filter_name/1)
        |> Enum.uniq()
        |> Enum.reduce_while({:ok, @safe}, fn name, {:ok, args} ->
          if Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, name) do
            off = for key <- ~w(clean process), do: ["-c", "filter.#{name}.#{key}="]
            {:cont, {:ok, args ++ List.flatten(off) ++ ["-c", "filter.#{name}.required=false"]}}
          else
            {:halt,
             {:error,
              "This repo names a content filter Ontic cannot switch off, so it shows no diff."}}
          end
        end)

      {:error, failure} ->
        Logger.warning("diff config read in #{root} failed: #{failure.log}")
        {:error, "Git could not read this worktree."}
    end
  end

  defp filter_name("filter." <> rest) do
    case String.split(rest, ".") do
      [_ | _] = parts when length(parts) >= 2 ->
        if List.last(parts) in @filter_keys,
          do: [parts |> Enum.drop(-1) |> Enum.join(".")],
          else: []

      _ ->
        []
    end
  end

  defp filter_name(_key), do: []

  defp changed(root, real, git, :uncommitted, _base, limit) do
    status = ~w(status --porcelain=v1 -z --untracked-files=all --ignore-submodules=all)
    numstat = ["diff" | @diff] ++ ~w(--numstat -z --end-of-options HEAD --)

    with {:ok, status, capped?} <- read(git(root, git, status), "status"),
         {:ok, counts, _capped?} <- read(git(root, git, numstat), "diff") do
      counts = counts |> parse_changes() |> elem(1)

      {shown, rest} = status |> parse_status() |> in_order() |> Enum.split(limit)
      {:ok, Enum.map(shown, &counted(&1, counts, root, real)), length(rest), capped?}
    end
  end

  defp changed(root, _real, git, :branch, base, _limit) do
    args = ["diff" | @diff] ++ ~w(--raw --numstat -z) ++ revs(:branch, base) ++ ["--"]

    with {:ok, out, capped?} <- read(git(root, git, args), "branch diff", base) do
      {entries, counts} = parse_changes(out)
      {:ok, entries |> in_order() |> Enum.map(&counted(&1, counts, root, nil)), 0, capped?}
    end
  end

  @doc "Entries by path, with the numbers in it as numbers: step_2 before step_10."
  @spec in_order([entry()]) :: [entry()]
  def in_order(entries), do: Enum.sort_by(entries, &{path_key(&1.path), &1.path})

  defp path_key(path) do
    for [part] <- Regex.scan(~r/[0-9]+|[^0-9]+/, path) do
      case Integer.parse(part) do
        {number, ""} -> {0, number}
        _ -> {1, part}
      end
    end
  end

  defp revs(:uncommitted, _base), do: ~w(--end-of-options HEAD)

  defp revs(:branch, base),
    do: ["--merge-base", "--end-of-options", "refs/remotes/" <> base, "HEAD"]

  defp counted(%{status: :untracked} = entry, _counts, root, real),
    do: Map.merge(entry, untracked(root, real, entry.path))

  defp counted(entry, counts, _root, _real) do
    case Map.get(counts, entry.path) do
      {:binary} -> %{entry | hold: :binary}
      {added, deleted} -> %{entry | added: added, deleted: deleted}
      nil -> entry
    end
  end

  # An untracked file is read only when it is a regular file whose real
  # path stays inside the worktree, and never past the byte cap.
  defp untracked(root, real, path) do
    case new_file(root, real, path) do
      {:ok, text} ->
        if text?(text) == :ok, do: %{added: lines(text)}, else: %{hold: :binary}

      {:error, hold} ->
        %{hold: hold}
    end
  end

  defp new_file(root, nil, path) do
    case Files.realpath(root) do
      {:ok, real} -> new_file(root, real, path)
      {:error, _reason} -> {:error, :outside}
    end
  end

  defp new_file(root, real, path) do
    full = Path.join(root, path)

    with {:ok, %{type: :regular}} <- Disk.lstat(full),
         {:ok, file} <- Files.realpath(full),
         true <- Files.allowed?(file, [real]),
         {:ok, text} <- Disk.read_bounded(full, @max_bytes) do
      {:ok, text}
    else
      {:ok, %{type: :symlink}} -> {:error, :link}
      {:ok, %{type: _other}} -> {:error, :special}
      false -> {:error, :outside}
      {:error, :too_large} -> {:error, :large}
      {:error, _reason} -> {:error, :special}
    end
  end

  defp lines(""), do: 0

  defp lines(text) do
    n = length(:binary.matches(text, "\n"))
    if String.ends_with?(text, "\n"), do: n, else: n + 1
  end

  @impl __MODULE__
  def patch(root, _listing, %{status: :untracked, path: path}) do
    with {:ok, text} <- new_file(root, nil, path) do
      body = text |> String.trim_trailing("\n") |> String.split("\n")
      count = if text == "", do: 0, else: length(body)
      added = if count == 0, do: [], else: Enum.map(body, &("+" <> &1))
      {:ok, Enum.join(["@@ -0,0 +1,#{count} @@" | added], "\n")}
    end
  end

  def patch(root, listing, entry) do
    paths = Enum.reject([entry.path, entry.old], &is_nil/1)
    args = ["--literal-pathspecs", "diff" | @diff] ++ revs(listing.scope, listing.base)

    case git(root, listing.git, args ++ ["--" | paths]) do
      {:ok, out} ->
        {:ok, out}

      {:error, %{capped: true}} ->
        {:error, :large}

      {:error, failure} ->
        Logger.warning("diff of #{entry.path} in #{root} failed: #{failure.log}")
        {:error, "Git could not read this file's diff."}
    end
  end

  defp git(root, prefix, args) do
    Worktrees.run("git " <> hd(args), "git", prefix ++ args, root, @timeout,
      max_bytes: @max_bytes
    )
  end

  # A list past the byte cap keeps each whole entry git printed before it.
  defp read(result, what, base \\ nil)

  defp read({:ok, out}, _what, _base), do: {:ok, out, false}

  defp read({:error, %{capped: true, stdout: out}}, _what, _base) do
    whole =
      case :binary.matches(out, <<0>>) do
        [] -> ""
        found -> binary_part(out, 0, found |> List.last() |> elem(0))
      end

    {:ok, whole, true}
  end

  defp read({:error, failure}, what, base) do
    Logger.warning("diff #{what} failed: #{failure.log}")

    if base,
      do: {:error, "Git could not compare this branch with #{base} as last fetched."},
      else: {:error, "Git could not list this worktree's changes."}
  end

  @doc """
  Reads `git status --porcelain=v1 -z`: each path with its status, and a
  rename's or copy's old path from the entry after it.
  """
  @spec parse_status(String.t()) :: [entry()]
  def parse_status(out), do: out |> String.split(<<0>>) |> status([])

  defp status([<<x, y, ?\s, path::binary>>, old | rest], acc)
       when x in [?R, ?C] or y in [?R, ?C],
       do: status(rest, [entry(path, old, letters(x, y)) | acc])

  # The byte cap cut a rename's or copy's old path off: the entry is not
  # whole, so it and anything after it are dropped.
  defp status([<<x, y, ?\s, _path::binary>>], acc) when x in [?R, ?C] or y in [?R, ?C],
    do: Enum.reverse(acc)

  defp status([<<x, y, ?\s, path::binary>> | rest], acc) when path != "",
    do: status(rest, [entry(path, nil, letters(x, y)) | acc])

  defp status(_rest, acc), do: Enum.reverse(acc)

  defp letters(??, ??), do: :untracked

  defp letters(x, y) when x == ?U or y == ?U or (x == y and x in [?A, ?D]),
    do: :conflict

  defp letters(x, y) when ?R in [x, y], do: :renamed
  defp letters(x, y) when ?C in [x, y], do: :copied
  defp letters(?A, _y), do: :added
  defp letters(x, y) when ?D in [x, y], do: :deleted
  defp letters(_x, _y), do: :modified

  defp entry(path, old, status),
    do: %{path: path, old: old, status: status, added: nil, deleted: nil, hold: nil}

  @doc """
  Reads `git diff -z` with `--raw` and `--numstat` in one stream: the raw
  entries in order with their status, and each path's added and deleted
  counts, `{:binary}` where git counts none.
  """
  @spec parse_changes(String.t()) :: {[entry()], %{String.t() => tuple()}}
  def parse_changes(out), do: out |> String.split(<<0>>) |> changes([], %{})

  defp changes([":" <> raw, a | rest], entries, counts) do
    case raw |> String.split(" ") |> List.last() do
      <<c, _::binary>> when c in [?R, ?C] ->
        case rest do
          [b | rest] -> changes(rest, [entry(b, a, raw_status(c)) | entries], counts)
          [] -> changes([], entries, counts)
        end

      <<c, _::binary>> ->
        changes(rest, [entry(a, nil, raw_status(c)) | entries], counts)

      _ ->
        changes(rest, entries, counts)
    end
  end

  defp changes([stat | rest], entries, counts) when stat != "" do
    case String.split(stat, "\t", parts: 3) do
      [a, d, ""] ->
        case rest do
          [_old, new | rest] -> changes(rest, entries, Map.put(counts, new, count(a, d)))
          _ -> changes([], entries, counts)
        end

      [a, d, path] ->
        changes(rest, entries, Map.put(counts, path, count(a, d)))

      _ ->
        changes(rest, entries, counts)
    end
  end

  defp changes(_rest, entries, counts), do: {Enum.reverse(entries), counts}

  defp count("-", "-"), do: {:binary}

  defp count(a, d) do
    with {a, ""} <- Integer.parse(a), {d, ""} <- Integer.parse(d), do: {a, d}, else: (_ -> nil)
  end

  defp raw_status(?A), do: :added
  defp raw_status(?D), do: :deleted
  defp raw_status(?R), do: :renamed
  defp raw_status(?C), do: :copied
  defp raw_status(?U), do: :conflict
  defp raw_status(_), do: :modified

  defp impl, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :impl, __MODULE__)
end
