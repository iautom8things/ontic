defmodule Ontic.Tools.Render do
  @moduledoc """
  How records read in tool results: plain maps an agent can read, with refs
  and ids, and errors as sentences. Nothing here reads more than it is given,
  so the scoping the caller applied holds.
  """
  alias Ontic.Ontology.{Fact, Node, Qualifiers}
  alias Ontic.Projects.Project
  alias Ontic.Repo

  @doc "A node in brief."
  @spec node_brief(Node.t() | nil) :: map() | nil
  def node_brief(nil), do: nil

  def node_brief(%Node{} = n),
    do: %{id: n.id, kind: n.kind_key, name: n.name}

  @doc """
  A node with its aliases, props, domain and project, and its read-time
  state when it has some: a pull request's `live` state from GitHub and a
  person's linked `accounts`.
  """
  @spec node_full(Node.t()) :: map()
  def node_full(%Node{} = n) do
    Map.merge(node_brief(n), %{
      aliases: n.aliases,
      props: n.props,
      domain: n.domain,
      project_id: n.project_id
    })
    |> put_live(n)
  end

  # Read-time state rides along only when there is some, labelled live.
  defp put_live(map, %Node{live: %{} = live, accounts: accounts}),
    do: map |> Map.put(:live, live) |> put_accounts(accounts)

  defp put_live(map, %Node{accounts: accounts}), do: put_accounts(map, accounts)

  defp put_accounts(map, [_ | _] = accounts), do: Map.put(map, :accounts, accounts)
  defp put_accounts(map, _accounts), do: map

  @doc "A fact with its subject and object loaded."
  @spec fact(Fact.t()) :: map()
  def fact(%Fact{} = f) do
    f = Repo.preload(f, [:subject, :object_node])

    %{
      ref: f.ref,
      id: f.id,
      subject: node_brief(f.subject),
      predicate: f.predicate,
      object: node_brief(f.object_node),
      value: f.value,
      qualifiers: if(f.qualifiers in [nil, %{}], do: nil, else: f.qualifiers),
      status: f.status,
      review: f.review,
      valid_from: f.valid_from,
      valid_to: f.valid_to,
      source_gone: f.source_gone,
      project_id: f.project_id
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  @doc """
  The page in Ontic that shows a thing, as an agent writes it in a reply
  to link it: `/projects/<slug>`, `/agents/<slug>`, `/chat/<to>` (a
  thread's handle: a chat agent's slug, a thread id or a worker's ticket),
  `/instances/<instance>/chat/<to>` for a thread on another machine, given
  as `{instance, to}`, and `/sessions/<id>`.
  """
  @spec path(:project | :agent | :chat | :session, String.t() | {String.t(), String.t()}) ::
          String.t()
  def path(:project, slug) when is_binary(slug), do: "/projects/" <> slug
  def path(:agent, slug) when is_binary(slug), do: "/agents/" <> slug
  def path(:chat, {instance, to}), do: "/instances/" <> instance <> "/chat/" <> to
  def path(:chat, to) when is_binary(to), do: "/chat/" <> to
  def path(:session, {instance, id}), do: "/instances/" <> instance <> "/sessions/" <> id
  def path(:session, id) when is_binary(id), do: "/sessions/" <> id

  @doc "A project."
  @spec project(Project.t()) :: map()
  def project(%Project{} = p) do
    %{
      id: p.id,
      slug: p.slug,
      path: path(:project, p.slug),
      name: p.name,
      domain: p.domain,
      kind: p.kind,
      workdir: p.workdir,
      lead_agent_id: p.lead_agent_id,
      handover_from: p.handover_from
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  @doc "An error term from a context function, as a sentence for the agent."
  @spec error(term()) :: String.t()
  def error(%Ecto.Changeset{} = changeset) do
    errors =
      Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
        Regex.replace(~r"%{(\w+)}", message, fn _, key ->
          opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
        end)
      end)

    "Nothing was saved: " <>
      Enum.map_join(errors, "; ", fn {field, messages} ->
        "#{field} #{Enum.join(List.wrap(messages), ", ")}"
      end) <> "."
  end

  def error({:domain_rule, reason}), do: "Refused: #{reason}"

  def error({:stale, current}),
    do:
      "It moved to v#{current} since you read it. Read it again and retry with expected_version #{current}."

  def error(:no_change), do: "Nothing changed: it already holds those values."
  def error(:not_found), do: "Not found."
  def error(:unknown_fact), do: "Unknown fact."

  def error(:not_standing),
    do: "That fact no longer stands: it was replaced or corrected. Read it again."

  def error(:evidence_required),
    do:
      "#{Ontic.Identity.display_name()} confirmed that fact, so replacing it needs a new external source in sources (such as an artifact, bw_ticket, slack_message, jira_issue, or stored source_id), not this turn, manual, or a source the fact already cites."

  def error(:owner_only), do: "Only #{Ontic.Identity.display_name()} can do that."
  def error(:unknown_project), do: "Unknown project."
  def error({:unknown_node, _id}), do: "Unknown node."

  def error({:unknown_predicate, key}),
    do: "#{key} is not a link kind. Propose it with ontology.propose_link_kind."

  def error({:proposed_predicate, key}),
    do: "#{key} is proposed and waits for #{Ontic.Identity.display_name()}'s approval."

  def error({:unknown_kind, key}),
    do: "#{key} is not a kind. Propose it with ontology.propose_kind."

  def error({:proposed_kind, key}),
    do: "#{key} is proposed and waits for #{Ontic.Identity.display_name()}'s approval."

  def error({:kinds_outside_link, key, side, kind, allowed}),
    do: "#{key} does not run #{side} #{kind}. It runs #{side} #{Enum.join(allowed, " or ")}."

  def error({:object_required, key}),
    do: "#{key} links to a node: pass object_id, or object_kind and object_name."

  def error({:value_required, key}), do: "#{key} holds a value: pass value."

  def error({:qualifiers_differ, ref}),
    do:
      "#{ref} already states this with other qualifiers. Qualifiers are set once: assert without them to add your sources, or ask #{Ontic.Identity.display_name()} to correct #{ref}."

  def error({:unknown_qualifier, key}),
    do: "#{key} is not a qualifier. Use #{Enum.join(Qualifiers.keys(), ", ")}."

  def error({:qualifier_not_text, key}), do: "Qualifier #{key} takes text."

  def error({:qualifier_too_long, key}),
    do: "Qualifier #{key} is longer than #{Qualifiers.max_length()} characters."

  def error(:owners_role),
    do:
      "The role owner marks what #{Ontic.Identity.display_name()} said, so only they can write it. Use another word for the role, such as maintainer."

  def error(:too_many_qualifiers), do: "A fact takes at most 8 qualifiers."
  def error(:qualifiers_not_map), do: "Pass qualifiers as an object of key to text."

  def error({:invalid_domain, domain}),
    do: "#{inspect(domain)} is not a domain: use work or personal."

  def error({:no_version, n}), do: "There is no v#{n}."

  def error({:archive_text_refused, fields, _why}),
    do: "Refused: #{Enum.join(fields, ", ")} came from the archive and could not be stored."

  def error({:screen_unfinished, _fields, _why}),
    do: "Nothing was saved: the secret screen did not finish, twice. Try the call again."

  def error(message) when is_binary(message), do: message
  def error(_other), do: "The call failed and nothing was saved."
end
