defmodule Ontic.Context.TruthSet do
  @moduledoc """
  Fingerprints the authorized claims sent in a turn. A version depends on the
  claim and its standing, never the model, transcript, sources or display order.
  """

  alias Ontic.{Context, Domains, Repo}
  alias Ontic.Context.Snapshot
  alias Ontic.Projects.Project

  def pin(fact, kind) do
    %{ref: fact.ref, digest: digest(fact), decision: kind == "decision"}
  end

  def digest(fact) do
    hash(fact, fact.subject_id, fact.object_node_id, fact.retired_at)
  end

  defp hash(fact, subject, object, retired) do
    claim =
      {fact.id, subject, fact.predicate, object, Map.get(fact, :value),
       Map.get(fact, :qualifiers) || %{}, fact.status, fact.review, Map.get(fact, :valid_from),
       Map.get(fact, :valid_to), retired}

    claim = if Map.get(fact, :needs_review), do: {claim, :needs_review}, else: claim

    :crypto.hash(:sha256, :erlang.term_to_binary(claim, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  # Neighbor links omit the fact fields. Resolve only the returned links
  # in the same scope, leaving folded links and free text out.
  def returned(%{links: links}, ctx) when is_list(links) do
    refs = for %{ref: ref, direction: _, predicate: _, node: _} <- links, do: ref

    neighbor_pins(refs, ctx)
  end

  # Search and list results omit premise state. Fill only that field in
  # one scoped query so the digest still describes the values actually read.
  def returned(result, ctx) do
    facts = structured_facts(result)
    refs = for fact <- facts, not Map.has_key?(fact, :needs_review), do: fact.ref
    review = review_states(refs, ctx)
    Enum.map(facts, &rendered_pin(Map.put_new(&1, :needs_review, review[&1.ref])))
  end

  defp review_states([], _ctx), do: %{}

  defp review_states(refs, ctx) do
    import Ecto.Query

    from([fact: f] in Ontic.Tools.Visible.standing_facts(ctx),
      where: f.ref in ^refs,
      select: %{ref: f.ref}
    )
    |> Ontic.Ontology.with_needs_review()
    |> Repo.all()
    |> Map.new(&{&1.ref, &1.needs_review})
  end

  defp neighbor_pins([], _ctx), do: []

  defp neighbor_pins(refs, ctx) do
    import Ecto.Query

    from([fact: f, subject: s] in Ontic.Tools.Visible.standing_facts(ctx),
      where: f.ref in ^refs,
      select: %{fact: f, kind: s.kind_key}
    )
    |> Ontic.Ontology.with_needs_review()
    |> Repo.all()
    |> Enum.map(fn row -> pin(%{row.fact | needs_review: row.needs_review}, row.kind) end)
  end

  # Render.fact returns these atom keys only for structured, authorized facts.
  # Ignore markers in free text, nested user data and external tool output.
  def returned(result), do: Enum.map(structured_facts(result), &rendered_pin/1)

  defp structured_facts(
         %{ref: _, id: _, predicate: _, subject: %{id: _, kind: _}, status: _, review: _} = fact
       ),
       do: [fact]

  defp structured_facts(map) when is_map(map) and not is_struct(map),
    do: Enum.flat_map(map, fn {_, value} -> structured_facts(value) end)

  defp structured_facts(list) when is_list(list), do: Enum.flat_map(list, &structured_facts/1)
  defp structured_facts(_), do: []

  defp rendered_pin(fact) do
    %{
      ref: fact.ref,
      digest: hash(fact, fact.subject.id, get_in(fact, [:object, :id]), nil),
      decision: fact.subject.kind == "decision"
    }
  end

  def prompt(session, %{context: context} = prompt, previous, skills \\ []) do
    domain = domain(session)
    scope = {session.project_id, session.harness, session.profile, domain}
    now = DateTime.utc_now()
    route = Ontic.Commands.route(prompt.text, session.harness, skills)

    cond do
      is_function(context, 2) ->
        {block, pins} = context.(domain, now)
        {%{prompt | context: block}, delivery(scope, pins, %{})}

      context == nil and is_binary(session.project_id) and
          route == :prompt ->
        prior =
          case previous do
            {^scope, versions} -> versions
            _ -> %{}
          end

        project = Repo.get!(Project, session.project_id)
        {lines, pins} = Context.claims(project, domain, now, prior)
        out = Map.keys(prior) -- Enum.map(pins, & &1.ref)
        {same, changed} = standing(out, project, domain, now, prior)
        withdrawn = not_put_away(out -- Enum.map(same ++ changed, & &1.pin.ref))

        delivery =
          delivery(scope, pins ++ Enum.map(same ++ changed, & &1.pin), prior)

        changes =
          cond do
            previous != nil and elem(previous, 0) != scope ->
              ["Access changed. Discard all previous project claims."]

            withdrawn != [] ->
              ["Withdrawn. Stop using these claims: " <> Enum.join(Enum.sort(withdrawn), ", ")]

            true ->
              []
          end

        additions = if Enum.all?(pins, &(prior[&1.ref] == &1.digest)), do: [], else: lines

        corrections =
          if changed != [], do: ["## Changed since you read them" | Enum.map(changed, & &1.text)]

        block =
          if changes != [] or additions != [] or changed != [],
            do: Context.wrap([changes, corrections, additions])

        {%{prompt | context: block}, delivery}

      context == nil and is_binary(session.project_id) and session.harness == :codex and
        match?({^scope, _}, previous) and
          match?({:skill_input, _}, route) ->
        # Leading commands go out bare. Keep credit only for claims that
        # still stand, and leave any pending changes for the next ordinary turn.
        {_, prior} = previous
        project = Repo.get!(Project, session.project_id)
        {_, pins} = Context.claims(project, domain, now, prior)
        retained = Enum.filter(pins, &(prior[&1.ref] == &1.digest))
        {prompt, %{sent: [], retained: retained, snapshot: previous}}

      true ->
        {prompt, nil}
    end
  end

  # Claims sent before that the brief left out this time. A claim that only
  # lost its place to newer ones, or grew old, still stands: the same version
  # needs no word, a changed one is sent again. Any other was withdrawn, unless
  # it was put away, which says nothing against it.
  defp standing([], _project, _domain, _now, _prior), do: {[], []}

  defp standing(refs, project, domain, now, prior) do
    import Ecto.Query

    from(
      [fact: f] in Ontic.Tools.Visible.standing_facts(Snapshot.visibility(domain, now, project)),
      where: f.ref in ^refs and f.status != :replaced
    )
    |> Snapshot.line_rows()
    |> Enum.map(&%{pin: pin(&1.fact, &1.kind), text: Snapshot.format_fact_line(&1).text})
    |> Enum.split_with(&(prior[&1.pin.ref] == &1.pin.digest))
  end

  defp not_put_away([]), do: []

  defp not_put_away(refs) do
    import Ecto.Query

    refs --
      Repo.all(
        from f in Ontic.Ontology.Fact,
          where: f.ref in ^refs and f.end_reason == :put_away,
          select: f.ref
      )
  end

  defp delivery(scope, pins, prior) do
    {retained, sent} = Enum.split_with(pins, &(prior[&1.ref] == &1.digest))
    %{sent: sent, retained: retained, snapshot: {scope, Map.new(pins, &{&1.ref, &1.digest})}}
  end

  defp domain(session), do: Domains.reads(session)
end
