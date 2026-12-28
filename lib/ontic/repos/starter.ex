defmodule Ontic.Repos.Starter do
  @moduledoc "Attach one catalog checkout and offer evidence from its selected commit."
  import Ecto.Query, only: [from: 2]
  alias Ontic.{Bw, Ontology, Repo, Repos, Secrets}
  alias Ontic.Bw.Provision
  alias Ontic.Projects.{BoardLinks, Lead, Project}

  @doc """
  Tracks the repo of a catalog `entry` as a project, attaches its local board
  and answers the project with up to 3 decisions to offer. An error is the real
  reason: a stale entry, no commit, the project already in that folder, or
  what `Provision.ensure/3` said.
  """
  def add(%{repo_key: key, path: path, domain: domain} = entry) do
    current = if entry[:selected?], do: Repos.Catalog.selected(path), else: Repos.by_key(key)

    with %{path: ^path, domain: ^domain, repo_key: ^key} <- current,
         :ok <- Bw.CLI.check_bundle(),
         {:commit, {:ok, commit}} <-
           {:commit, Provision.git(path, ~w(rev-parse --verify HEAD^{commit}))},
         {:ok, %{domain: ^domain, workdir: ^path} = project} <-
           Repos.ensure_project(:owner, key, entry: entry),
         {:ok, board} <- Provision.ensure(path, prefix(entry.basename), project.id),
         {:ok, _} <- Bw.add_board_path(:owner, board, domain, watch_on_home: false),
         {:ok, _} <- BoardLinks.link(project, board),
         {:ok, _} <-
           confirm(
             project,
             %{
               subject_id: project.repo_node_id,
               predicate: "belongs_to",
               object_id: project.node_id
             },
             %{
               kind: :manual,
               locator: %{"repo" => key, "project" => project.id},
               title: "Added repo and local board"
             }
           ) do
      Bw.Store.warm()
      # Without one the project stands too, and its page offers the chat that makes it.
      _ = Lead.ensure(:owner, project)
      {:ok, project, suggestions(path, commit)}
    else
      {:error, _reason} = error -> error
      {:commit, {:error, :git_unavailable} = error} -> error
      {:commit, _failed} -> {:error, :no_commit}
      {:ok, %Project{} = project} -> {:error, {:tracked_elsewhere, project}}
      _moved -> {:error, :stale_repo}
    end
  end

  def confirmed?(%{repo_node_id: repo, node_id: project} = p)
      when is_binary(repo) and is_binary(project), do: Repo.exists?(confirmation(p))

  def confirmed?(_), do: false

  defp confirmation(project) do
    from f in Ontology.Fact,
      where:
        f.subject_id == ^project.repo_node_id and f.predicate == "belongs_to" and
          f.object_node_id == ^project.node_id and f.review in [:confirmed, :corrected] and
          is_nil(f.retired_at) and f.status != :replaced
  end

  def pr_confirmation(%{repo_key: key, repo_node_id: repo, node_id: node} = project, slug)
      when is_binary(key) and is_binary(slug) and is_binary(repo) and is_binary(node) do
    if String.downcase(key) == String.downcase(slug), do: Repo.one(pr_link(project))
  end

  def pr_confirmation(_, _), do: nil

  defp pr_link(project) do
    key = String.downcase(project.repo_key)

    from f in confirmation(project),
      join: n in Ontology.Node,
      on: n.id == f.subject_id,
      where:
        f.project_id == ^project.id and n.kind_key == "repo" and is_nil(n.retired_at) and
          n.domain == ^project.domain and fragment("lower(?->>'repo_key')", n.props) == ^key,
      select: f.id
  end

  def lock_pr_confirmation(project, id) when is_binary(id) do
    # Never wait on a fact or node writer while holding the project. Oban retries a busy link.
    Repo.one(from f in pr_link(project), where: f.id == ^id, lock: "FOR SHARE SKIP LOCKED") == id
  end

  defp prefix(name) do
    case name |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "") |> String.slice(0, 8) do
      "" -> "repo"
      prefix -> prefix
    end
  end

  def suggestions(repo, commit) do
    with {:ok, files} <-
           Provision.git(repo, [
             "ls-tree",
             "-r",
             "--name-only",
             commit,
             "--",
             ".spec",
             "docs/decisions",
             "decisions",
             "README.md",
             "README"
           ]) do
      files
      |> String.split("\n")
      |> Enum.filter(&Regex.match?(~r{\A(?:[\w./-]+\.md|README)\z}, &1))
      |> Enum.sort_by(&priority/1)
      |> Enum.take(12)
      |> Stream.map(&candidate(repo, commit, &1))
      |> Stream.reject(&is_nil/1)
      |> Enum.take(3)
    else
      _ -> []
    end
  end

  defp priority(file) do
    cond do
      String.contains?(file, "decisions/") -> 0
      String.starts_with?(file, "README") -> 1
      true -> 2
    end
  end

  defp candidate(repo, commit, file) do
    object = commit <> ":" <> file

    with {:ok, size} <- Provision.git(repo, ["cat-file", "-s", object]),
         {bytes, ""} when bytes <= 131_072 <- Integer.parse(size),
         {:ok, body} <- Provision.git(repo, ["cat-file", "blob", object]),
         true <- String.valid?(body) do
      body
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.find_value(fn {raw, line} ->
        text = String.trim(raw)

        if byte_size(text) in 12..420 and Ontology.FactSource.cap(text) == text and
             Regex.match?(
               ~r/^(?:[-*] )?(?:[A-Za-z].*\b(?:use[sd]?|chose|decided|must|will|requires?|prefer|runs?|ships?|stores?)\b|(?:Use|Decision:|Always|Never) )/i,
               text
             ) and Secrets.screen(text) == :clean do
          %{commit: commit, file: file, line: line, text: text}
        end
      end)
    else
      _ -> nil
    end
  end

  def keep(project, candidate, text) do
    source = "#{candidate.file}:#{candidate.line} @ #{candidate.commit}"

    evidence = %{
      kind: :manual,
      title: source,
      excerpt: candidate.text,
      locator: %{
        "project" => project.id,
        "repo" => project.repo_key,
        "commit" => candidate.commit,
        "file" => candidate.file,
        "line" => candidate.line
      }
    }

    text = String.trim(text)

    if byte_size(text) in 1..1000 and Secrets.screen(text) == :clean do
      Repo.transact(fn ->
        with {:ok, %{project_id: id} = node} when id == project.id <-
               Ontology.create_node(
                 :owner,
                 %{
                   kind: "decision",
                   name: "#{project.slug} / #{source}",
                   domain: project.domain,
                   project_id: project.id
                 }
               ) do
          confirm(project, %{subject_id: node.id, predicate: "note", value: text}, evidence)
        else
          _ -> {:error, :invalid_decision}
        end
      end)
    else
      {:error, :invalid_decision}
    end
  end

  defp confirm(project, attrs, source) do
    with {:ok, %{fact: fact}} <-
           Ontology.assert(
             :owner,
             Map.merge(attrs, %{project_id: project.id, sources: [source]})
           ) do
      Ontology.confirm(:owner, fact.id)
    end
  end
end
