defmodule OnticWeb.EvidenceSource do
  @moduledoc "Resolve a turn's sources from the page cache. Only excerpt/2 touches disk."
  alias Ontic.{Files, Paths}
  alias Ontic.Tools.Thread
  alias OnticWeb.{Entities, Markdown}
  alias OnticWeb.ThreadLive.Entries

  @doc "The item of `items` that a page names by `index`, as `rows/2` counts them."
  @spec at([map()], term()) :: map() | nil
  def at(items, index) when is_binary(index) and byte_size(index) <= 8 do
    with {i, ""} when i > 0 <- Integer.parse(index) do
      Enum.find_value(counted(items), fn {item, position} -> if position == i, do: item end)
    else
      _none -> nil
    end
  end

  def at(_items, _index), do: nil

  @doc "`items`, each with the number a page names it by."
  @spec counted([map()]) :: [{map(), pos_integer()}]
  def counted(items) do
    for {item, i} <- Enum.with_index(items, 1), do: {item, Map.get(item, :source_index, i)}
  end

  def rows(items, assigns) do
    items
    |> counted()
    |> Enum.filter(fn {item, _} -> item.ref =~ ~r/[\p{L}\p{N}]/u end)
    |> Enum.map(fn {item, i} ->
      {label, target} = link(item.ref)
      action = action(target, assigns) || there(item)

      %{
        id: "evidence-item-#{i}",
        index: i,
        ref: item.ref,
        label: label,
        what: item.what,
        action: action
      }
    end)
    |> Enum.reject(&(&1.action == :hidden))
    |> Enum.split_with(&(&1.action != nil))
  end

  @doc "The things `items` name by a page or an id, as `OnticWeb.Entities.resolve/2` takes them."
  @spec names([map()]) :: [Entities.key()]
  def names(items) do
    for item <- items, {_label, target} = link(item.ref), uniq: true, do: named(target)
  end

  @doc "The tickets `items` name, as the boards are asked for them."
  @spec tickets([map()]) :: [Markdown.ticket_key()]
  def tickets(items) do
    for item <- items,
        {_label, target} = link(item.ref),
        key <- Markdown.ticket_keys(target),
        key == ticket_key(target),
        uniq: true,
        do: key
  end

  defp named(target), do: Markdown.internal(target) || {:uuid, target}
  defp ticket_key(target), do: Markdown.issue_key(target) || target

  defp link(ref) do
    case Regex.run(~r/^\[([^\]]+)\]\((.+)\)$/, ref) do
      [_, label, target] -> {label, target}
      _ -> {ref, ref}
    end
  end

  defp action(target, a) do
    refs = Enum.filter(Entries.refs(target), &a.facts[&1])
    ticket_key = ticket_key(target)
    {kind, key} = named(target)

    entity = Entities.lookup(a.links, kind, key, a.domain_focus)

    cond do
      entity == :hidden -> :hidden
      refs != [] -> {:facts, refs}
      is_map(entity) -> {:entity, entity}
      ticket = a.tickets[ticket_key] -> {:ticket, Markdown.ticket_id(ticket_key), ticket}
      is_tuple(ticket_key) -> nil
      external?(target) -> {:external, target}
      file = file(target, a) -> {:file, file}
      true -> nil
    end
  end

  # A file of a linked machine, which said that it shows it.
  defp there(%{file: "" <> name}), do: {:file, %{name: name}}
  defp there(_item), do: nil

  defp external?(target) do
    case URI.new(target) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        true

      _ ->
        false
    end
  end

  def preview(%{remote: nil} = assigns, item) do
    {_, target} = link(item.ref)
    file(target, assigns)
  end

  def preview(_, _), do: nil

  defp file(target, %{remote: nil, thread: %{project: project}, domain_focus: focus}) do
    with path when is_binary(path) <- local(target),
         true <- String.valid?(path),
         [_, name, line] <-
           Regex.run(~r/^(.+?)(?:(?::|#L)([1-9]\d{0,8})(?:-L?\d+)?)?$/, path, capture: [0, 1, 2]),
         true <- Path.extname(name) != "" and not String.ends_with?(name, "/"),
         false <- String.contains?(name, ["\0", "\n", ":", "?", "#"]) or ".." in Path.split(name),
         true <- visible?(project, focus),
         dir = project && project.workdir,
         true <- Path.type(name) == :absolute or (is_binary(dir) and Path.type(dir) == :absolute),
         full = Path.expand(name, dir || "/"),
         true <- allowed?(full, project, &Function.identity/1),
         false <- Thread.secret_name?(full) do
      %{
        path: full,
        name: Path.basename(name),
        from: if(line == "", do: 1, else: String.to_integer(line))
      }
    else
      _ -> nil
    end
  end

  defp file(_, _), do: nil

  defp allowed?(path, project, resolve) do
    paths = Paths.roots()
    roots = %{paths | uploads: resolve.(paths.uploads)}
    workdir = project && project.workdir

    if Files.allowed?(path, [roots.uploads]) do
      match?(%{slug: slug} when is_binary(slug), project) and
        Files.allowed?(path, [Paths.project_dir(roots, :uploads, project.slug)])
    else
      Files.allowed?(path, for("/" <> _ = dir <- [workdir, roots.vault], do: resolve.(dir)))
    end
  end

  defp visible?(nil, _), do: true

  defp visible?(project, focus) do
    project.domain
    |> OnticWeb.DomainFocus.project_domain(project.space_id, focus)
    |> OnticWeb.DomainFocus.matches?(focus)
  end

  defp local("file:///" <> rest), do: URI.decode("/" <> rest)
  defp local(target), do: target

  defp resolved(path) do
    case Files.realpath(path) do
      {:ok, real} -> real
      _ -> path
    end
  end

  def excerpt(file, project) do
    with false <- Thread.secret?(file.path),
         {:ok, real} <- Files.realpath(file.path),
         true <- allowed?(real, project, &resolved/1),
         false <- Thread.secret?(real) do
      Thread.excerpt(real, file.from, file.from + 39)
    else
      _ -> {:error, "Preview unavailable."}
    end
  end
end
