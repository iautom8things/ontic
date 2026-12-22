defmodule Ontic.HostCatalog.Skills do
  @moduledoc """
  The shared skills in the profile manager's llms/skills, read for
  `Ontic.HostCatalog`.

  A skill is a folder `<name>/SKILL.md`, and the scan reads only the first
  4 KiB of that file for its frontmatter's `name` and `description`. It
  skips names that start with a dot (.trash among them), the plugins and
  synced folders, files at the root (the folder's own notes) and folders
  with no SKILL.md, such as a retired skill's emptied folder.

  Each skill keeps the folder it resolves to (`path`; a broken link keeps
  the link's own path) and whether its frontmatter sets
  `disable-model-invocation: true` (`manual?`), so it runs only when
  someone types it.

  A skill whose folder is a symlink is flagged: `:broken` when the link
  points at nothing, `:worktree` when it points outside the checkout that
  holds the skills folder, which is where a worktree's copy lives and can
  vanish with it.
  """

  @skip ~w(plugins synced)
  @head 4_096

  @type skill :: %{
          name: String.t(),
          description: String.t() | nil,
          path: Path.t(),
          manual?: boolean(),
          link: nil | :broken | :worktree
        }

  @doc "The skills under `root`, in name order, reading through `io`."
  @spec scan(Path.t(), Ontic.HostCatalog.io()) :: {:ok, [skill()]} | {:error, term()}
  def scan(root, io) do
    with {:ok, names} <- io.(root, fn -> :prim_file.list_dir(root) end) do
      checkout = root |> Path.dirname() |> Path.dirname()

      skills =
        names
        |> Enum.map(&IO.chardata_to_string/1)
        |> Enum.reject(&skip?/1)
        |> Enum.sort()
        |> Enum.flat_map(&entry(root, checkout, &1, io))

      {:ok, skills}
    end
  end

  defp skip?("." <> _hidden), do: true
  defp skip?(name), do: name in @skip

  defp entry(root, checkout, name, io) do
    path = Path.join(root, name)

    case io.(path, fn -> :prim_file.read_link_info(path) end) do
      {:ok, info} when elem(info, 2) == :directory ->
        skill(name, path, nil, io)

      {:ok, info} when elem(info, 2) == :symlink ->
        linked(name, path, checkout, io)

      _file_or_gone ->
        []
    end
  end

  defp linked(name, path, checkout, io) do
    with {:ok, target} <- io.(path, fn -> :prim_file.read_link(path) end),
         target = target |> IO.chardata_to_string() |> Path.expand(Path.dirname(path)),
         {:ok, info} when elem(info, 2) == :directory <-
           io.(target, fn -> :prim_file.read_file_info(target) end) do
      link = if inside?(target, checkout), do: nil, else: :worktree
      skill(name, target, link, io)
    else
      {:ok, _not_a_folder} ->
        []

      {:error, :enoent} ->
        [%{name: name, description: nil, path: path, manual?: false, link: :broken}]

      _unreadable ->
        []
    end
  end

  defp inside?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")

  defp skill(name, dir, link, io) do
    case Ontic.HostCatalog.read_head(Path.join(dir, "SKILL.md"), @head, io) do
      {:ok, head} ->
        case frontmatter(head) do
          %{"name" => _} = fields ->
            [
              %{
                name: name,
                description: fields["description"],
                path: dir,
                manual?: fields["disable-model-invocation"] == "true",
                link: link
              }
            ]

          _none ->
            []
        end

      {:error, _} ->
        []
    end
  end

  @doc """
  The `name`, `description` and `disable-model-invocation` in a SKILL.md
  head's frontmatter, or nil when the head does not open with one. A head
  cut inside the frontmatter keeps the lines it holds whole.
  """
  @spec frontmatter(binary()) :: %{String.t() => String.t()} | nil
  def frontmatter(head) do
    case String.replace(head, "\r\n", "\n") do
      "---\n" <> rest -> rest |> lines() |> fields(%{})
      _none -> nil
    end
  end

  defp lines(rest) do
    case String.split(rest, ~r/^---[ \t]*$/m, parts: 2) do
      [inside, _after] ->
        String.split(inside, "\n")

      [cut] ->
        # No closing line in the head: the last line may be cut.
        cut |> String.split("\n") |> Enum.drop(-1)
    end
  end

  defp fields([], acc), do: acc

  defp fields([line | rest], acc) do
    case Regex.run(~r/\A(name|description|disable-model-invocation):\s*(.*)\z/, line) do
      [_, key, value] when value in [">", ">-", "|", "|-", ""] ->
        {block, rest} = Enum.split_while(rest, &(&1 == "" or String.starts_with?(&1, " ")))
        text = block |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.join(" ")
        fields(rest, put(acc, key, text))

      [_, key, value] ->
        fields(rest, put(acc, key, unquote_value(String.trim(value))))

      nil ->
        fields(rest, acc)
    end
  end

  defp put(acc, _key, ""), do: acc
  defp put(acc, key, value), do: Map.put_new(acc, key, value)

  defp unquote_value(~s(") <> _ = value),
    do: value |> String.trim(~s(")) |> String.replace(~s(\\"), ~s("))

  defp unquote_value("'" <> _ = value), do: value |> String.trim("'") |> String.replace("''", "'")
  defp unquote_value(value), do: value
end
