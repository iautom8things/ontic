defmodule Ontic.Memory.Compare do
  @moduledoc """
  What an agent would get from memory the old way and the new way, for one
  project and one question (ontic.ontology.req.compare). It only reads, so it can
  run on the store in use:

      Ontic.Memory.Compare.print("my-app", "Which database do we use?")

  The start lists come from the same facts. The answers are what
  `ontology.search` and `recall` give an agent for the question.
  """
  alias Ontic.{Memory, Ontology, Projects}
  alias Ontic.Context.Snapshot
  alias Ontic.Tools.Render

  @doc "Prints `text/3` and answers `:ok`."
  @spec print(String.t() | nil, String.t(), keyword()) :: :ok | {:error, :unknown_project}
  def print(project, question, opts \\ []) do
    with text when is_binary(text) <- text(project, question, opts), do: IO.puts(text)
  end

  @doc """
  The comparison as text. `project` is a slug or an id, or nil for a chat without a
  project. `:domain` is the reader's, by default the project's.
  """
  @spec text(String.t() | nil, String.t(), keyword()) :: String.t() | {:error, :unknown_project}
  def text(project, question, opts \\ [])

  def text(nil, question, opts), do: compare(nil, question, opts[:domain] || :personal)

  def text(key, question, opts) do
    case Projects.get_by_id_or_slug(key, as: :owner) do
      nil -> {:error, :unknown_project}
      project -> compare(project, question, opts[:domain] || project.domain)
    end
  end

  defp compare(project, question, domain) do
    now = DateTime.utc_now()
    scope = {:agent, domain}

    list = fn how ->
      {lines, _pins} = Ontic.Context.claims(project, domain, now, %{}, start_list: how)
      lines |> Enum.join("\n") |> String.trim()
    end

    Enum.join(
      [
        "Project: #{(project && project.slug) || "none"}. Question: #{question}",
        part("Start list, old way", list.(:by_date)),
        part("Start list, new way", list.(:in_order)),
        part("Answer, old way", old_answer(question, scope)),
        part("Answer, new way", new_answer(question, scope, project))
      ],
      "\n\n"
    )
  end

  defp part(title, ""), do: part(title, "Nothing.")
  defp part(title, text), do: "=== #{title}, #{Snapshot.tokens(text)} tokens ===\n#{text}"

  defp old_answer(question, scope) do
    %{nodes: nodes, facts: facts} = Ontology.search(question, as: scope, limit: 20)
    if nodes == [] and facts == [], do: "", else: encode(nodes, facts)
  end

  defp encode(nodes, facts) do
    Enum.map_join(
      Enum.map(nodes, &Render.node_full/1) ++ Enum.map(facts, &Render.fact/1),
      "\n",
      &Jason.encode!/1
    )
  end

  defp new_answer(question, scope, project) do
    {_fit, lines} = answer = Memory.recall(question, as: scope, project: project)

    [Memory.note(answer) | Enum.map(lines, &Memory.text/1)]
    |> Enum.filter(& &1)
    |> Enum.join("\n")
  end
end
