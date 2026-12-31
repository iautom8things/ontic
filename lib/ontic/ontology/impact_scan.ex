defmodule Ontic.Ontology.ImpactScan do
  @moduledoc "Read-only review of a superseded decision, requested from the Decisions tab."
  import Ecto.Query
  alias Ontic.{Repo, Secrets}
  alias Ontic.Ontology.{Resolver, RuntimeBinding}
  alias Ontic.Bw.Store
  alias OnticWeb.Peer.Scope

  def changes(%{current: current, history: history}) do
    for old <- history,
        old.subject.kind_key == "decision",
        is_binary(old.value),
        new <- current,
        old.replaced_by_id == new.id,
        new.review == :confirmed,
        is_binary(new.value),
        old.value != new.value,
        into: %{},
        do: {new.ref, {old, new}}
  end

  @doc """
  What the decision `ref` of `project` changes and what still follows the one it replaced. `only`
  is the one domain of a link: what such a link may not see is left out with no word about it.
  """
  def run(project, ref, only \\ nil) do
    with {old, new} <- changes(Resolver.agreements(project, only))[ref] do
      before = words(old.value)
      now = words(new.value)
      removed = before -- now
      added = now -- before

      terms =
        (removed ++ added ++ before)
        |> Enum.uniq()
        |> Enum.sort_by(&String.length/1, :desc)
        |> Enum.take(4)

      sources =
        documents(project.workdir, only) ++
          tickets(project, only) ++ threads(project, terms, only)

      {missing, texts} = Enum.split_with(sources, &is_binary/1)

      hits =
        for {source, text} <- texts,
            {line, passage} <- paragraphs(text),
            stale?(words(passage), before, now, removed, added),
            uniq: true,
            do: {source, line, passage}

      {shown, hidden} =
        hits
        |> Enum.take(40)
        |> Enum.split_with(fn {_, _, passage} ->
          Secrets.screen(passage) == :clean
        end)

      gaps = missing ++ Enum.map(hidden, &elem(&1, 0))
      gaps = if length(hits) > 40, do: ["More than 40 possible matches" | gaps], else: gaps

      %{
        will: bindings(project, old, new, only),
        may: shown,
        missing: Enum.uniq(gaps),
        reason:
          "These passages appear to follow “#{old.value}”. The current decision says “#{new.value}”."
      }
    end
  end

  defp bindings(project, old, new, only) do
    bound =
      Repo.all(
        from b in RuntimeBinding,
          where:
            b.project_id == ^project.id and b.blocked and
              not is_nil(fragment("? -> ?", b.revisions, type(^new.ref, :string))),
          select: {b.operation, b.operation_id}
      )

    Enum.map(bound, fn {kind, id} -> "#{kind} #{id} is blocked" end) ++
      Enum.map(Resolver.dependents(project, old.id, only), fn {_, name} ->
        "#{name} needs review"
      end)
  end

  defp words(text) do
    Regex.scan(~r/[\p{L}\p{N}]+/u, String.downcase(text))
    |> List.flatten()
    |> Enum.reject(&(&1 in ~w(a an the to of is in on for and)))
    |> Enum.uniq()
  end

  # Require the old choice and its context. A comparison mentioning both choices
  # or a passage negating the old instruction is not a contradiction.
  defp stale?(words, before, now, removed, added) do
    old_hits = length(before) - length(before -- words)

    old_hits > 0 and old_hits * 3 >= length(before) * 2 and
      (removed == [] or length(removed -- words) < length(removed)) and
      (added == [] or added -- words != []) and
      (now -- words != [] or added == []) and
      Enum.all?(~w(not never no), fn neg -> neg in before == neg in words end)
  end

  defp paragraphs(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.chunk_by(fn {line, _} -> String.trim(line) == "" end)
    |> Enum.reject(fn [{line, _} | _] -> String.trim(line) == "" end)
    |> Enum.map(fn [{_, n} | _] = lines -> {n, Enum.map_join(lines, "\n", &elem(&1, 0))} end)
  end

  defp documents(root, only) do
    if root == nil or Scope.folder?(only, root), do: documents(root), else: []
  end

  defp documents(nil), do: ["No repository folder"]

  defp documents(root) do
    case File.lstat(root) do
      {:ok, %{type: :directory}} ->
        sources = walk(root, "", 0) |> Enum.take(501)

        if length(sources) > 500,
          do: ["Repository files beyond the first 500" | Enum.take(sources, 500)],
          else: sources

      _ ->
        [root]
    end
  end

  defp walk(_, rel, depth) when depth > 12, do: [rel]

  defp walk(root, rel, depth) do
    case File.ls(Path.join(root, rel)) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Stream.flat_map(fn entry ->
          name = if rel == "", do: entry, else: Path.join(rel, entry)
          file = Path.join(root, name)

          cond do
            depth == 0 and entry not in ~w(docs spec specs .spec) and not doc?(entry) ->
              []

            String.starts_with?(entry, ".") and entry != ".spec" ->
              []

            true ->
              case File.lstat(file) do
                {:ok, %{type: :directory}} ->
                  walk(root, name, depth + 1)

                {:ok, %{type: :regular, size: size}} when size <= 524_288 ->
                  if doc?(entry), do: read(file, name), else: []

                _ ->
                  [name]
              end
          end
        end)

      _ ->
        [Path.join(root, rel)]
    end
  end

  defp doc?(file), do: Path.extname(file) in ~w(.md .mdx .rst .txt .adoc)

  defp read(file, name) do
    with false <- Ontic.Tools.Thread.secret?(file),
         {:ok, text} <- File.read(file),
         true <- String.valid?(text) do
      [{name, text}]
    else
      _ -> [name]
    end
  end

  # The tickets of an opened project do not go along with its facts.
  defp tickets(_project, {:opened, _domain}), do: []

  defp tickets(%{workdir: root, domain: domain}, _only) do
    with %{state: :ready, domain: ^domain} <- root && Store.board(root) do
      for t <- Store.list_tickets(root),
          t["status"] != "closed",
          do: {"Ticket " <> t["id"], Enum.join([t["title"], t["description"]], "\n\n")}
    else
      _ -> ["Beadwork board"]
    end
  end

  defp threads(project, terms, only) do
    sessions =
      Repo.all(
        from s in Ontic.Sessions.Session,
          where:
            s.project_id == ^project.id and s.domain == ^project.domain and
              s.kind in [:chat, :worker],
          order_by: [desc: s.inserted_at],
          limit: 21
      )

    sessions = Scope.known(:session, sessions, only)

    skipped = if length(sessions) > 20, do: ["Older conversations"], else: []
    skipped ++ Enum.flat_map(Enum.take(sessions, 20), &search(&1, terms))
  end

  defp search(session, terms) do
    name = "Conversation #{session.thread_id || session.id}"

    if session.pointer do
      Enum.flat_map(terms, fn term ->
        result =
          Ontic.Harness.History.Search.run(
            &OnticWeb.ThreadLive.Thread.window(session, &1, nil),
            term,
            max: 10,
            budget_ms: 100
          )

        hits = Enum.map(result.matches, &{name <> " · " <> &1.entry_dom_id, &1.snippet})
        if result.more?, do: [name | hits], else: hits
      end)
    else
      [name]
    end
  rescue
    _ -> ["Conversation #{session.id}"]
  end
end
