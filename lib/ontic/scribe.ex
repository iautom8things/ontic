defmodule Ontic.Scribe do
  @moduledoc """
  Reads one project source at a time. Automatic reads keep only the revision and digest.
  An explicit read opens a proposal. Only the owner can request a model to select a line when
  the deterministic reader has no match.
  """
  import Ecto.Query, only: [from: 2]
  alias Ontic.{House, Ledger, Pending, Repo, Secrets}
  alias Ontic.Ontology.{FactSource, Source}
  alias Ontic.Projects.Project
  alias Ontic.Repos.Starter
  alias Ontic.Scribe.{Event, Proposal, Reader}

  @actor {:system, :scribe}

  def index(project_id, kind, locator), do: index(project_id, kind, locator, false)

  @doc "Explicit, one-source consent for the configured restricted model."
  def extract(:owner, project_id, kind, locator),
    do: index(project_id, kind, locator, true)

  def extract(_, _, _, _), do: {:error, :owner_only}

  defp index(project_id, kind, locator, consent) do
    with {:ok, id} <- Ecto.UUID.cast(project_id),
         %Project{} = project <- Repo.get(Project, id) do
      propose(project, kind, locator, consent, :manual)
    else
      _ -> :skipped
    end
  end

  def index_worker_pr(project, number, link) when is_binary(link) do
    propose(project, :github_pull_request, %{"number" => number}, false, link)
  end

  defp propose(project, kind, locator, consent, link) do
    with {:ok, event, lines} <- read(project, kind, locator),
         nil <- existing(event, link) do
      if link == :manual do
        case choose(project, kind, lines, consent) do
          {text, line} ->
            if valid?(text), do: store(event, text, line, project, link), else: :skipped

          _ ->
            :skipped
        end
      else
        store(event, nil, nil, project, link)
      end
    else
      %Proposal{} = p -> {:ok, p}
      %Event{} = event -> {:ok, event}
      {:error, _} = error -> error
      _ -> :skipped
    end
  end

  defp read(project, kind, locator) do
    with {:ok, repo, revision, body} <- Reader.read(project, kind, locator),
         loc =
           Map.merge(locator, %{
             "repo" => repo,
             "revision" => revision,
             "domain" => to_string(project.domain)
           }),
         :clean <- Secrets.screen(Source.locator_key(loc)) do
      digest = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
      event = %{project_id: project.id, kind: kind, locator: loc, digest: digest}
      {:ok, event, String.split(body, "\n") |> Enum.with_index(1)}
    else
      _ -> {:error, :unavailable_evidence}
    end
  end

  defp choose(project, kind, lines, consent) do
    Enum.find(lines, fn {text, _} ->
      valid?(text) and decision?(kind, text)
    end) || (consent && kind != :truth_snapshot && select_line(project, lines))
  end

  defp decision?(:truth_snapshot, text) do
    case Jason.decode(text) do
      {:ok, %{"predicate" => "note", "value" => value}} when is_binary(value) ->
        valid?(value) and Secrets.screen(value) == :clean

      _ ->
        false
    end
  end

  defp decision?(_, text), do: Regex.match?(~r/\A(?:[-*] )?Decision: \S.+/i, text)

  defp valid?(text),
    do:
      byte_size(text) in 1..1120 and FactSource.cap(text) == text and
        String.trim(text) != "" and not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, text)

  defp select_line(project, lines) do
    candidates = Enum.take(lines, 100) |> Enum.filter(fn {text, _} -> valid?(text) end)

    with [_ | _] <- candidates, {:ok, line} <- House.select_line(project, candidates) do
      line
    else
      _ -> nil
    end
  end

  defp existing(attrs, link) do
    case Repo.get_by(Event, attrs) do
      nil -> nil
      event when link == :manual -> Repo.get_by(Proposal, event_id: event.id)
      event -> event
    end
  end

  defp store(attrs, text, line, project, link) do
    reason =
      if link == :manual, do: "Proposed a project note", else: "Read a pull request"

    Ledger.transact(@actor, reason, fn _ ->
      Repo.advisory_lock!("scribe:#{attrs.project_id}:#{attrs.digest}")

      with ^project <- locked_project(project.id),
           true <- link == :manual or Starter.lock_pr_confirmation(project, link),
           nil <- existing(attrs, link) do
        event = Repo.get_by(Event, attrs) || Repo.insert!(struct!(Event, attrs))

        if link == :manual do
          open_review(event, text, line, project)
        else
          {:ok, event}
        end
      else
        %Proposal{} -> {:error, :duplicate}
        %Event{} -> {:error, :duplicate}
        _ -> {:error, :stale_evidence}
      end
    end)
    |> case do
      {:ok, {_, result}} -> {:ok, result}
      {:error, :duplicate} -> {:ok, existing(attrs, link)}
      error -> error
    end
  end

  defp open_review(event, text, line, project) do
    id = Ecto.UUID.generate(version: 7)

    item =
      Pending.open!(@actor, %{
        kind: :proposal,
        project_id: event.project_id,
        offers: ["approve"],
        summary: Proposal.value(event.kind, text),
        refs: %{
          "scribe_proposal" => id,
          "source" => title(event, line),
          "project" => project.name
        }
      })

    {:ok,
     Repo.insert!(%Proposal{
       id: id,
       project_id: event.project_id,
       event_id: event.id,
       item_id: item.id,
       excerpt: text,
       line: line
     })}
  end

  defp title(event, line) do
    loc = event.locator
    ref = loc["file"] || loc["review"] || loc["number"] || String.slice(loc["revision"], 0, 8)
    "#{Source.label(event.kind)} #{ref}, line #{line}"
  end

  defp locked_project(id) do
    Repo.one(from p in Project, where: p.id == ^id, lock: "FOR SHARE")
  end

  @doc false
  def lock_review(project, item) do
    with :ok <- Pending.lock_open(item),
         ^item <- Pending.get(item.id),
         ^project <- locked_project(project.id) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :stale_evidence}
    end
  end

  @doc false
  def revalidate(id, item_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Proposal{item_id: ^item_id} = proposal <- Repo.get(Proposal, uuid),
         %Pending.Item{kind: :proposal, refs: %{"scribe_proposal" => ^uuid}} = item <-
           Pending.get(item_id),
         :open <- item.status,
         event = Repo.get!(Event, proposal.event_id),
         %Project{} = project <- Repo.get(Project, event.project_id),
         locator = Map.drop(event.locator, ~w(repo revision domain)),
         expected = Map.take(event, [:project_id, :kind, :locator, :digest]),
         {:ok, ^expected, lines} <- read(project, event.kind, locator),
         {text, _} when text == proposal.excerpt <- Enum.at(lines, proposal.line - 1) do
      source = %{
        kind: event.kind,
        locator: Event.anchor(event, proposal.line),
        title: title(event, proposal.line),
        excerpt: text,
        observed_at: event.inserted_at
      }

      value = Proposal.value(event.kind, text)

      if Secrets.screen(value) == :clean,
        do: {:ok, project, item, source, value},
        else: {:error, :stale_evidence}
    else
      :settled -> {:error, :settled}
      _ -> {:error, :stale_evidence}
    end
  end
end
