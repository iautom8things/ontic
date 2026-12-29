defmodule Ontic.Turns do
  @moduledoc """
  The checks at each turn's end (`Ontic.Runtime.Session` calls `check/3`
  with the turn's events). Records hold refs, flags and pointers, never the
  answer's text.

    * Cited refs and the uncited mark (ontic.tools.uncited_turn_marked): the
      turn records the distinct delivered refs its answer cites with `[[f-...]]`
      markers. Evals and ontology-query chat turns are marked uncited when they
      were served structured facts and cite none; casual operational/worker
      turns with incidental refs are not flagged.
    * Artifact links (ontic.ontology.req.artifacts_linked_at_turn_end):
      every tool call of the turn that made an artifact, as
      `Ontic.Artifacts.Capture` reads it, becomes an artifact node, linked
      to the session's project (belongs_to), its agent (made_by) and its
      conversation (made_in), whether or not the agent called link_artifact.
      Its props hold what the Artifacts pane reads (`Ontic.Artifacts`): the
      provider, where it lives, its version, the thread, session and
      turn that last made it, and the session and turn that first did. A file written or published again, or one the
      agent already linked, keeps its one node, found by its path, its URL,
      its id at its host or its part, and takes the new call's facts. An
      eval session links none: it runs read-only, and an answer leaves
      nothing in the ontology.

  The report `check/4` lists raw markers, credited refs, the mark and the
  artifacts; the session broadcasts it as the turn's report.
  """
  import Ecto.Query, only: [from: 2, dynamic: 2]
  import Ontic.Repo.Dialect, only: [json_has: 2]

  alias Ontic.{Agents, Artifacts, Ontology, Repo, Tools}
  alias Ontic.Artifacts.Capture
  alias Ontic.Ontology.Node
  alias Ontic.Projects.Project
  alias Ontic.Sessions.{Session, Turn}

  @cite ~r/\[\[(f-\w+)\]\]/
  @ontology_query_tools MapSet.new(~w(
    ontology.search ontology.get ontology.neighbors ontology.facts ontology.accounts ontology.explain
    ontology_search ontology_get ontology_neighbors ontology_facts ontology_accounts ontology_explain
  ))

  @type report :: %{
          seq: pos_integer(),
          cited: [String.t()],
          raw_cited: [String.t()],
          uncited: boolean(),
          artifacts: [
            %{id: String.t(), name: String.t(), path: String.t() | nil, url: String.t() | nil}
          ]
        }

  @doc """
  Runs the turn-end checks for turn `seq` of `session` over its stamped
  events and its raw `calls` (`Ontic.Runtime.Session.Core.call_detail/2`'s
  maps by call id), which keep the input and output the events leave out.
  """
  @spec check(Session.t(), pos_integer(), [map()], %{optional(String.t()) => map()}) :: report()
  def check(%Session{} = session, seq, events, calls \\ %{}) do
    events = Enum.map(events, &event/1)
    markers = cited(events)
    cited = Ontic.Turns.Evidence.credited(session.id, seq, markers)
    uncited = uncited?(session, seq, events, cited)

    # Eval recovery must still grade unknown and unserved markers if the report is lost.
    stored = if session.kind == :eval, do: markers, else: cited

    Repo.update_all(from(t in Turn, where: t.session_id == ^session.id and t.seq == ^seq),
      set: [cited_refs: stored, uncited: uncited, updated_at: DateTime.utc_now()]
    )

    %{
      seq: seq,
      cited: cited,
      raw_cited: markers,
      uncited: uncited,
      artifacts: link_artifacts(session, seq, events, calls)
    }
  end

  defp event(%{event: event}), do: event
  defp event(event), do: event

  defp uncited?(_session, _seq, _events, [_ | _]), do: false

  defp uncited?(%Session{kind: :eval, id: session_id}, seq, _events, []) do
    Tools.served_refs(session_id, seq) != []
  end

  defp uncited?(%Session{kind: :chat, id: session_id}, seq, events, []) do
    started_tools =
      for {:tool_started, %{name: name}} <- events, is_binary(name), do: name

    cond do
      started_tools != [] ->
        Enum.any?(started_tools, &ontology_query_tool?/1) and
          tool_evidence_served?(session_id, seq)

      true ->
        tool_evidence_served?(session_id, seq)
    end
  end

  defp uncited?(_session, _seq, _events, []), do: false

  defp ontology_query_tool?(name) do
    normalized = String.replace_prefix(name, "mcp__ontic__", "")
    MapSet.member?(@ontology_query_tools, normalized)
  end

  defp tool_evidence_served?(session_id, seq) do
    Repo.exists?(
      from e in Ontic.Turns.Evidence,
        where: e.session_id == ^session_id and e.turn_seq == ^seq and e.channel == :tool
    )
  end

  @doc "The distinct refs a text cites with [[f-...]] markers, in order of first citation."
  @spec cited([term()] | String.t()) :: [String.t()]
  def cited(text) when is_binary(text),
    do: @cite |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.uniq()

  def cited(events) do
    events
    |> Enum.flat_map(fn
      {:text_delta, %{text: text}} -> [text]
      _ -> []
    end)
    |> Enum.join()
    |> cited()
  end

  ## Artifacts

  @doc """
  The artifacts a turn's tool calls made, each once, as
  `Ontic.Artifacts.Capture` reads them from the events and the raw `calls`.
  One made twice in the turn carries its last call's facts. Only calls that
  completed count.
  """
  @spec artifacts([term()], map()) :: [Capture.artifact()]
  def artifacts(events, calls \\ %{}) do
    events
    |> Enum.reduce({%{}, []}, fn
      {:tool_started, %{call_id: id} = started}, {open, found} ->
        {Map.put(open, id, started), found}

      {:tool_updated, %{call_id: id, status: :completed} = done}, {open, found}
      when is_map_key(open, id) ->
        made = Capture.from_call(open[id], done, calls[id])
        {Map.delete(open, id), Enum.reduce(made, found, &remember/2)}

      _event, acc ->
        acc
    end)
    |> elem(1)
  end

  defp remember(artifact, found) do
    case Enum.find_index(found, &Capture.same?(&1, artifact)) do
      nil -> found ++ [artifact]
      i -> List.update_at(found, i, &Capture.merge(&1, artifact))
    end
  end

  defp link_artifacts(%Session{kind: :eval}, _seq, _events, _calls), do: []
  defp link_artifacts(_session, _seq, [], _calls), do: []

  defp link_artifacts(session, seq, events, calls) do
    case artifacts(events, calls) do
      [] ->
        []

      found ->
        agent = Agents.get(session.agent_id)
        actor = {:agent, session.agent_id, session.id, seq}
        project = session.project_id && Repo.get(Project, session.project_id)
        session = %{session | domain: domain(session, project)}
        {:ok, agent_node} = node(actor, "agent", agent.name, %{}, session)

        {:ok, conversation} =
          node(
            actor,
            "conversation",
            conversation(agent, session),
            %{"session_id" => session.id},
            session
          )

        for artifact <- found do
          {:ok, node} = artifact_node!(actor, stamp(artifact, session, seq), session)

          Ontic.Artifacts.Membership.record(node, session, seq)

          links =
            [{"made_by", agent_node.id}, {"made_in", conversation.id}] ++
              if project && project.node_id, do: [{"belongs_to", project.node_id}], else: []

          for {predicate, object_id} <- links do
            attrs = %{
              subject_id: node.id,
              predicate: predicate,
              object_id: object_id,
              project_id: session.project_id,
              sources: [
                %{
                  kind: :artifact,
                  locator: locator(artifact),
                  url: artifact[:url],
                  title: node.name
                }
              ]
            }

            # Ontic writes these for the agent, so a link that was put away
            # stays away.
            case Ontology.assert(actor, attrs, by_itself: true) do
              {:ok, _} -> :ok
              {:error, :put_away} -> :ok
            end
          end

          %{id: node.id, name: node.name, path: artifact[:path], url: artifact[:url]}
        end
    end
  end

  # A session has its login's domain, and a node of a personal project is personal on any login.
  defp domain(_session, %Project{domain: :personal}), do: :personal
  defp domain(session, _project), do: session.domain

  defp conversation(agent, session) do
    started = Calendar.strftime(session.started_at || session.inserted_at, "%Y-%m-%d %H:%M")
    "#{agent.name} session #{started} (#{String.slice(session.id, -8, 8)})"
  end

  defp node(actor, kind, name, props, session) do
    Ontology.create_node(actor, %{
      kind: kind,
      name: name,
      props: props,
      domain: session.domain,
      project_id: session.project_id
    })
  end

  # Where and when this turn made it, which the pane's row opens.
  defp stamp(artifact, session, seq) do
    Map.merge(artifact, %{
      thread_id: session.thread_id,
      session_id: session.id,
      turn_seq: seq,
      last_published_at: DateTime.to_iso8601(DateTime.utc_now())
    })
  end

  defp artifact_node!(actor, artifact, session) do
    case standing(artifact, session.domain) do
      %Node{} = node ->
        Ontology.put_props(actor, node, remade(node, artifact))

      nil ->
        name =
          artifact[:title] ||
            if(artifact[:path], do: Path.basename(artifact.path), else: artifact[:url]) ||
            artifact[:external_id] || artifact[:part_ref]

        # A name shows everywhere, and a link's query may hold a share token.
        name = Artifacts.bare(name)

        # The turn that first made it, which no later turn moves.
        made =
          Map.merge(artifact, %{
            created_session_id: artifact.session_id,
            created_turn_seq: artifact.turn_seq
          })

        node(actor, "artifact", free_name(artifact, name, session), props(made), session)
    end
  end

  # create_node answers with the standing node a name finds, so a new
  # artifact takes the first name that finds none: its title, then its own.
  defp free_name(artifact, name, session) do
    domain = session.domain
    own = own_name(artifact, name)
    numbered = Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{own} (#{&1})")

    [name, own]
    |> Stream.concat(numbered)
    |> Enum.find(&(Ontology.node_named("artifact", &1, domain: domain, domain_only: true) == nil))
  end

  # What no other artifact shares: a part's ref, a page's id at its host or
  # its URL, a file's path. One file can be published many times, so its
  # path names only the file itself.
  defp own_name(%{part_ref: ref}, name), do: "#{name} (#{ref})"
  defp own_name(%{external_id: id}, name), do: "#{name} (#{id})"
  defp own_name(%{url: url}, _name), do: Artifacts.bare(url)
  defp own_name(%{path: path}, _name), do: path

  # The node of the artifact this call made again: the oldest that is the
  # same one by its URL, its id at its host, its part or its file.
  defp standing(artifact, domain) do
    artifact
    |> Map.take([:path, :url, :external_id, :part_ref])
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
    |> artifact_nodes(domain)
    |> Enum.sort_by(&(not same_locator?(&1, artifact)))
    |> Enum.find(&Capture.same?(known(&1), artifact))
  end

  defp same_locator?(node, artifact),
    do: artifact[:url] != nil and node.props["url"] == artifact[:url]

  # A node linked before artifacts kept their facts, or by link_artifact,
  # holds a path or a URL alone.
  defp known(node), do: Artifacts.facts(node.props)

  defp remade(node, artifact) do
    was = known(node)
    now = Capture.merge(was, artifact)
    # The node's own path or URL stays when the new call names none.
    node.props
    |> Map.drop(Artifacts.keys())
    |> Map.merge(props(if(again?(was, now), do: Map.put(now, :updated, true), else: now)))
  end

  # A later turn made it, where an earlier one already had. A node
  # link_artifact made names no session, so its first turn check is no update.
  defp again?(%{session_id: _, last_published_at: was}, %{last_published_at: now}), do: was != now
  defp again?(_was, _now), do: false

  defp props(artifact) do
    for {key, value} <- artifact, value != nil, into: %{}, do: {Atom.to_string(key), value}
  end

  # The path and the URL, whichever the artifact has, as link_artifact keeps
  # them too.
  defp locator(artifact) do
    for {key, value} <- [
          {"path", artifact[:path]},
          {"url", artifact[:url]},
          {"external_id", !artifact[:path] && !artifact[:url] && artifact[:external_id]},
          {"part_ref", artifact[:part_ref]}
        ],
        is_binary(value),
        into: %{},
        do: {key, value}
  end

  @doc """
  The standing artifact node for a locator (`%{"path" => ...}`, `%{"url" =>
  ...}` or both), or nil: the oldest node whose props hold the locator's
  path or its URL. link_artifact and the turn check both find an artifact's
  one node through it.
  """
  @spec artifact_node(map(), :work | :personal) :: Node.t() | nil
  def artifact_node(locator, domain) do
    locator |> Map.take(["path", "url"]) |> artifact_nodes(domain, 1) |> List.first()
  end

  defp artifact_nodes(locator, domain, limit \\ 20) do
    case shares(locator) do
      nil ->
        []

      shares ->
        Repo.all(
          from n in Node,
            where: n.kind_key == "artifact" and is_nil(n.retired_at),
            where: n.domain == ^domain,
            where: ^shares,
            order_by: [asc: n.inserted_at],
            limit: ^limit
        )
    end
  end

  defp shares(locator) do
    locator
    |> Enum.filter(fn {_key, value} -> is_binary(value) end)
    |> Enum.map(fn {key, value} ->
      dynamic([n], json_has(n.props, type(^%{key => value}, :map)))
    end)
    |> Enum.reduce(nil, fn
      match, nil -> match
      match, acc -> dynamic([n], ^acc or ^match)
    end)
  end
end
