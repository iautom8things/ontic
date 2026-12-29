defmodule Ontic.Artifacts.Versions do
  @moduledoc """
  Which artifacts are one artifact made again, and which pages an agent wrote only for
  itself (ontic.artifacts.versions). Pure: `Ontic.Artifacts` folds its lists with it as it
  reads them, and `Ontic.Turns` asks `scratch?/1` before it links a page.

  A page is scratch when a plain write left it in a temporary, scratch or test fixture
  folder. Publishing or showing it gives it another provider, and linking it to the owner
  marks it `:linked`, so neither is scratch.

  Versions are always of one conversation. A later artifact is the next version of an
  earlier one when its name says so: `Plan (corrected)` after `Plan`, or `plan-v2.html`
  beside `plan.html`. Two artifacts with the same title and nothing more stay apart. A page
  shown twice with the same bytes, and the file a published page came from, are copies: they
  fold away and count as no version. Two charts of one data file are two charts.
  """

  @hosted Ontic.Artifacts.Capture.hosted()
  @temporary ["/tmp/", "/private/tmp/", "/var/tmp/", "/var/folders/", "/private/var/folders/"]
  @scratch_folder ~r{(?:^|/)(?:(?:[^/]*[-_.])?(?:tmp|temp|scratch|scratchpad)(?:[-_.][^/]*)?|fixtures|__snapshots__|node_modules|_build|playwright-report)/}i
  @file_name ~r{^(.*/)([^/]*?)(\.[^./]*)?$}s
  @revision "corrected|updated|revised|fixed|final|v\\d+|version \\d+|rev(?:ision)? ?\\d+"
  @revised_title Regex.compile!("^(.+?)\\s*\\((?:[^()]*\\s)?(?:#{@revision})\\)$", "iu")
  @revised_file Regex.compile!("^(.+?)[-_. ](?:#{@revision})$", "iu")

  @typedoc "An artifact's facts with its node's id, its domain, its conversation and when it was made."
  @type item :: %{
          required(:id) => String.t(),
          required(:domain) => atom(),
          required(:conversation) => term() | nil,
          required(:born) => DateTime.t(),
          required(:at) => DateTime.t(),
          required(:name) => String.t(),
          required(:provider) => String.t(),
          optional(atom()) => term()
        }

  @doc "Whether an artifact is a page its agent wrote for itself."
  @spec scratch?(map()) :: boolean()
  def scratch?(%{linked: true}), do: false

  def scratch?(%{provider: "file", content_type: "html", path: "/" <> _ = path}),
    do: scratch_path?(path)

  def scratch?(_artifact), do: false

  @doc "Whether a file lies in a temporary, scratch or test fixture folder."
  @spec scratch_path?(String.t()) :: boolean()
  def scratch_path?(path),
    do: String.starts_with?(path, @temporary) or path =~ @scratch_folder

  @doc """
  Those of `items` that share something another one of their conversation could be told by.
  No other item can fold, whichever of them are left out, so a reader's rule about what they
  may see is asked of these alone, and before `fold/1`. They need no `:at` yet.
  """
  @spec candidates([map()]) :: [map()]
  def candidates(items) do
    marked =
      for %{conversation: conversation} = item when conversation != nil <- items do
        {item, for(mark <- shared_marks(item), do: {item.domain, conversation, mark})}
      end

    shared = marked |> Enum.flat_map(&elem(&1, 1)) |> Enum.frequencies()
    for {item, marks} <- marked, Enum.any?(marks, &(shared[&1] > 1)), do: item
  end

  defp shared_marks(item) do
    {_again, own} = marks(item)

    name =
      cond do
        command_line?(item) -> [{:name, page_name(item)}]
        on_disk?(item) -> [{:name, Path.basename(item.path)}]
        true -> []
      end

    own ++ name
  end

  @doc """
  Folds `items` to one for each artifact. `hidden` holds the ids that stand behind another,
  and `versions` gives each id of an artifact with more than one version all of their ids, the
  one that stands for it first and then the newest first.
  """
  @spec fold([item()]) :: %{
          hidden: MapSet.t(String.t()),
          versions: %{String.t() => [String.t()]}
        }
  def fold(items) do
    items
    |> Enum.reject(&is_nil(&1.conversation))
    |> Enum.group_by(&{&1.domain, &1.conversation})
    |> Enum.reduce(%{hidden: MapSet.new(), versions: %{}}, fn
      {_conversation, items}, folded ->
        files = published_files(items)

        (items -- files)
        |> Enum.sort_by(&{DateTime.to_unix(&1.born, :microsecond), &1.id})
        |> series()
        |> Enum.reduce(fold_away(folded, files), &put/2)
    end)
  end

  defp put([_alone], folded), do: folded

  defp put(items, folded) do
    [_shown | older] = ranked = rank(items)
    folded = fold_away(folded, older)

    # Shown again with the same bytes, it is no other version.
    case Enum.uniq_by(ranked, &(sha(&1) || &1.id)) do
      [_one] ->
        folded

      versions ->
        ids = Enum.map(versions, & &1.id)
        %{folded | versions: Enum.into(ids, folded.versions, &{&1, ids})}
    end
  end

  defp fold_away(folded, behind),
    do: %{folded | hidden: Enum.into(behind, folded.hidden, & &1.id)}

  # The newest first. A plain file never stands for a page that is published.
  defp rank(items) do
    published? = Enum.any?(items, &(&1.provider in @hosted))

    items
    |> Enum.sort_by(& &1.at, {:desc, DateTime})
    |> Enum.sort_by(&(published? and &1.provider == "file"))
  end

  # The items of each artifact, from those of one conversation in the order they were made.
  defp series(items) do
    {series, _known} =
      Enum.reduce(items, {%{}, %{}}, fn item, {series, known} ->
        {again, own} = marks(item)
        first = Enum.find_value(again, item.id, &known[&1])

        {Map.update(series, first, [item], &[item | &1]),
         Enum.reduce(own, known, &Map.put(&2, &1, first))}
      end)

    Map.values(series)
  end

  # What finds the artifact an item is the next version of, and what later ones find it by.
  defp marks(item) do
    bytes = if sha = sha(item), do: [{:bytes, sha}], else: []
    {title_again, title} = title_marks(item)
    {file_again, file} = file_marks(item)
    {bytes ++ title_again ++ file_again, bytes ++ title ++ file}
  end

  defp title_marks(%{title: "" <> title}) do
    title = String.downcase(title)

    case String.ends_with?(title, ")") && Regex.run(@revised_title, title) do
      [_, base] -> {[{:title, base}], [{:title, base}]}
      _unmarked -> {[], [{:title, title}]}
    end
  end

  defp title_marks(_untitled), do: {[], []}

  defp file_marks(%{path: "/" <> _ = path}) do
    [_, folder, name | ext] = Regex.run(@file_name, path)

    case Regex.run(@revised_file, name) do
      [_, base] -> {[{:file, folder, base, ext}], [{:file, folder, base, ext}]}
      nil -> {[], [{:file, folder, name, ext}]}
    end
  end

  defp file_marks(_nowhere), do: {[], []}

  # A chart's file is its data, which other charts draw too.
  defp sha(%{provider: "chart"}), do: nil
  defp sha(%{sha256: sha}), do: sha
  defp sha(_item), do: nil

  # The files whose page is published. A page names its file by its path. One the command
  # line published from a relative path was stored with the file's name for a title and
  # nothing else, so it is that of the one file with the name written before it.
  defp published_files(items) do
    paths =
      for %{provider: p, path: "/" <> _ = path} when p in @hosted <- items,
          into: MapSet.new(),
          do: path

    {own, others} = items |> Enum.filter(&on_disk?/1) |> Enum.split_with(&(&1.path in paths))
    named = Enum.group_by(others, &Path.basename(&1.path))
    pages = items |> Enum.filter(&command_line?/1) |> Enum.group_by(&page_name/1)

    guessed =
      for {name, [page]} <- pages,
          [file] <- [
            Enum.reject(named[name] || [], &(DateTime.compare(&1.born, page.born) == :gt))
          ],
          do: file

    own ++ guessed
  end

  defp on_disk?(%{provider: p, path: "/" <> _}), do: p in ["file", "field_note"]
  defp on_disk?(_item), do: false

  # Exoterm's server answers a publish with a version. Its command line prints a link alone.
  defp command_line?(%{provider: "exoterm"} = page),
    do:
      page[:path] == nil and page[:version] == nil and
        Path.extname(page_name(page)) in [".html", ".htm", ".md", ".markdown"]

  defp command_line?(_item), do: false

  defp page_name(page), do: page[:title] || page.name
end
