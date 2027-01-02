defmodule Ontic.Tools.Ontology do
  @moduledoc """
  The ontology family. Reads answer for the session's domain and never
  return a retired value. Writes go through `Ontic.Ontology` as the calling
  turn, and every fact `assert` or `replace` writes cites a
  `harness_turn` source for that session and turn, whatever sources the
  agent passed. `report` gathers the facts the turn wrote into one report
  item for the owner's thumbs up.

  Node arguments take an id, or a kind and a name, which find the node or
  create it in the session's project (a work session's new nodes are work).
  A node the session cannot see is refused like one that does not exist.
  """
  @behaviour Ontic.Tools

  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [json_text: 2]
  import Ontic.Tools.Schema

  alias Ontic.{Ledger, Ontology, People, Pending, Projects, Repo, Repos}
  alias Ontic.Ontology.{Conflict, Fact, FactSource, Kind, LinkKind, Node, Source}
  alias Ontic.Pending.Item
  alias Ontic.Tools.{Context, Render}

  @agent_sources Enum.map(
                   Source.writable_kinds() -- [:harness_turn, :archive_turn],
                   &Atom.to_string/1
                 )

  @sources objects(
             %{
               "source_id" =>
                 str("An existing stored source id from sources.refresh or ontology.explain."),
               "kind" => enum(@agent_sources, "Where the evidence lives."),
               "locator" => %{
                 "type" => "object",
                 "additionalProperties" => %{"type" => "string"},
                 "description" =>
                   "How to find it again: channel and ts, issue key, board and ticket id, URL or path."
               },
               "url" => str("A link to it, if it has one."),
               "title" => str("A short title."),
               "excerpt" => str("The words that support the fact, at most 280 characters."),
               "observed_at" => str("When it was said or written, ISO 8601.")
             },
             "Where the fact comes from: pass either source_id or kind and locator. Ontic adds this turn as a source itself."
           )

  @node_props %{
    "subject_id" => str("The subject node's id."),
    "subject_kind" => str("Or the subject's kind, such as person, with subject_name."),
    "subject_name" => str("The subject's name; found or created with subject_kind.")
  }

  @object_props %{
    "object_id" => str("For a link kind that points at a node: the object node's id."),
    "object_kind" => str("Or the object's kind, with object_name."),
    "object_name" => str("The object's name; found or created with object_kind."),
    "value" => str("For a link kind that holds a value: the value.")
  }

  @qualifiers %{
    "type" => "object",
    "additionalProperties" => %{"type" => "string"},
    "description" =>
      "How the statement holds, as short text under these keys: #{Enum.join(Ontic.Ontology.Qualifiers.keys(), ", ")}. Such as role: reviewer, or via: #triage. Set once per fact. When a source message carries a marker that an agent sent it for a person, such as 'Sent using Claude', say so in note. That is information only: record the fact as you would without it."
  }

  @time_filters %{
    "valid_at" =>
      str("Only facts true in the world at this time, ISO 8601, including values later replaced."),
    "as_of" =>
      str(
        "Read the facts as Ontic held them at this time, ISO 8601: what was recorded by then, with the status it had then. Combines with valid_at."
      ),
    "include_history" => bool("Include replaced facts too. Default false.")
  }

  defp derived_from_text,
    do:
      strs(
        "Refs of the standing facts you derived this one from. If one of them is later replaced or retracted, this fact is flagged for #{Ontic.Identity.display_name()}'s review."
      )

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "ontology.search",
        "Search the whole ontology by whole words or near spellings: node names and aliases, fact values, the nodes a fact links and the excerpts it cites. Returns matching nodes and facts, closest first, and how many more matched. Filters narrow it, and with filters alone q may be left out. Replaced facts are left out unless you pass include_history, status or valid_at. Each fact has a ref such as f-7k2q9mx; cite it in your answer as [[f-7k2q9mx]].",
        Map.merge(@time_filters, %{
          "q" => str("What to look for: a name, a ticket key or a phrase."),
          "kind" => str("Only nodes of this kind, and facts whose subject is of this kind."),
          "predicate" => str("Only facts with this predicate. Leaves nodes out."),
          "status" =>
            enum(~w(current replaced conflict), "Only facts with this status. Leaves nodes out."),
          "domain" => enum(~w(work personal), "Only nodes and fact subjects of this domain."),
          "project_id" => str("Only nodes and facts of this project: its id or slug."),
          "subject" => str("Only facts about this node, by id. Leaves nodes out."),
          "limit" => int("At most this many nodes and this many facts. Default 20, at most 500.")
        })
      ),
      tool(
        "ontology.get",
        "One fact by its ref (f-...) or id, or one node by its id. A fact lists the refs it was derived from, and needs_review is true when one of them changed since.",
        %{"id" => str("A fact ref, a fact id or a node id.")},
        ["id"]
      ),
      tool(
        "ontology.neighbors",
        "A node's direct links, at most 12 unless you pass limit. Past the cap, whole kinds fold into counts. With depth 2, the links of those neighbors follow, each with hop 2 and the node it runs via, under the same filters and their own cap. Filters narrow the links.",
        Map.merge(@time_filters, %{
          "node_id" => str("The node's id."),
          "depth" => %{
            "type" => "integer",
            "enum" => [1, 2],
            "description" => "1 for direct links, the default, or 2 to add their links."
          },
          "predicate" => str("Only links with this predicate."),
          "kind" => str("Only links to nodes of this kind."),
          "direction" =>
            enum(
              ~w(out in both),
              "out: links from this node. in: links to it. Default both."
            ),
          "limit" => int("At most this many entries. Default 12, at most 500.")
        }),
        ["node_id"]
      ),
      tool(
        "ontology.facts",
        "Every fact about a node, as subject or object, newest first, each with its status (current, replaced, conflict) and review state (unreviewed, confirmed, corrected, overridden).",
        %{
          "node_id" => str("The node's id."),
          "valid_at" => @time_filters["valid_at"],
          "as_of" => @time_filters["as_of"]
        },
        ["node_id"]
      ),
      tool(
        "ontology.accounts",
        "The Slack, Jira and GitHub accounts that wrote this project's sources, last seen first: each with its system, id, whether it is a bot, when it was first and last seen, and the person it is linked to when you can see that person.",
        %{}
      ),
      tool(
        "ontology.explain",
        "Why Ontic holds a fact: its sources with excerpts, the facts it was derived from and whether one of them changed since (needs_review), the fact that replaced it, and an open conflict if there is one.",
        %{"ref" => str("The fact's ref (f-...) or id.")},
        ["ref"]
      ),
      tool(
        "ontology.assert",
        "Record a fact: subject, predicate (an approved link kind) and an object node or a value, with its sources. An equal fact gains your sources instead of a copy. A different value for a single-valued predicate keeps both and opens a conflict for #{Ontic.Identity.display_name()}. For a single-valued predicate such as status, read the slot first with ontology.facts. Reuse its wording when you mean the same state, or pass replaces when the state changed. A status is a short state, and details go in note. The fact cites this turn as a source. For a new advisory agreement use predicate agreement, subject_name for the topic, value for the choice and qualifiers.role provisional for an inference or delegated for your own authorized choice with qualifiers.note explaining why. Never infer owner approval. Do not report agreements. On a decision node, also record who decided (decided_by, a person), why (because, a value) and the earlier decision it replaces (supersedes, a decision), each only when a source states it. Leave out what no source states, and never guess.",
        Map.merge(Map.merge(@node_props, @object_props), %{
          "predicate" => str("An approved link kind, such as stakeholder_of, owns or status."),
          "sources" => @sources,
          "project" =>
            str("The project the fact concerns: slug or id. Default: this session's project."),
          "valid_from" => str("When it became true, ISO 8601. Default: now."),
          "qualifiers" => @qualifiers,
          "derived_from" => derived_from_text(),
          "replaces" => str("A fact ref or id this value replaces; same as ontology.replace.")
        }),
        ["predicate"]
      ),
      tool(
        "ontology.replace",
        "Replace a fact's value with a newer one. The old value reads replaced and stays in history. Replacing a fact #{Ontic.Identity.display_name()} confirmed needs a new external source in sources (not this turn, manual, or a source the fact already cites), and they hear about it with Override.",
        Map.merge(@object_props, %{
          "fact" => str("The fact's ref or id."),
          "sources" => @sources,
          "qualifiers" => @qualifiers,
          "derived_from" => derived_from_text(),
          "valid_from" => str("When the new value became true, ISO 8601. Default: now.")
        }),
        ["fact"]
      ),
      tool(
        "ontology.link_artifact",
        "Link an artifact (a file path or a URL, such as a doc, a PR or a design) to a node. Finds or creates the artifact node and records that the node relates to it, citing the artifact.",
        Map.merge(@node_props, %{
          "name" => str("The artifact's name, as a person would say it."),
          "url" => str("Its URL."),
          "path" => str("Or its absolute file path.")
        }),
        ["name"]
      ),
      tool(
        "ontology.propose_kind",
        "Propose a new node kind. It waits for #{Ontic.Identity.display_name()}'s approval, and nothing can use it before.",
        %{
          "key" => str("Lowercase with underscores, such as vendor."),
          "label" => str("How it reads, such as Vendor."),
          "family" =>
            enum(~w(people decisions work artifacts sources), "Which family it belongs to."),
          "glyph" => str("Optional glyph name.")
        },
        ["key", "label", "family"]
      ),
      tool(
        "ontology.propose_link_kind",
        "Propose a new link kind (predicate). It waits for #{Ontic.Identity.display_name()}'s approval, and nothing can use it before.",
        %{
          "key" => str("Lowercase with underscores, such as reviews."),
          "label" => str("How it reads, such as reviews."),
          "from_kinds" => strs("Kinds it links from; empty for any."),
          "to_kinds" => strs("Kinds it links to; empty for any."),
          "object" => enum(~w(node value), "Whether its facts point at a node or hold a value."),
          "cardinality" =>
            enum(
              ~w(one many),
              "one: a different value is a conflict. many: values stand side by side."
            )
        },
        ["key", "label", "cardinality"]
      ),
      tool(
        "ontology.report",
        "Report what this turn wrote: one pending item for #{Ontic.Identity.display_name()}'s thumbs up, listing every fact this turn asserted or replaced. Call it once at the end of a turn that wrote facts; a second call in the same turn updates the item.",
        %{"summary" => str("One or two sentences on what you added or changed and why.")},
        ["summary"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("ontology.search", args, ctx) do
    q = optional(args, "q")

    with {:ok, filters} <- search_filters(args, ctx),
         :ok <- if(q || filters != [], do: :ok, else: {:error, "Pass q, a filter, or both."}) do
      limit = (integer(args, "limit") || 20) |> max(1) |> min(500)

      %{nodes: nodes, facts: facts, more: more} =
        Ontology.search(q, [as: Context.read_scope(ctx), limit: limit] ++ filters)

      {:ok,
       %{
         nodes: nodes |> with_accounts() |> Enum.map(&Render.node_full/1),
         facts: Enum.map(facts, &Render.fact/1)
       }
       |> put_present(:more, more_line(more))}
    end
  end

  def call("ontology.get", args, ctx) do
    with {:ok, id} <- required(args, "id") do
      case Ontology.get(id, as: Context.read_scope(ctx)) do
        {:ok, %Fact{} = fact} ->
          {:ok, %{fact: fact_review(fact)}}

        {:ok, %Node{} = node} ->
          {:ok, %{node: Render.node_full(node)}}

        {:error, :not_found} ->
          {:error, "Nothing with the id or ref #{id} is visible to this session."}
      end
    end
  end

  def call("ontology.neighbors", args, ctx) do
    with {:ok, node} <- visible_node(ctx, args["node_id"], "node_id"),
         {:ok, filters} <- neighbor_filters(args) do
      links =
        for entry <-
              Ontology.neighbors(node.id, [as: Context.read_scope(ctx)] ++ filters) do
          case entry do
            %{fold: _kind} = fold ->
              Map.take(fold, [:fold, :count, :hop])

            %{node: other, predicate: predicate, direction: direction, ref: ref} = link ->
              %{
                node: Render.node_brief(other),
                predicate: predicate,
                direction: direction,
                ref: ref
              }
              |> put_present(:hop, link[:hop])
              |> put_present(:via, link[:via] && Render.node_brief(link.via))
          end
        end

      {:ok, %{node: Render.node_brief(node), links: links}}
    end
  end

  def call("ontology.facts", args, ctx) do
    with {:ok, node} <- visible_node(ctx, args["node_id"], "node_id"),
         {:ok, valid_at} <- time(args, "valid_at"),
         {:ok, as_of} <- time(args, "as_of") do
      facts =
        Ontology.facts_for(node.id,
          as: Context.read_scope(ctx),
          valid_at: valid_at,
          as_of: as_of
        )

      # A person read through Ontology.get/2 carries its accounts already.
      node_map = put_present(Render.node_brief(node), :accounts, present_list(node.accounts))
      {:ok, %{node: node_map, facts: Enum.map(facts, &Render.fact/1)}}
    end
  end

  def call("ontology.accounts", _args, %Context{session: %{project_id: nil}}),
    do: {:error, "This session has no project, so there are no project accounts to list."}

  def call("ontology.accounts", _args, ctx) do
    with {:ok, project} <- Context.session_project(ctx) do
      accounts =
        for %{account: a, person: person} <-
              People.accounts_for_project(project.id, Context.read_scope(ctx)) do
          %{
            system: to_string(a.system),
            external_id: a.external_id,
            is_bot: a.is_bot,
            first_seen: a.first_seen,
            last_seen: a.last_seen
          }
          |> put_present(:linked_person, person && %{id: person.id, name: person.name})
        end

      {:ok, %{accounts: accounts}}
    end
  end

  def call("ontology.explain", args, ctx) do
    with {:ok, ref} <- required(args, "ref") do
      case Ontology.explain(ref, as: Context.read_scope(ctx)) do
        {:ok, explained} -> {:ok, explained(explained, ctx)}
        {:error, _} -> {:error, "Unknown fact #{ref}: no fact this session can see has that ref."}
      end
    end
  end

  def call("ontology.assert", %{"predicate" => "agreement"} = args, ctx) do
    with true <-
           is_nil(args["replaces"]) and is_nil(args["subject_id"]) and is_nil(args["project"]),
         {:ok, project} <- Context.session_project(ctx),
         {:ok, refs} <- derived_from(args),
         {:ok, title} <- required(args, "subject_name"),
         {:ok, text} <- required(args, "value"),
         %{"role" => role} = qualifiers when role in ["provisional", "delegated"] <-
           args["qualifiers"],
         {:ok, %{fact: fact}} <-
           Ontology.capture_agreement(ctx.actor, project, title, text, qualifiers,
             derived_from: refs,
             as: Context.read_scope(ctx)
           ) do
      {:ok, %{fact: Render.fact(fact), outcome: "created"}}
    else
      _ ->
        {:error,
         "Use a new topic in your project. Only its PM (lead) or worker may record a delegated choice with a reason. The owner changes decisions in Decisions."}
    end
  end

  def call("ontology.assert", args, ctx) do
    if present?(args["replaces"]) do
      replace(Map.put(args, "fact", args["replaces"]), ctx)
    else
      assert(args, ctx)
    end
  end

  def call("ontology.replace", args, ctx), do: replace(args, ctx)

  def call("ontology.link_artifact", args, ctx), do: link_artifact(args, ctx)

  def call("ontology.propose_kind", args, ctx) do
    attrs = take(args, [:key, :label, :family, :glyph])

    case Ontology.propose_kind(ctx.actor, attrs) do
      {:ok, kind} ->
        {:ok,
         %{
           kind: %{key: kind.key, label: kind.label, family: kind.family, status: kind.status},
           message:
             "Proposed #{kind.key}. It waits for #{Ontic.Identity.display_name()}'s approval; nothing can use it before."
         }}

      {:error, reason} ->
        {:error, error(reason)}
    end
  end

  def call("ontology.propose_link_kind", args, ctx) do
    attrs = take(args, [:key, :label, :from_kinds, :to_kinds, :object, :cardinality])

    case Ontology.propose_link_kind(ctx.actor, attrs) do
      {:ok, kind} ->
        {:ok,
         %{
           link_kind: %{
             key: kind.key,
             label: kind.label,
             object: kind.object,
             cardinality: kind.cardinality,
             status: kind.status
           },
           message:
             "Proposed #{kind.key}. It waits for #{Ontic.Identity.display_name()}'s approval; nothing can use it before."
         }}

      {:error, reason} ->
        {:error, error(reason)}
    end
  end

  def call("ontology.report", args, ctx) do
    with {:ok, summary} <- required(args, "summary") do
      # A PM can report worker progress without asserting a fact.
      {agreements, facts} = Enum.split_with(turn_facts(ctx), &(&1.predicate == "agreement"))

      if agreements != [] and facts == [],
        do: {:ok, %{facts: []}},
        else: report(summary, ctx, facts)
    end
  end

  ## Writes

  # A write runs every check that could refuse it before it creates a node
  # on the way (its subject, its object, an artifact), so a refused call
  # leaves no orphan node. It opens no transaction of its own: each node and
  # the fact is one ledger change, which screens its text before its own
  # transaction opens.

  defp link_artifact(args, ctx) do
    with {:ok, name} <- required(args, "name"),
         {:ok, locator} <- artifact_locator(args),
         {:ok, project_id} <- project_id(ctx, args),
         {:ok, _relates_to} <- approved_link_kind("relates_to"),
         {:ok, subject} <- plan_node(ctx, args, "subject", project_id),
         subject = own_subject(ctx, subject, home(subject).project_id),
         {:ok, artifact} <-
           plan_artifact(
             ctx,
             Map.merge(home(subject), %{kind: "artifact", name: name, props: locator})
           ),
         {:ok, subject} <- write_node(ctx, subject),
         {:ok, artifact} <- write_node(ctx, artifact),
         {:ok, %{fact: fact}} <-
           Ontology.assert(ctx.actor, %{
             subject_id: subject.id,
             predicate: "relates_to",
             object_id: artifact.id,
             project_id: subject.project_id,
             sources: [
               %{kind: :artifact, locator: locator, url: locator["url"], title: name},
               turn_source(ctx)
             ]
           }) do
      {:ok, %{artifact: Render.node_full(artifact), fact: Render.fact(fact)}}
    else
      {:error, reason} -> {:error, error(reason)}
    end
  end

  defp assert(args, ctx) do
    with {:ok, predicate} <- required(args, "predicate"),
         {:ok, _qualifiers} <- Ontology.qualifiers(ctx.actor, args["qualifiers"]),
         {:ok, derived_from} <- derived_from(args),
         {:ok, link_kind} <- approved_link_kind(predicate),
         {:ok, project_id} <- project_id(ctx, args),
         {:ok, sources} <- sources(args, ctx),
         {:ok, valid_from} <- time(args, "valid_from"),
         {:ok, subject} <- plan_node(ctx, args, "subject", project_id),
         subject = own_subject(ctx, subject, project_id),
         {:ok, object} <- plan_object(ctx, args, project_id, link_kind),
         :ok <- Ontology.check_kinds(link_kind, planned_kind(subject), planned_kind(object)),
         {:ok, subject} <- write_node(ctx, subject),
         {:ok, object} <- write_object(ctx, object),
         {:ok, %{fact: fact, outcome: outcome, conflict: conflict}} <-
           Ontology.assert(
             ctx.actor,
             %{
               subject_id: subject.id,
               predicate: predicate,
               project_id: project_id,
               sources: sources ++ [turn_source(ctx)]
             }
             |> Map.merge(object)
             |> put_present(:valid_from, valid_from)
             |> put_present(:qualifiers, args["qualifiers"])
             |> put_present(:derived_from, derived_from),
             as: Context.read_scope(ctx)
           ) do
      {:ok, assert_result(fact, outcome, conflict, ctx)}
    else
      {:error, reason} -> {:error, error(reason)}
    end
  end

  defp assert_result(fact, outcome, conflict, ctx) do
    message =
      case outcome do
        :created ->
          "Asserted #{fact.ref}."

        :merged ->
          "#{fact.ref} already held this; it now cites your sources too."

        :conflict ->
          "Asserted #{fact.ref}, which disagrees with #{peer_ref(conflict, fact, ctx)}. Both read conflict until #{Ontic.Identity.display_name()} picks."
      end

    %{fact: Render.fact(fact), outcome: outcome, message: message}
    |> put_present(:conflict_with, conflict && peer_ref(conflict, fact, ctx))
  end

  defp replace(args, ctx) do
    with {:ok, ref} <- required(args, "fact"),
         {:ok, _qualifiers} <- Ontology.qualifiers(ctx.actor, args["qualifiers"]),
         {:ok, derived_from} <- derived_from(args),
         {:ok, old} <- visible_fact(ctx, ref),
         {:ok, link_kind} <- approved_link_kind(old.predicate),
         {:ok, sources} <- sources(args, ctx),
         {:ok, valid_from} <- time(args, "valid_from"),
         :ok <- replaceable(ctx, old, sources),
         {:ok, object} <- plan_object(ctx, args, old.project_id, link_kind),
         {:ok, object} <- write_object(ctx, object),
         new =
           object
           |> Map.put(:sources, [turn_source(ctx)])
           |> put_present(:valid_from, valid_from)
           |> put_present(:qualifiers, args["qualifiers"])
           |> put_present(:derived_from, derived_from),
         {:ok, %{fact: fact, replaced: replaced, outcome: outcome}} <-
           Ontology.replace(ctx.actor, old.id, new, sources, as: Context.read_scope(ctx)) do
      message =
        case outcome do
          :replaced ->
            "#{fact.ref} replaces #{replaced.ref}; #{replaced.ref} stays in history."

          :landed_replaced ->
            "#{fact.ref} is older than #{replaced.ref}, so it lands in history as replaced."

          :merged ->
            "#{fact.ref} already held this; it now cites your sources too."
        end

      {:ok,
       %{
         fact: Render.fact(fact),
         replaced: Render.fact(replaced),
         outcome: outcome,
         message: message
       }}
    else
      {:error, reason} -> {:error, error(reason)}
    end
  end

  # One report item per session and turn, listing every fact the turn's
  # harness_turn source is cited by.
  defp report(summary, ctx, facts) do
    sid = ctx.session.id
    refs = Enum.map(facts, & &1.ref)
    text = "#{ctx.agent.name}: #{summary}"

    item_refs = %{
      "session_id" => sid,
      "turn" => ctx.turn,
      "fact_refs" => refs,
      "fact_ids" => Enum.map(facts, & &1.id)
    }

    ctx.actor
    |> Ledger.transact(
      "Reported turn #{ctx.turn}",
      fn change ->
        Repo.advisory_lock!("report:#{sid}:#{ctx.turn}")

        item =
          case open_report(sid, ctx.turn) do
            nil ->
              Pending.open!(ctx.actor, %{
                kind: :report,
                summary: change.texts.summary,
                refs: item_refs,
                offers: ["thumbs_up"],
                project_id: ctx.session.project_id
              })

            %Item{} = item ->
              item
              |> Ecto.Changeset.change(summary: change.texts.summary, refs: item_refs)
              |> Repo.update!()
          end

        {:ok, item}
      end,
      texts: %{summary: {Item, :summary, text}}
    )
    |> case do
      {:ok, {_change, item}} ->
        {:ok,
         %{
           item: item.id,
           facts: refs,
           message:
             "Reported turn #{ctx.turn} with #{length(refs)} fact(s)#{list_refs(refs)}. It waits for #{Ontic.Identity.display_name()}'s thumbs up."
         }}

      {:error, reason} ->
        {:error, error(reason)}
    end
  end

  defp list_refs([]), do: ""
  defp list_refs(refs), do: ": " <> Enum.join(refs, ", ")

  defp open_report(session_id, turn) do
    Repo.one(
      from i in Item,
        where:
          i.kind == :report and i.status == :open and
            fragment("?->>'session_id' = ?", i.refs, ^session_id) and
            json_text(i.refs, "turn") == ^Integer.to_string(turn),
        limit: 1
    )
  end

  @doc false
  # The facts that cite this session and turn's harness_turn source.
  def turn_facts(%Context{} = ctx) do
    key = Source.locator_key(turn_source(ctx).locator)

    Repo.all(
      from f in Fact,
        join: fs in FactSource,
        on: fs.fact_id == f.id,
        join: s in Source,
        on: s.id == fs.source_id,
        where: s.kind == :harness_turn and s.locator_key == ^key and is_nil(f.retired_at),
        distinct: true,
        order_by: [asc: f.inserted_at, asc: f.ref]
    )
  end

  defp turn_source(ctx) do
    %{kind: :harness_turn, locator: %{"session_id" => ctx.session.id, "turn" => ctx.turn}}
  end

  ## Reading arguments

  defp visible_node(ctx, id, key) do
    with {:ok, id} <- required(%{key => id}, key) do
      case Ontology.get(id, as: Context.read_scope(ctx)) do
        {:ok, %Node{} = node} -> {:ok, node}
        _ -> {:error, "Unknown node #{id}: no node this session can see has that id."}
      end
    end
  end

  defp visible_fact(ctx, ref) do
    case Ontology.get(ref, as: Context.read_scope(ctx)) do
      {:ok, %Fact{} = fact} -> {:ok, fact}
      _ -> {:error, "Unknown fact #{ref}: no fact this session can see has that ref."}
    end
  end

  # The subject or object node, written nowhere yet: one the session can see
  # by id, or by kind and name the node found or {:new, attrs} to create in
  # the session's project.
  defp plan_node(ctx, args, prefix, project_id) do
    id = optional(args, "#{prefix}_id")
    kind = optional(args, "#{prefix}_kind")
    name = optional(args, "#{prefix}_name")

    cond do
      id ->
        visible_node(ctx, id, "#{prefix}_id")

      kind && name ->
        attrs = %{
          kind: kind,
          name: name,
          project_id: project_id,
          domain: new_domain(ctx, project_id)
        }

        case kind == "repo" && repo_node(ctx, name) do
          %Node{} = node -> {:ok, node}
          _none -> plan_named(ctx, attrs)
        end

      true ->
        {:error, "Pass #{prefix}_id, or #{prefix}_kind and #{prefix}_name."}
    end
  end

  # The standing repo node the session can see that a name points at as a
  # repo key or a path, directly or through the repo catalog, so a repo
  # named as owner/repo or by its folder keeps one node.
  defp repo_node(ctx, name) do
    path = if Path.type(name) == :absolute, do: Path.expand(name)
    entry = Repos.by_key(name) || (path && Repos.by_path(path))
    entry = if entry && Context.work?(ctx) && entry.domain != :work, do: nil, else: entry
    keys = Enum.reject([name, entry && entry.repo_key], &is_nil/1)
    paths = Enum.reject([path, entry && entry.path], &is_nil/1)
    domains = if Context.work?(ctx), do: [:work], else: [:work, :personal]

    from(n in Node,
      where:
        n.kind_key == "repo" and is_nil(n.retired_at) and n.domain in ^domains and
          (fragment("?->>'repo_key'", n.props) in ^keys or
             fragment("?->>'path'", n.props) in ^paths),
      order_by: [
        desc_nulls_last: fragment("?->>'repo_key'", n.props) in ^keys,
        asc: n.inserted_at
      ],
      limit: 1
    )
    |> Repo.one()
  end

  # The standing node of that kind and name, or {:new, attrs} when none
  # stands. A name that resolves to a node outside the session's domain is
  # refused like one that does not exist.
  # A file or URL keeps one artifact node, whether the turn check or an
  # earlier link_artifact made it (ontic.ontology.req.artifacts_linked_at_turn_end).
  defp plan_artifact(ctx, attrs) do
    with {:ok, domain} <- Ontology.node_domain(attrs) do
      case Ontic.Turns.artifact_node(attrs.props, domain) do
        %Node{} = node ->
          visible_to(ctx, node, attrs)

        nil ->
          case plan_named(ctx, attrs) do
            {:ok, %Node{domain: other}} when other != domain ->
              {:error,
               "Could not find or create artifact #{attrs.name} in this session's domain."}

            result ->
              result
          end
      end
    end
  end

  defp plan_named(ctx, attrs) do
    with {:ok, _kind} <- approved_kind(attrs.kind) do
      domain =
        case Ontology.node_domain(attrs) do
          {:ok, domain} -> domain
          {:error, _reason} -> if(Context.work?(ctx), do: :work)
        end

      # A name that only the personal domain has is no answer for a work session.
      case Ontology.node_named(attrs.kind, attrs.name,
             domain: domain,
             domain_only: Context.work?(ctx)
           ) do
        nil -> {:ok, {:new, attrs}}
        %Node{} = node -> visible_to(ctx, node, attrs)
      end
    end
  end

  # The object the link kind takes: a node, planned like the subject, or a
  # value.
  defp plan_object(ctx, args, project_id, %LinkKind{object: takes, key: key}) do
    node? = present?(args["object_id"]) or present?(args["object_name"])

    case {takes, node?, args["value"]} do
      {:node, true, _value} -> plan_node(ctx, args, "object", project_id)
      {:node, false, _value} -> {:error, {:object_required, key}}
      {:value, false, value} when value != nil -> {:ok, {:value, value}}
      {:value, _node?, _value} -> {:error, {:value_required, key}}
    end
  end

  defp planned_kind(%Node{kind_key: kind}), do: kind
  defp planned_kind({:new, %{kind: kind}}), do: kind
  defp planned_kind({:value, _value}), do: nil

  # What a personal session says without a project is personal, and a fact is read
  # where its subject is. So about a work entry it goes on a personal one of that name.
  defp own_subject(%{scope: {:agent, :personal}}, %Node{domain: :work} = node, nil),
    do: {:new, %{kind: node.kind_key, name: node.name, project_id: nil, domain: :personal}}

  defp own_subject(_ctx, subject, _project_id), do: subject

  # Where an artifact linked to this subject lives.
  defp home(%Node{} = node), do: %{project_id: node.project_id, domain: node.domain}
  defp home({:new, attrs}), do: Map.take(attrs, [:project_id, :domain])

  defp write_node(_ctx, %Node{} = node), do: {:ok, node}
  defp write_node(ctx, {:new, attrs}), do: create_node(ctx, attrs)

  defp write_object(_ctx, {:value, value}), do: {:ok, %{value: value}}

  defp write_object(ctx, node) do
    with {:ok, node} <- write_node(ctx, node), do: {:ok, %{object_id: node.id}}
  end

  # A node the session can see afterwards. Another call may have created
  # the name since it was planned, outside the session's domain.
  defp create_node(ctx, attrs) do
    attrs = if attrs[:domain] == nil, do: Map.delete(attrs, :domain), else: attrs

    with {:ok, node} <- Ontology.create_node(ctx.actor, attrs) do
      visible_to(ctx, node, attrs)
    end
  end

  defp visible_to(ctx, node, attrs) do
    case Ontology.get(node.id, as: Context.read_scope(ctx)) do
      {:ok, %Node{} = node} ->
        {:ok, node}

      _ ->
        {:error, "Could not find or create #{attrs.kind} #{attrs.name} in this session's domain."}
    end
  end

  # The refusals of Ontology's kind and link-kind checks and of
  # Ontology.replace/5, run before a node is created for the write.
  defp approved_kind(key) do
    case Repo.get_by(Kind, key: key) do
      %Kind{status: :approved} = kind -> {:ok, kind}
      %Kind{status: :proposed} -> {:error, {:proposed_kind, key}}
      nil -> {:error, {:unknown_kind, key}}
    end
  end

  defp approved_link_kind(key) do
    case Repo.get_by(LinkKind, key: key) do
      %LinkKind{status: :approved} = link_kind -> {:ok, link_kind}
      %LinkKind{status: :proposed} -> {:error, {:proposed_predicate, key}}
      nil -> {:error, {:unknown_predicate, key}}
    end
  end

  defp replaceable(_ctx, %Fact{predicate: "agreement"}, _), do: {:error, :reserved_agreement}
  defp replaceable(_ctx, %Fact{status: :replaced}, _sources), do: {:error, :not_standing}

  defp replaceable(ctx, %Fact{review: review} = old, sources)
       when review in [:confirmed, :corrected] do
    if Ontology.evidence_ok?(ctx.actor, [old], sources),
      do: :ok,
      else: {:error, :evidence_required}
  end

  defp replaceable(_ctx, _old, _sources), do: :ok

  defp new_domain(%{shared_project_id: id}, id) when is_binary(id), do: :personal
  defp new_domain(ctx, _id), do: if(Context.work?(ctx), do: :work)

  defp project_id(ctx, args) do
    case optional(args, "project") do
      nil when is_nil(ctx.session.project_id) -> {:ok, nil}
      nil -> with {:ok, project} <- Context.session_project(ctx), do: {:ok, project.id}
      slug_or_id -> find_project(ctx, slug_or_id)
    end
  end

  defp find_project(ctx, slug_or_id) do
    project = Projects.get_by_id_or_slug(slug_or_id, as: Context.read_scope(ctx))

    if project, do: {:ok, project.id}, else: {:error, "Unknown project #{slug_or_id}."}
  end

  # The search filters the arguments name, as Ontology.search/2 options.
  defp search_filters(args, ctx) do
    with {:ok, project_id} <- optional_with(args, "project_id", &find_project(ctx, &1)),
         {:ok, subject} <-
           optional_with(
             args,
             "subject",
             &with({:ok, node} <- visible_node(ctx, &1, "subject"), do: {:ok, node.id})
           ),
         {:ok, time_filters} <- time_filters(args) do
      filters =
        [
          kind: optional(args, "kind"),
          predicate: optional(args, "predicate"),
          status: optional(args, "status"),
          domain: optional(args, "domain"),
          project_id: project_id,
          subject: subject
        ] ++ time_filters

      {:ok, Enum.reject(filters, fn {_key, value} -> value in [nil, false] end)}
    end
  end

  defp neighbor_filters(args) do
    with {:ok, time_filters} <- time_filters(args),
         {:ok, depth} <- depth(args) do
      filters =
        [
          predicate: optional(args, "predicate"),
          kind: optional(args, "kind"),
          direction: direction(optional(args, "direction")),
          limit: integer(args, "limit"),
          depth: depth
        ] ++ time_filters

      {:ok, Enum.reject(filters, fn {_key, value} -> value in [nil, false] end)}
    end
  end

  defp depth(args) do
    case args["depth"] do
      nil -> {:ok, nil}
      depth when depth in [1, 2, "1", "2"] -> {:ok, if(depth in [2, "2"], do: 2, else: 1)}
      _other -> {:error, "depth is 1 or 2."}
    end
  end

  defp time_filters(args) do
    with {:ok, valid_at} <- time(args, "valid_at"),
         {:ok, as_of} <- time(args, "as_of"),
         do:
           {:ok,
            valid_at: valid_at, as_of: as_of, include_history: args["include_history"] == true}
  end

  defp derived_from(args) do
    case args["derived_from"] do
      blank when blank in [nil, ""] ->
        {:ok, nil}

      refs when is_list(refs) ->
        if Enum.all?(refs, &is_binary/1),
          do: {:ok, Enum.map(refs, &String.trim/1)},
          else: {:error, "derived_from must be a list of fact refs."}

      _other ->
        {:error, "derived_from must be a list of fact refs."}
    end
  end

  defp optional_with(args, key, fun) do
    case optional(args, key) do
      nil -> {:ok, nil}
      value -> fun.(value)
    end
  end

  defp direction("out"), do: :out
  defp direction("in"), do: :in
  defp direction(_both), do: nil

  defp more_line(%{nodes: 0, facts: 0}), do: nil

  defp more_line(%{nodes: nodes, facts: facts}) do
    counts =
      [{nodes, "node", "nodes"}, {facts, "fact", "facts"}]
      |> Enum.reject(&(elem(&1, 0) == 0))
      |> Enum.map_join(" and ", fn {n, one, many} ->
        "#{n} more #{if n == 1, do: one, else: many}"
      end)

    "#{counts} matched. Narrow with filters to see them."
  end

  # The ontology's link and value rules in words; everything else as
  # Render.error/1 words it.
  defp error(:reserved_agreement), do: "Only the owner can change an agreement in Decisions."

  defp error(:cycle),
    do:
      "Refused: that link would close a loop, since its object already leads back to its subject through links of this kind. Read them with ontology.neighbors."

  defp error(:irreflexive), do: "Refused: this link kind never links a node to itself."

  defp error({:unknown_premise, ref}),
    do: "Nothing was saved: #{ref} in derived_from is no fact this session can see."

  defp error({:premise_not_standing, ref}),
    do:
      "Nothing was saved: #{ref} in derived_from no longer stands. Read its slot again and derive from the value that stands."

  defp error({:value_type, key, type, value}),
    do: "#{key} holds #{type_words(type)}, and #{inspect(value)} is not one."

  defp error({:value_not_allowed, key, value, allowed}),
    do: "#{key} takes one of #{Enum.join(allowed, ", ")}, and #{inspect(value)} is none of them."

  defp error(reason), do: Render.error(reason)

  defp type_words(:date), do: "a date, such as 2026-12-04"
  defp type_words(:datetime), do: "a time, such as 2026-12-04T09:00:00Z"
  defp type_words(:number), do: "a number"
  defp type_words(:boolean), do: "true or false"
  defp type_words(type), do: to_string(type)

  defp sources(args, ctx) do
    case args["sources"] do
      blank when blank in [nil, ""] ->
        {:ok, []}

      list when is_list(list) ->
        list
        |> Enum.with_index(1)
        |> Enum.reduce_while({:ok, []}, fn {spec, i}, {:ok, acc} ->
          case source(spec, ctx) do
            {:ok, source} -> {:cont, {:ok, [source | acc]}}
            {:error, why} -> {:halt, {:error, "Source #{i}: #{why}"}}
          end
        end)
        |> case do
          {:ok, sources} -> {:ok, Enum.reverse(sources)}
          error -> error
        end

      _other ->
        {:error, "sources must be a list."}
    end
  end

  defp source(%{"source_id" => id} = spec, ctx) when is_binary(id) do
    trimmed = String.trim(id)

    if trimmed == "" do
      spec |> Map.delete("source_id") |> source(ctx)
    else
      with {:ok, uuid} <- Ecto.UUID.cast(trimmed),
           %Source{} = stored <- Repo.get(Source, uuid),
           true <- source_visible?(stored.project_id, ctx.scope) do
        {:ok, %{source_id: stored.id, excerpt: optional(spec, "excerpt")}}
      else
        _ -> {:error, "unknown source_id #{id}."}
      end
    end
  end

  defp source(%{"kind" => kind, "locator" => locator} = spec, _ctx)
       when kind in @agent_sources and is_map(locator) and map_size(locator) > 0 do
    if Enum.all?(locator, fn {_k, v} ->
         (is_binary(v) and String.trim(v) != "") or is_number(v)
       end) do
      with {:ok, observed_at} <- time(spec, "observed_at") do
        {:ok,
         %{
           kind: kind,
           locator: Map.new(locator, fn {k, v} -> {k, to_string(v)} end),
           url: optional(spec, "url"),
           title: optional(spec, "title"),
           excerpt: optional(spec, "excerpt"),
           observed_at: observed_at
         }}
      end
    else
      {:error, "each locator value must be non-blank text or a number."}
    end
  end

  defp source(%{"kind" => kind}, _ctx) when kind not in @agent_sources,
    do: {:error, "kind must be one of #{Enum.join(@agent_sources, ", ")}."}

  defp source(_spec, _ctx),
    do: {:error, "a source needs either a source_id or a kind and locator."}

  defp source_visible?(nil, {:agent, :work}), do: false
  defp source_visible?(nil, _scope), do: true
  defp source_visible?(project_id, scope), do: Projects.get(project_id, as: scope) != nil

  defp artifact_locator(args) do
    case {optional(args, "url"), optional(args, "path")} do
      {nil, nil} -> {:error, "Pass the artifact's url or its path."}
      {url, nil} -> {:ok, %{"url" => url}}
      {nil, "/" <> _ = path} -> {:ok, %{"path" => path}}
      {nil, _path} -> {:error, "path must be absolute."}
      {url, "/" <> _ = path} -> {:ok, %{"url" => url, "path" => path}}
      {url, _path} -> {:ok, %{"url" => url}}
    end
  end

  ## Explaining

  defp explained(%{fact: fact, sources: sources, replaced_by: by, conflict: conflict}, ctx) do
    %{
      fact: fact_review(fact),
      sources:
        for %{source: s, excerpt: excerpt, gone: gone} <- sources do
          %{
            source_id: s.id,
            kind: s.kind,
            title: s.title,
            url: s.url,
            locator: s.locator,
            excerpt: excerpt,
            gone: gone
          }
          |> Map.reject(fn {_k, v} -> is_nil(v) end)
        end,
      replaced_by: by && Render.fact(by)
    }
    |> put_present(:conflict, conflict && %{id: conflict.id, with: peer_ref(conflict, fact, ctx)})
  end

  # A fact with its premises and whether one of them changed since the owner
  # last confirmed it.
  defp fact_review(%Fact{} = fact) do
    fact
    |> Render.fact()
    |> Map.put(:needs_review, fact.needs_review)
    |> put_present(:derived_from, if(fact.derived_from != [], do: fact.derived_from))
  end

  defp peer_ref(%Conflict{} = conflict, fact, ctx) do
    other = if conflict.fact_a_id == fact.id, do: conflict.fact_b_id, else: conflict.fact_a_id

    case Ontology.get(other, as: Context.read_scope(ctx)) do
      {:ok, %Fact{ref: ref}} -> ref
      _ -> nil
    end
  end

  # Person nodes with their linked accounts, read in one query.
  defp with_accounts(nodes) do
    accounts =
      for(%Node{kind_key: "person", id: id} <- nodes, do: id) |> People.accounts_by_node()

    for node <- nodes do
      case accounts[node.id] do
        nil -> node
        linked -> %{node | accounts: Enum.map(linked, &People.handle/1)}
      end
    end
  end

  defp present_list([_ | _] = list), do: list
  defp present_list(_empty), do: nil

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
