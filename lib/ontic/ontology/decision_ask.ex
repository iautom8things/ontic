defmodule Ontic.Ontology.DecisionAsk do
  @moduledoc """
  Wires `decisions.ask` holds into `Ontic.Ontology` so answering a decision ask
  atomically writes a confirmed `decision` node + `agreement` fact citing the
  asking session, turn, and question, inside the same `Ledger.transact` change
  that resolves the hold.
  """
  alias Ontic.{Ontology, Projects, Repo, Secrets}
  alias Ontic.Holds.{Hold, Words}
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session

  @doc """
  Normalizes options passed to `decisions.ask`: accepts a list of
  `%{"label" => ..., "summary" => ...}` maps (also accepting `"description"`)
  or plain strings. Returns `{:ok, [map()]}` or `{:error, message}`.
  """
  @spec normalize_options(term()) :: {:ok, [map()]} | {:error, String.t()}
  def normalize_options(list) when is_list(list) do
    normalized =
      list
      |> Enum.map(&normalize_option/1)
      |> Enum.reject(&is_nil/1)

    if normalized == [] do
      {:error, "options must include at least one non-empty choice."}
    else
      {:ok, normalized}
    end
  end

  def normalize_options(_other),
    do: {:error, "options must be a non-empty list of choices."}

  defp normalize_option(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      label -> %{"label" => label}
    end
  end

  defp normalize_option(%{} = map) do
    label =
      map["label"] || map[:label] || map["title"] || map[:title] || map["name"] || map[:name]

    summary = map["summary"] || map[:summary] || map["description"] || map[:description]

    case is_binary(label) && String.trim(label) do
      trimmed when is_binary(trimmed) and trimmed != "" ->
        base = %{"label" => trimmed}

        base =
          if is_binary(summary) and String.trim(summary) != "",
            do: Map.put(base, "summary", String.trim(summary)),
            else: base

        # What Ontic does itself on this answer (`Ontic.Cards.Act.offer/2`).
        if map["does"] in [nil, ""],
          do: base,
          else:
            Map.put(
              base,
              "act",
              Map.put(Map.take(map, ~w(machines board thread)), "do", map["does"])
            )

      _ ->
        nil
    end
  end

  defp normalize_option(_), do: nil

  @doc "Whether the owner's answer to `hold` can be recorded: it holds words and no secret."
  @spec check(Hold.t(), String.t(), String.t() | nil) ::
          :ok | {:error, :empty_choice | :invalid_agreement}
  def check(%Hold{} = hold, choice, note) do
    cond do
      choice == "" ->
        {:error, :empty_choice}

      Secrets.screen(Enum.join(Enum.reject([topic(hold), choice, note], &is_nil/1), "\n")) !=
          :clean ->
        {:error, :invalid_agreement}

      true ->
        :ok
    end
  end

  defp topic(hold), do: hold.payload["topic"] || hold.target || "Decision #{hold.ref}"

  @doc """
  Records a confirmed `decision` node + `agreement` fact inside an already-open
  owner `Ledger.transact` change when `hold` (`kind: :decision_ask`) is answered.
  """
  @spec record_in_tx!(map(), Ontology.actor(), Hold.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, %{node: Ontology.Node.t(), fact: Ontology.Fact.t()}} | {:error, term()}
  def record_in_tx!(change, actor, %Hold{kind: :decision_ask} = hold, choice, note, opts \\ []) do
    choice = choice |> to_string() |> String.trim()
    note = if is_binary(note) and String.trim(note) != "", do: String.trim(note), else: nil
    topic = topic(hold)
    question = hold.payload["question"] || ""

    with :ok <- check(hold, choice, note) do
      project = resolve_project(hold, opts)
      domain = resolve_domain(project, hold)
      said = Words.said(note)
      excerpt = clip(if(said, do: "#{choice} (#{said})", else: choice), 260)

      locator =
        %{
          "hold_ref" => hold.ref,
          "hold_id" => hold.id,
          "session_id" => hold.session_id,
          "turn" => hold.payload["turn"],
          "question" => clip(question, 240)
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)

      qualifiers =
        %{"role" => "owner"}
        |> then(fn q ->
          if said, do: Map.put(q, "note", clip(said, 200)), else: q
        end)

      source = %{
        kind: :manual,
        locator: locator,
        title: "Decision ask #{hold.ref}: #{clip(topic, 120)}",
        excerpt: excerpt
      }

      Ontology.record_decision_agreement_in_tx!(change, %{
        actor: actor,
        project: project,
        domain: domain,
        title: topic,
        text: sentence(question, choice, said),
        qualifiers: qualifiers,
        sources: [source]
      })
    end
  end

  # "Build it" says nothing without its question, so the two are kept together
  # (ontic.ontology.req.remember), and a choice stands with the note that narrows it.
  # A question that cannot be kept never stops the owner's answer.
  defp sentence(question, choice, said) do
    choice = if said, do: "#{String.trim_trailing(choice, ".")}. #{said}", else: choice
    choice = clip(choice, 2_000)
    text = "#{clip(question, 800)} #{choice}"

    if String.trim(question) != "" and byte_size(text) <= 4_096 and
         Secrets.screen(text) == :clean,
       do: text,
       else: choice
  end

  defp resolve_project(hold, opts) do
    project_id = opts[:project_id] || hold.payload["project_id"] || hold.project_id

    cond do
      is_binary(project_id) ->
        Repo.get(Project, project_id)

      is_binary(hold.payload["project_slug"]) ->
        Projects.get_by_id_or_slug(hold.payload["project_slug"], as: :owner)

      true ->
        nil
    end
  end

  defp resolve_domain(%Project{domain: domain}, _hold), do: domain

  defp resolve_domain(nil, %Hold{session_id: sid}) when is_binary(sid) do
    case Repo.get(Session, sid) do
      %Session{domain: domain} when domain in [:work, :personal] -> domain
      _ -> :personal
    end
  end

  defp resolve_domain(nil, _hold), do: :personal

  defp clip(text, limit) when is_binary(text) do
    text = text |> String.replace(~r/\s+/, " ") |> String.trim()
    if String.length(text) > limit, do: String.slice(text, 0, limit - 1) <> "…", else: text
  end
end
