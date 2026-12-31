defmodule Ontic.Tools.Memory do
  @moduledoc """
  `remember` and `recall` (ontic.tools.memory): one sentence in, plain
  sentences out. Every agent has both, whatever its definition grants, except
  where a session may write nothing (`Ontic.Tools`). The ontology keeps source,
  history and links behind them (`Ontic.Memory`).
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Memory, Ontology, Projects}
  alias Ontic.Memory.Linked
  alias Ontic.Ontology.Fact
  alias Ontic.Tools.Context
  alias Ontic.Tools.Status.Elsewhere

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "remember",
        "Keep one sentence for every agent that works here later: a decision that was taken, a lasting rule, or a trap that cost time. Write it so that it can be read alone, with names instead of it or this. It belongs to this session's project, or to every project when there is none. Leave out what is read live: ticket states, pull requests, test runs and merges. Pass replaces when it takes the place of an older sentence. You cannot replace what #{Ontic.Identity.display_name()} wrote: say in the chat what you would change.",
        %{
          "sentence" => str("One sentence that stands alone, at most 1,000 characters."),
          "kind" =>
            enum(
              Memory.types(),
              "decision: what was chosen. rule: how things are done here. trap: what goes wrong and how to avoid it."
            ),
          "why" => str("The reason, at most 200 characters."),
          "replaces" => str("The ref (f-...) of the older sentence this one replaces."),
          "project" => str("Another project's slug or id. Default: this session's project.")
        },
        ["sentence", "kind", "why"]
      ),
      tool(
        "recall",
        "Ask what is already known before you decide, assume or ask #{Ontic.Identity.display_name()}: earlier decisions with their reason, rules, traps, people and who owns what. Answers a question with plain sentences, best first, each with its kind, who said it, when, where from and its ref. Linked machines that have the project are asked too, and more says that one knows more than it tells here. Name instance to ask that machine alone.",
        %{
          "instance" => Elsewhere.instance(),
          "question" => str("What you want to know, in plain words."),
          "project" =>
            str(
              "Another project's slug or id, or all for every project you can see. Default: this session's project, and all with instance, where it is the slug there."
            ),
          "limit" => int("At most this many sentences, up to 30. Default 8.")
        },
        ["question"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("remember", args, ctx) do
    with {:ok, text} <- required(args, "sentence"),
         {:ok, type} <- required(args, "kind"),
         {:ok, why} <- required(args, "why"),
         {:ok, project} <- project(ctx, optional(args, "project")),
         {:ok, replaces} <- replaces(ctx, optional(args, "replaces")),
         {:ok, kept} <-
           Memory.remember(ctx.actor, %{
             text: text,
             type: type,
             why: why,
             project: project,
             domain: elem(ctx.scope, 1),
             replaces: replaces
           }) do
      [line] = lines([kept.fact], ctx)

      {:ok,
       %{
         remembered: line,
         ref: kept.fact.ref,
         outcome: if(kept.outcome == :merged, do: "already known", else: "saved")
       }
       |> then(fn answer ->
         case kept.replaced do
           [] -> answer
           old -> Map.put(answer, :replaced, Enum.map(old, & &1.ref))
         end
       end)}
    else
      {:error, reason} -> {:error, error(reason, ctx)}
    end
  end

  # An eval is answered from this machine alone, so that it can be repeated.
  def call("recall", args, %{session: %{kind: :eval}} = ctx),
    do: recall(Map.delete(args, "instance"), ctx)

  def call("recall", args, ctx),
    do: Elsewhere.read("recall", args, ctx, "facts", fn -> recall(args, ctx) end)

  defp recall(args, ctx) do
    limit = (integer(args, "limit") || 8) |> max(1) |> min(30)

    with {:ok, question} <- required(args, "question"),
         {:ok, project} <- project(ctx, optional(args, "project")) do
      search = fn ->
        Memory.recall(question, as: Context.read_scope(ctx), project: project, limit: limit)
      end

      {{_fit, lines} = answer, linked, missing} = beside(search, project, question, ctx)
      note = [note(answer, linked), missing] |> Enum.reject(&is_nil/1) |> Enum.join(" ")

      said = %{sentences: Enum.map(lines, &Memory.text/1)}
      said = if note == "", do: said, else: Map.put(said, :note, note)
      {:ok, if(linked == [], do: said, else: Map.put(said, :linked_machines, linked))}
    end
  end

  # "Nothing is remembered" would be false beside what a linked machine has to say.
  defp note({:near, _lines}, [_ | _]),
    do: "Nothing on this machine fits this question. What linked machines remember does."

  defp note(answer, _linked), do: Memory.note(answer)

  defp beside(search, _project, _question, %{session: %{kind: :eval}}), do: {search.(), [], nil}

  defp beside(search, project, question, ctx) do
    from = %{agent: ctx.agent.slug || ctx.agent.id, session_id: ctx.session.id}
    Linked.beside(search, project, question, elem(ctx.scope, 1), from)
  end

  defp lines(facts, ctx) do
    facts
    |> Ontic.Repo.preload([:subject, :object_node])
    |> Memory.lines(Context.read_scope(ctx))
    |> Enum.map(&Memory.text/1)
  end

  defp project(_ctx, "all"), do: {:ok, nil}
  defp project(%{session: %{project_id: nil}}, nil), do: {:ok, nil}
  defp project(ctx, nil), do: Context.session_project(ctx)

  defp project(ctx, slug_or_id) do
    case Projects.get_by_id_or_slug(slug_or_id, as: Context.read_scope(ctx)) do
      nil -> {:error, "Unknown project #{slug_or_id}."}
      project -> {:ok, project}
    end
  end

  defp replaces(_ctx, nil), do: {:ok, []}

  defp replaces(ctx, ref) do
    ref = ref |> String.trim_leading("[[") |> String.trim_trailing("]]")

    case Ontology.get(ref, as: Context.read_scope(ctx)) do
      {:ok, %Fact{} = fact} -> {:ok, [fact]}
      _ -> {:error, "Nothing was saved: no sentence you can see has the ref #{ref}."}
    end
  end

  defp error({:owners_words, fact}, ctx) do
    owner = Ontic.Identity.display_name()

    "Nothing was saved. #{owner} wrote or confirmed that: #{said(fact, ctx)} " <>
      "Say in the chat what you would write instead and why. #{owner} can save it with /remember."
  end

  defp error({:waits, fact}, ctx),
    do:
      "Nothing was saved. That one waits for #{Ontic.Identity.display_name()}'s answer: #{said(fact, ctx)}"

  defp error({:decided, fact}, ctx),
    do:
      "Nothing was saved. There is a decision with that name already: #{said(fact, ctx)} Pass its ref as replaces, or word yours differently."

  defp error(:not_standing, _ctx),
    do: "Nothing was saved. The sentence you want to replace no longer stands. Call recall again."

  defp error(:retracted, _ctx),
    do: "Nothing was saved. #{Ontic.Identity.display_name()} took that exact sentence back."

  defp error(:invalid_agreement, _ctx),
    do: "Nothing was saved. The text looks like it holds a secret. Write it without one."

  defp error(text, _ctx) when is_binary(text), do: text
  defp error(reason, _ctx), do: Ontic.Tools.Render.error(reason)

  defp said(fact, ctx), do: [fact] |> lines(ctx) |> hd()
end
