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
  beside `plan.html`. Two artifacts with the same title and nothing more stay apart. One
  shown twice with the same bytes, and the file a published page came from, are copies: they
  fold away and count as no version.
  """

  @hosted Ontic.Artifacts.Capture.hosted()
  @temporary ["/tmp/", "/private/tmp/", "/var/tmp/", "/var/folders/", "/private/var/folders/"]
  @scratch_folder ~r/^(?:.*[-_.])?(?:tmp|temp|scratch|scratchpad)(?:[-_.].*)?$/i
  @built ~w(fixtures __snapshots__ node_modules _build playwright-report)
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
  def scratch_path?(path) do
    String.starts_with?(path, @temporary) or
      path
      |> Path.dirname()
      |> Path.split()
      |> Enum.any?(&(&1 in @built or &1 =~ @scratch_folder))
  end

  @doc """
  Folds `items` to one for each artifact. `hidden` holds the ids that stand behind another,
  `versions` gives each id of an artifact with more than one version all of their ids, the
  one that stands for it first and then the newest first, and `joined` holds every id that
  was folded with another.
  """
  @spec fold([item()]) :: %{
          hidden: MapSet.t(String.t()),
          joined: MapSet.t(String.t()),
          versions: %{String.t() => [String.t()]}
        }
  def fold(items) do
    items
    |> Enum.reject(&is_nil(&1.conversation))
    |> Enum.group_by(&{&1.domain, &1.conversation})
    |> Enum.reduce(%{hidden: MapSet.new(), joined: MapSet.new(), versions: %{}}, fn
      {_conversation, items}, folded ->
        pairs = published_files(items)
        files = Enum.map(pairs, &elem(&1, 1))
        pages = Enum.map(pairs, &elem(&1, 0))

        (items -- files)
        |> Enum.sort_by(&{DateTime.to_unix(&1.born, :microsecond), &1.id})
        |> series()
        |> Enum.reduce(fold_away(folded, pages, files), &put/2)
    end)
  end

  defp put([_alone], folded), do: folded

  defp put(items, folded) do
    [shown | older] = ranked = rank(items)
    folded = fold_away(folded, [shown], older)

    # Shown again with the same bytes, it is no other version.
    case Enum.uniq_by(ranked, &(sha(&1) || &1.id)) do
      [_one] ->
        folded

      versions ->
        ids = Enum.map(versions, & &1.id)
        %{folded | versions: Enum.into(ids, folded.versions, &{&1, ids})}
    end
  end

  defp fold_away(folded, shown, behind) do
    %{
      folded
      | hidden: Enum.into(behind, folded.hidden, & &1.id),
        joined: Enum.into(shown ++ behind, folded.joined, & &1.id)
    }
  end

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
    title = title |> String.split() |> Enum.join(" ") |> String.downcase()

    case Regex.run(@revised_title, title) do
      [_, base] -> {[{:title, base}], [{:title, base}]}
      nil -> {[], [{:title, title}]}
    end
  end

  defp title_marks(_untitled), do: {[], []}

  defp file_marks(%{path: "/" <> _ = path}) do
    ext = Path.extname(path)
    file = &{:file, Path.dirname(path), &1, ext}
    name = Path.basename(path, ext)

    case Regex.run(@revised_file, name) do
      [_, base] -> {[file.(base)], [file.(base)]}
      nil -> {[], [file.(name)]}
    end
  end

  defp file_marks(_nowhere), do: {[], []}

  defp sha(%{source: %{"sha256" => "" <> sha}}), do: sha
  defp sha(_item), do: nil

  # A page the CLI published from a relative path was stored with the file's name alone. When
  # one file and one page of the conversation have that name, they are one: `{page, file}`.
  defp published_files(items) do
    files =
      for(%{provider: "file", path: "/" <> _} = item <- items, do: item)
      |> Enum.group_by(&Path.basename(&1.path))

    pages =
      for(
        %{provider: p} = item when p in @hosted and not is_map_key(item, :path) <- items,
        do: item
      )
      |> Enum.group_by(&(&1[:title] || &1.name))

    for {name, [page]} <- pages, [file] <- [files[name]], do: {page, file}
  end
end
