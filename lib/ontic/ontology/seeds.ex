defmodule Ontic.Ontology.Seeds do
  @moduledoc """
  The seed data, which `priv/repo/seeds.exs` runs. Every step writes only
  what is missing, so a second run, or one that ran at the same time,
  writes nothing:

    * this host's instance row (`Ontic.Instances.reconcile!/0`);
    * profile domains for Home and Work-only hosts (`Ontic.Domains.seed!/1`);
      starter hosts seed no private profile mappings;
    * the core kinds and the approved link kinds;
    * the agents of `Ontic.Agents.Seeds` for `:home` and `:work` hosts
      (ontic.platform.seed_sets). Starter hosts defer agent activation until
      the owner picks a verified harness and account (`Ontic.Agents.Seeds.activate_starter/2`).

  The home seed set also seeds the project this host's defaults name, if
  any, with its project manager leading it and its open handover steps,
  Write and Import (`Ontic.Handover.open_items/2`). The work seed set has
  neither.
  """
  alias Ontic.{Agents, Domains, Instances, Ledger, Projects, Repo}
  alias Ontic.Ontology.{Kind, LinkKind}

  @actor {:system, :seeds}

  # {key, label, family, glyph}
  @kinds [
    {"project", "Project", :work, "target"},
    {"person", "Person", :people, "circle"},
    {"decision", "Decision", :decisions, "diamond"},
    {"artifact", "Artifact", :artifacts, "hexagon"},
    {"conversation", "Conversation", :sources, "triangle"},
    {"meeting", "Meeting", :sources, "triangle"},
    {"slack_channel", "Slack channel", :sources, "triangle"},
    {"slack_thread", "Slack thread", :sources, "triangle"},
    {"note", "Note", :artifacts, "capsule"},
    {"ticket", "Ticket", :work, "square"},
    {"repo", "Repo", :work, "square"},
    {"pull_request", "Pull request", :work, "square"},
    {"agent", "Agent", :agents, "agent"},
    {"domain", "Domain", :work, "target"}
  ]

  @work ~w(ticket pull_request decision artifact note)

  # {key, label, from kinds, to kinds, object, cardinality}
  @link_kinds [
    {"stakeholder_of", "stakeholder of", ["person"], ["project"], :node, :many},
    {"owns", "owns", ["person", "agent"], ["project", "ticket", "repo", "decision"], :node,
     :many},
    {"works_on", "works on", ["person", "agent"], ["project", "ticket"], :node, :many},
    {"part_of", "part of", ["project"], ["project"], :node, :one},
    {"belongs_to", "belongs to", @work ++ ["repo", "slack_channel", "meeting", "conversation"],
     ["project"], :node, :many},
    {"decided_in", "decided in", ["decision"],
     ["meeting", "conversation", "slack_thread", "ticket"], :node, :many},
    {"decided_by", "decided by", ["decision"], ["person"], :node, :many},
    {"because", "because", ["decision"], [], :value, :many},
    {"supersedes", "supersedes", ["decision"], ["decision"], :node, :many},
    {"blocked_by", "blocked by", ["ticket", "pull_request", "project"],
     ["ticket", "pull_request", "person"], :node, :many},
    {"relates_to", "relates to", [], [], :node, :many},
    {"made_by", "made by", ["artifact", "note", "pull_request"], ["agent", "person"], :node,
     :many},
    {"made_in", "made in", ["artifact", "note"], ["conversation"], :node, :many},
    {"in_repo", "in repo", ["pull_request"], ["repo"], :node, :one},
    {"in_channel", "in channel", ["slack_thread"], ["slack_channel"], :node, :one},
    {"agreement", "agreement", ["decision"], [], :value, :one},
    {"status", "status", ["project", "ticket", "pull_request", "decision"], [], :value, :one},
    {"note", "note", [], [], :value, :many}
  ]

  # Link kinds whose links never loop back or point at their own subject.
  @never_loop ~w(blocked_by part_of supersedes)

  @doc """
  Runs every step in one transaction, after `Ontic.Agents.Seeds.become_operator/0` in one
  of its own, so an old Diagnose it cannot change never stops a start. Concurrent runs take turns on an
  advisory lock, so a run that waited finds every row in place and writes
  nothing.
  """
  @spec run!() :: :ok
  def run! do
    Agents.Seeds.become_operator()

    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.advisory_lock!("ontic_seeds")
        steps!()
      end)

    :ok
  end

  defp steps! do
    Instances.reconcile!()
    seed_set = Instances.seed_set()
    Domains.Antigravity.upgrade!()
    Domains.seed!(seed_set)

    insert_missing!(
      Kind,
      "Seeded the core kinds",
      for({k, l, f, g} <- @kinds, do: %{key: k, label: l, family: f, glyph: g})
    )

    insert_missing!(
      LinkKind,
      "Seeded the link kinds",
      for {k, l, from, to, object, cardinality} <- @link_kinds do
        %{
          key: k,
          label: l,
          from_kinds: from,
          to_kinds: to,
          object: object,
          cardinality: cardinality,
          acyclic: k in @never_loop,
          irreflexive: k in @never_loop
        }
      end
    )

    seed_set!(seed_set)
  end

  defp seed_set!(:starter), do: Agents.Seeds.run!(nil, :starter)
  defp seed_set!(:work), do: Agents.Seeds.run!(nil, :work)

  defp seed_set!(:home) do
    case Instances.Config.host().seed_project() do
      nil -> Agents.Seeds.run!(nil, :home)
      %{project: attrs} -> seed_project!(attrs)
    end
  end

  defp seed_project!(attrs) do
    project = project!(attrs)
    Agents.Seeds.run!(project.id, :home)

    if project.lead_agent_id == nil do
      lead = Agents.get(Agents.Seeds.lead_slug())
      {:ok, _} = Projects.update(@actor, project, %{lead_agent_id: lead.id})
    end

    {:ok, _items} = Ontic.Handover.open_items(@actor, project)
    :ok
  end

  @doc "The seeded kinds' keys."
  def kind_keys, do: Enum.map(@kinds, &elem(&1, 0))

  @doc "The seeded link kinds' keys."
  def link_kind_keys, do: Enum.map(@link_kinds, &elem(&1, 0))

  defp insert_missing!(schema, reason, rows) do
    existing = schema |> Repo.all() |> MapSet.new(& &1.key)

    case Enum.reject(rows, &MapSet.member?(existing, &1.key)) do
      [] ->
        :ok

      missing ->
        {:ok, _} =
          Ledger.transact(@actor, reason, fn _change ->
            {:ok,
             Enum.each(missing, &Repo.insert!(struct!(schema, Map.put(&1, :status, :approved))))}
          end)

        :ok
    end
  end

  defp project!(attrs) do
    case Projects.get_by_slug(attrs.slug, as: :owner) do
      nil ->
        {:ok, project} = Projects.create(@actor, attrs)
        project

      project ->
        project
    end
  end
end
