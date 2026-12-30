defmodule Ontic.Cards.Reads do
  @moduledoc """
  What Ontic reads for an answer about a card (ontic.attention.card_ask_reads). The model has no
  tools. It names what it wants to see, and Ontic looks, only in the folders it was given:

    * `{"list": "lib"}` names what lies in a folder,
    * `{"find": "text", "in": "lib"}` gives the lines that hold a text, letter for letter,
    * `{"read": "lib/shop.ex", "from": 1}` gives up to 200 lines of a file.

  In a repository that is every file git tracks or would, so nothing it ignores. Elsewhere it is
  every file without a leading dot in its path. A path counts by where it really lies, with each
  symlink resolved. Each result is screened for secrets, and one that cannot be is left out.
  """
  alias Ontic.{Files, Paths, Secrets}
  alias Ontic.Ops.{Cmd, Disk}

  @lines 200
  @hits 40
  @names 200
  @line_chars 400
  @file_bytes 2_000_000
  @git_ms to_timeout(second: 10)
  @git ~w(--no-optional-locks -c core.fsmonitor=false -c core.quotePath=false)

  @type space :: %{root: Path.t(), files: MapSet.t(Path.t()), git?: boolean()}
  @type result :: %{said: String.t(), text: String.t()}

  @doc "The folders that can be read of `folders`, each with the files that may be."
  @spec open([Path.t()]) :: [space()]
  def open(folders) do
    for folder <- folders,
        {:ok, root} <- [Files.realpath(folder)],
        not wide?(root),
        uniq: true do
      root
    end
    |> Enum.flat_map(&space/1)
  end

  # A folder that holds the home folder is no project's. It holds the other domain too.
  defp wide?(root) do
    case Files.realpath(Paths.home()) do
      {:ok, home} -> home == root or Files.allowed?(home, [root])
      _unreadable -> true
    end
  end

  defp space(root) do
    case git(root, ~w(ls-files -z --cached --others --exclude-standard)) do
      {:ok, out} ->
        [%{root: root, git?: true, files: out |> String.split(<<0>>, trim: true) |> MapSet.new()}]

      :no_repository ->
        plain(root)

      :error ->
        []
    end
  end

  defp plain(root) do
    case Disk.files(root) do
      {:ok, files} ->
        names =
          for {path, _stat} <- files,
              name = Path.relative_to(path, root),
              not hidden?(name),
              into: MapSet.new(),
              do: name

        [%{root: root, git?: false, files: names}]

      _unreadable ->
        []
    end
  end

  defp hidden?(name), do: name |> Path.split() |> Enum.any?(&String.starts_with?(&1, "."))

  @doc "What one request gives, with `said` in words for the card."
  @spec run(term(), [space()]) :: result()
  def run(request, spaces) do
    {said, result} = look(request, spaces)

    text =
      with {:ok, text} <- result,
           {:ok, text} <- safe(text) do
        text
      else
        {:error, why} -> why
      end

    %{said: said, text: text}
  end

  defp safe(text) do
    case Secrets.screen(text) do
      :clean -> {:ok, text}
      {:found, findings} -> {:ok, Secrets.redact(text, findings)}
      {:error, _reason} -> {:error, "Left out. Ontic could not check it for secrets."}
    end
  end

  defp look(%{"list" => path}, spaces) when is_binary(path) do
    found =
      Enum.find_value(spaces, fn space ->
        with name when name != nil <- inside(space, path),
             [_ | _] = names <- entries(space, name),
             do: names,
             else: (_none -> nil)
      end)

    {"the folder #{path}", if(found, do: {:ok, cut(found, @names)}, else: nothing(path))}
  end

  defp look(%{"find" => text} = request, spaces) when is_binary(text) and text != "" do
    path = if is_binary(request["in"]), do: request["in"], else: "."

    hits =
      Enum.flat_map(spaces, fn space ->
        case inside(space, path) do
          nil -> []
          name -> find(space, text, name)
        end
      end)

    said = "a search for \"#{String.slice(text, 0, 60)}\""

    {said,
     if(hits == [], do: {:error, "Nothing holds this text."}, else: {:ok, cut(hits, @hits)})}
  end

  defp look(%{"read" => path} = request, spaces) when is_binary(path) do
    from = if is_integer(request["from"]), do: max(request["from"], 1), else: 1

    case Enum.find_value(spaces, &file(&1, path)) do
      nil -> {path, nothing(path)}
      {name, real} -> lines(name, real, from)
    end
  end

  defp look(_request, _spaces), do: {"nothing", {:error, "Ontic does not know this request."}}

  defp nothing(path), do: {:error, "#{path} is not there, or it is not shown."}

  defp cut(lines, most) do
    {kept, more} = Enum.split(lines, most)
    kept = if more == [], do: kept, else: kept ++ ["(#{length(more)} more are left out)"]
    Enum.join(kept, "\n")
  end

  # The path under the root that `path` names, "." for the root, or nil when it lies outside.
  defp inside(%{root: root}, path) do
    full = Path.expand(path, root)

    cond do
      full == root -> "."
      Files.allowed?(full, [root]) -> Path.relative_to(full, root)
      true -> nil
    end
  end

  defp entries(space, folder) do
    prefix = if folder == ".", do: "", else: folder <> "/"

    for file <- space.files, String.starts_with?(file, prefix), uniq: true do
      case file |> String.replace_prefix(prefix, "") |> String.split("/", parts: 2) do
        [name] -> name
        [folder, _rest] -> folder <> "/"
      end
    end
    |> Enum.sort()
  end

  # The name and the real path of a file that may be shown, or nil. A link counts as the file it
  # leads to.
  defp file(%{root: root} = space, path) do
    with name when name != nil <- inside(space, path),
         {:ok, real} <- Files.realpath(Path.join(root, name)),
         true <- Files.allowed?(real, [root]),
         true <- Path.relative_to(real, root) in space.files,
         {:ok, %File.Stat{type: :regular}} <- Disk.stat(real) do
      {name, real}
    else
      _not_here -> nil
    end
  end

  defp lines(path, real, from) do
    with {:ok, content} <- Disk.read_bounded(real, @file_bytes),
         true <- String.valid?(content) and not String.contains?(content, <<0>>) do
      all = String.split(content, "\n")
      part = all |> Enum.drop(from - 1) |> Enum.take(@lines)
      last = from + length(part) - 1

      if part == [] do
        {path, {:error, "The file has only #{length(all)} lines."}}
      else
        said = "#{path}, lines #{from} to #{last}"
        {said, {:ok, Enum.join(["Lines #{from} to #{last} of #{length(all)}." | part], "\n")}}
      end
    else
      false -> {path, {:error, "This is no text file."}}
      {:error, why} -> {path, {:error, "Could not read it: #{Disk.format_error(why)}."}}
    end
  end

  defp find(space, text, name) do
    where = if space.git?, do: ~w(--untracked), else: ~w(--no-index)

    case git(space.root, ~w(grep -z -n -I -F -m 5) ++ where ++ ["-e", text, "--", name]) do
      {:ok, out} ->
        out
        |> String.split("\n", trim: true)
        |> Enum.flat_map(&hit/1)
        |> shown(space)

      _none ->
        []
    end
  end

  defp hit(line) do
    case Regex.run(~r/\A([^\0]+)\0(\d+)[\0:](.*)\z/s, line) do
      [_all, file, n, text] ->
        if String.valid?(text), do: [{file, n, String.slice(text, 0, @line_chars)}], else: []

      nil ->
        []
    end
  end

  defp shown(hits, space) do
    files = for {file, _n, _text} <- hits, uniq: true, do: file
    files = files |> Enum.take(@hits) |> Enum.filter(&file(space, &1)) |> MapSet.new()
    for {file, n, text} <- hits, file in files, do: "#{file}:#{n}: #{text}"
  end

  # A path of the model's is a path, never a pattern of git's.
  defp git(root, args) do
    clean = for {"GIT_" <> _ = key, _value} <- System.get_env(), do: {key, false}
    env = [{"LC_ALL", "C"}, {"GIT_LITERAL_PATHSPECS", "1"} | clean]

    with exe when is_binary(exe) <- System.find_executable("git"),
         {:ok, {out, code}} <-
           Cmd.run_group(exe, @git ++ args, cd: root, env: env, timeout: @git_ms) do
      cond do
        code == 0 -> {:ok, out}
        is_binary(out) and out =~ "not a git repository" -> :no_repository
        true -> :error
      end
    else
      _failed -> :error
    end
  end
end
