defmodule OnticWeb.LinkedBackfill do
  @moduledoc """
  The backfill of a project on a linked machine: its run, its digest and the merges that proposes
  (ontic.web.project.req.linked_backfill).

  `OnticWeb.Peer.ProjectController` answers with `answer/3` and does one `step/4`, which is what the
  project's own tab there does. `read/2` and `act/3` ask from the other side and give the shapes of
  `Ontic.Backfill.status/1` and the digest, so the same steps draw both. No path crosses, a link for
  one domain gets no name of the other one, and an Undo goes by an encrypted reference.
  `OnticWeb.LinkedInputs` has the sessions and the sources that a run reads.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Archive, Backfill, Handover, Paths, Pending, Projects, Repo, Sources}
  alias Ontic.Backfill.{Chunk, Run}
  alias Ontic.Ontology
  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Projects.Project
  alias OnticWeb.{LinkedAsk, LinkedInputs, LinkedProjects}
  alias OnticWeb.ProjectLive.Backfill, as: BackfillTab
  alias OnticWeb.ProjectLive.Handover, as: HandoverTab

  @salt "linked backfill undo"
  @day 86_400
  @input_steps LinkedInputs.steps()
  # The scan there waits 20 seconds for the machines linked to it.
  @scan_ms to_timeout(second: 30)
  @sources ~w(archive slack jira bw artifacts)a
  @statuses ~w(starting start_failed running waiting merging done)a
  @gone "That is not in this backfill any more. Look at it again."

  @type domains :: [:work | :personal]

  ## The machine that answers

  @doc """
  The backfill of the project `slug` here for a link that serves `domains`, or :none. With
  `estimate` it counts what a first run would read, which reads every imported session, and with
  `scan` it looks for the sessions that can be imported.
  """
  @spec answer(String.t(), map(), domains()) :: {:ok, map()} | :none
  def answer(slug, params, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      cond do
        params["estimate"] -> {:ok, estimate(project)}
        params["scan"] -> {:ok, LinkedInputs.scan(project, one(domains))}
        true -> {:ok, state(project, domains)}
      end
    end
  end

  @doc "Does one step of the owner's on the project `slug` here and says what came of it."
  @spec step(String.t(), map(), domains()) :: {:ok, map()} | :none
  def step(slug, params, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      case run(project, params, domains) do
        :ok -> {:ok, state(project, domains)}
        {:ok, text} -> {:ok, project |> state(domains) |> Map.put("said", said(text))}
        {:warn, text} -> {:ok, project |> state(domains) |> Map.put("said", warned(text))}
        {:toast, text, change, undo} -> {:ok, undoable(project, domains, text, change, undo)}
        {:error, why} -> {:ok, %{"refused" => Paths.names_only(why)}}
      end
    end
  end

  defp said(text), do: %{"text" => Paths.names_only(text)}
  defp warned(text), do: text |> said() |> Map.put("warn", true)

  # Undo says what it takes back before anybody presses it.
  defp undoable(project, domains, text, change, undo) do
    back = change && takes_back(undo, change)

    said = %{
      "text" => Enum.join([text | List.wrap(back)], " "),
      "undo" =>
        change && Phoenix.Token.encrypt(OnticWeb.Endpoint, @salt, {project.id, undo, change})
    }

    project |> state(domains) |> Map.put("said", said)
  end

  defp takes_back("hs-undo", _change), do: "Undo opens the digest again."

  defp takes_back("hs-undo-merge", change) do
    rows =
      Repo.all(
        from r in "change_rows",
          where: r.change_id == type(^change, Ecto.UUID) and r.op == "UPDATE",
          distinct: true,
          select: {r.table_name, r.row_id}
      )

    facts = Enum.count(rows, &match?({"facts", _id}, &1))

    cond do
      not Enum.any?(rows, &match?({"nodes", _id}, &1)) -> "Undo brings both facts back."
      facts == 0 -> "Undo makes them two again."
      facts == 1 -> "Undo makes them two again and puts 1 fact back."
      true -> "Undo makes them two again and puts #{facts} facts back."
    end
  end

  # What a step names has to be of this project's backfill, since the link was checked for the
  # project alone.
  defp run(%{archived_at: at}, _params, _domains) when at != nil,
    do: {:error, "This project is archived. Restore it first."}

  defp run(project, %{"step" => "start"}, _domains) do
    if Handover.handover?(project),
      do: HandoverTab.start(project, now: true),
      else: BackfillTab.start(project)
  end

  defp run(project, %{"step" => "continue"} = params, _domains),
    do: BackfillTab.go_on(project, params["refresh"] == true)

  defp run(project, %{"step" => "retry-merge"}, _domains),
    do: HandoverTab.act("retry-merge", project, %{})

  defp run(project, %{"step" => step, "chunk" => id} = params, domains)
       when step in ~w(retry add-board) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Chunk{} = chunk <- Repo.get_by(Chunk, id: id, project_id: project.id),
         true <- step == "retry" or board?(chunk.target, domains) do
      HandoverTab.act(step, project, params)
    else
      _another -> {:error, @gone}
    end
  end

  defp run(project, %{"step" => "thumbs-up", "item" => id} = params, _domains) do
    case HandoverTab.digest(project) do
      %{item: %{id: ^id}} -> HandoverTab.act("thumbs-up", project, params)
      _another -> {:error, @gone}
    end
  end

  defp run(project, %{"step" => step, "a" => a, "b" => b} = params, domains)
       when step in ~w(merge not-same) do
    digest = HandoverTab.digest(project)
    pair = Enum.find(merges(digest, domains), &(&1.a_id == a and &1.b_id == b))

    if pair && (step == "merge" or pair.kind == "node"),
      do: HandoverTab.act(step, project, Map.put(params, "kind", pair.kind)),
      else: {:error, @gone}
  end

  defp run(%{id: id} = project, %{"step" => "undo", "undo" => token}, _domains)
       when is_binary(token) do
    case Phoenix.Token.decrypt(OnticWeb.Endpoint, @salt, token, max_age: @day) do
      {:ok, {^id, "hs-" <> undo, change}} -> HandoverTab.act(undo, project, %{"change" => change})
      _another -> {:error, @gone}
    end
  end

  defp run(project, %{"step" => step} = params, domains) when step in @input_steps,
    do: LinkedInputs.run(project, sources(project), params, one(domains))

  defp run(_project, _params, _domains),
    do: {:error, "#{Ontic.Instances.name()} could not read that step."}

  # A board of the other domain does not come onto the list from a link that may not see it.
  defp board?(path, domains), do: is_binary(path) and BackfillTab.board_domain(path) in domains

  # The one domain that a link serves, or nil for both.
  defp one(domains) do
    case Enum.uniq(domains) do
      [only] -> only
      _both -> nil
    end
  end

  defp sources(project), do: Sources.proposed_list(project) || Sources.approved_list(project)

  defp state(project, domains) do
    status = Backfill.status(project)
    list = sources(project)
    new = new(project, status)

    %{
      "handover" => Handover.handover?(project),
      "from" => project.handover_from,
      "login" => Backfill.profile_label(project),
      "run" => run_json(status, list, domains),
      "pending" => new && pending(project, status, new),
      "inputs" => LinkedInputs.state(project, list, new && new.sources, one(domains)),
      "digest" => digest(project, domains)
    }
  end

  defp run_json(%{run: nil, missing: missing}, list, _domains) do
    waiting? = match?(%{sources: [_ | _]}, list)
    missing = if waiting?, do: List.delete(missing, :inputs), else: missing

    %{
      "missing" =>
        for step <- missing do
          case step do
            {:questions, saved} -> %{"step" => "questions", "saved" => saved}
            step -> %{"step" => step}
          end
        end
    }
  end

  defp run_json(status, list, domains) do
    %{
      "id" => status.run.id,
      "status" => status.status,
      "reason" => status.reason && Paths.names_only(status.reason),
      "updated_at" => status.run.updated_at,
      "reading" => status.reading && Map.take(status.reading, [:bytes, :stalled_at]),
      "started_at" => status.started_at,
      "finished_at" => status.finished_at,
      "wait_until" => status.wait_until,
      "sources" => status.sources,
      "failed" => failed(status.failed, (list && list.sources) || [], domains),
      "facts" => status.facts,
      "secrets" => status.secrets,
      "queued_behind" => behind(status.queued_behind, domains),
      "merge_stopped" => status.merge_stopped
    }
  end

  defp failed(failed, sources, domains) do
    boards =
      for %{source: :bw, target: "" <> _ = path} = f <- failed, into: %{}, do: {path, f.chunk_id}

    {unlisted, missing} = if boards == %{}, do: {%{}, []}, else: HandoverTab.boards(boards)

    for f <- failed do
      %{
        "chunk" => f.chunk_id,
        "source" => f.source,
        "n" => f.n,
        "target" => name(f, sources),
        "reason" => f.reason && Paths.names_only(f.reason),
        "at" => f.updated_at,
        "board" =>
          cond do
            f.target in missing -> "missing"
            is_map_key(unlisted, f.target) and board?(f.target, domains) -> "unlisted"
            true -> nil
          end
      }
    end
  end

  # A channel by its name, and a folder or a board by its last one.
  defp name(%{target: "" <> _ = target}, sources) do
    source = Enum.find(sources, %{}, &((&1["id"] || &1["name"]) == target))
    Paths.names_only(source["name"] || target)
  end

  defp name(_whole, _sources), do: nil

  # The names of the projects that hold the slots. A link for one domain hears of the other one's
  # that they are there, and not who they are.
  defp behind(names, domains) do
    open = for project <- Projects.list(as: :owner), project.domain in domains, do: project.name
    {shown, hidden} = Enum.split_with(names, &(&1 in open))
    if hidden == [], do: shown, else: shown ++ ["another project"]
  end

  # What the next pass reads first, once one ended.
  defp new(project, %{status: status, run: %Run{}}) when status in [:done, :start_failed],
    do: Backfill.pending_inputs(project)

  defp new(_project, _status), do: nil

  defp pending(project, %{run: run}, new) do
    %{
      "files" => length(new.files),
      "sources" => length(new.sources),
      "read" => run |> Backfill.refreshable(Sources.approved_list(project)) |> length()
    }
  end

  defp estimate(project) do
    list = sources(project)

    %{
      "estimate" =>
        BackfillTab.count(Archive.for_project(project), length((list && list.sources) || []))
    }
  end

  @doc """
  The digest of the project's finished backfill for a link that serves `domains`, or nil. For one
  domain it says always that other merges can wait there, so the line tells nothing.
  """
  @spec digest(Project.t(), domains()) :: map() | nil
  def digest(project, domains) do
    with %{} = digest <- HandoverTab.digest(project) do
      project
      |> HandoverTab.report(%{digest | merges: merges(digest, domains)})
      |> Map.merge(%{"item" => digest.item.id, "one_domain" => one(domains) != nil})
    end
  end

  # A link for one domain gets a pair of facts when it may see both, and a pair of things when it
  # may also see every fact that names one of them, since a merge moves those facts.
  defp merges(nil, _domains), do: []

  defp merges(%{merges: merges}, domains) do
    if only = one(domains), do: shown(merges, only), else: merges
  end

  defp shown(merges, only) do
    {nodes, facts} = Enum.split_with(merges, &(&1.kind == "node"))
    ids = fn pairs -> Enum.flat_map(pairs, &[&1.a_id, &1.b_id]) end
    {node_ids, fact_ids} = {ids.(nodes), ids.(facts)}

    open_nodes =
      Repo.all(
        from n in Node,
          left_join: p in Project,
          on: p.id == n.project_id,
          where: n.id in ^node_ids and n.domain == ^only,
          where: is_nil(p.id) or p.domain == ^only,
          select: n.id
      )

    named = from f in facts(), where: f.subject_id in ^node_ids or f.object_node_id in ^node_ids
    named = from f in named, where: is_nil(f.retired_at)
    open = from f in Ontology.of_domain(named, only), select: f.id

    shut_nodes =
      Repo.all(
        from f in named,
          where: f.id not in subquery(open),
          select: [f.subject_id, f.object_node_id]
      )

    open_facts =
      Repo.all(
        from f in Ontology.of_domain(from(f in facts(), where: f.id in ^fact_ids), only),
          select: f.id
      )

    seen = MapSet.new((open_nodes -- List.flatten(shut_nodes)) ++ open_facts)
    Enum.filter(merges, &(&1.a_id in seen and &1.b_id in seen))
  end

  # A fact with the things it names, as `Ontic.Ontology.of_domain/2` asks for them.
  defp facts do
    from f in Fact,
      as: :fact,
      join: s in Node,
      as: :subject,
      on: s.id == f.subject_id,
      left_join: o in Node,
      as: :object,
      on: o.id == f.object_node_id
  end

  ## The machine the owner looks from

  @doc "Whether the machine `name` sends its backfills. An older Ontic does not."
  @spec sends?(String.t()) :: boolean()
  def sends?(name) do
    peer = Ontic.Fleet.Store.get(name)
    match?(%{snapshot: %{}}, peer) and not Ontic.Fleet.Protocol.too_old?(peer)
  end

  @typedoc "`:closed` when the machine refuses the link or the project, so nothing of it stays."
  @type refusal :: {:closed | :error, String.t()}

  @doc "The backfill of the project `slug` on the machine `name`."
  @spec read(String.t(), String.t()) :: {:ok, map()} | refusal()
  def read(name, slug), do: name |> LinkedAsk.get(path(slug)) |> found(name)

  @doc "What a first run there would read, as `OnticWeb.ProjectLive.Backfill.count/2` counts it."
  @spec estimated(String.t(), String.t()) :: map() | nil
  def estimated(name, slug) do
    case LinkedAsk.get(name, path(slug), [estimate: 1], wait: :long) do
      {:ok, %{"estimate" => %{"sessions" => n, "sources" => m, "chunks" => chunks}}}
      when is_integer(n) and is_integer(m) and is_integer(chunks) ->
        %{sessions: n, sources: m, chunks: chunks}

      _none ->
        nil
    end
  end

  @doc "Does one step there, once."
  @spec act(String.t(), String.t(), map()) :: {:ok, map()} | refusal()
  def act(name, slug, %{"step" => _step} = params) do
    case LinkedAsk.post(name, path(slug), params, wait: :long) do
      {:error, why} when why in [:late, :offline] -> {:error, LinkedAsk.undone(name, why)}
      answer -> found(answer, name)
    end
  end

  @doc "The sessions that can be imported there, as `Ontic.Fleet.SessionPull.scan/1` gives them."
  @spec scan(String.t(), String.t()) :: {:ok, [map()]} | refusal()
  def scan(name, slug) do
    case LinkedAsk.get(name, path(slug), [scan: 1], wait: @scan_ms) do
      {:ok, body} ->
        case LinkedInputs.read_scan(body, name) do
          nil -> {:error, "It answered in a way Ontic could not read."}
          hosts -> {:ok, hosts}
        end

      {:error, {:refused, why}} ->
        {:closed, why}

      {:error, why} ->
        {:error, LinkedAsk.unread(name, why, "sessions")}
    end
  end

  defp path(slug), do: "/peer/v1/operator/projects/#{URI.encode(slug)}/backfill"

  defp found({:ok, %{"refused" => "" <> _ = why}}, _name), do: {:error, why}

  defp found({:ok, %{"run" => %{} = run} = body}, name) do
    {:ok,
     %{
       now: DateTime.utc_now(),
       handover?: body["handover"] == true,
       from: text(body["from"]) || "",
       login: text(body["login"]),
       run: run(run),
       failed_at: for(f <- list(run["failed"]), into: %{}, do: {f["chunk"], time(f["at"])}),
       unlisted:
         for(
           %{"board" => "unlisted"} = f <- list(run["failed"]),
           into: %{},
           do: {f["target"], f["chunk"]}
         ),
       no_board:
         for(
           %{"board" => "missing"} = f <- list(run["failed"]),
           into: MapSet.new(),
           do: f["target"]
         ),
       pending: pending(body["pending"]),
       digest: digest_of(body["digest"], name),
       inputs: LinkedInputs.read(body["inputs"], name),
       states: (body["digest"] || %{})["states"] || %{},
       said: body["said"]
     }}
  end

  defp found({:ok, _unknown}, _name), do: {:error, "It answered in a way Ontic could not read."}
  defp found({:error, {:refused, why}}, _name), do: {:closed, why}
  defp found({:error, why}, name), do: {:error, LinkedAsk.unread(name, why, "backfill")}

  defp run(%{"missing" => missing}) do
    missing =
      for step <- list(missing), known = missing(step), do: known

    %{run: nil, missing: missing}
  end

  defp run(json) do
    %{
      run: %{id: text(json["id"]), updated_at: time(json["updated_at"])},
      # A state of a newer Ontic reads as one that runs.
      status: Enum.find(@statuses, :running, &(to_string(&1) == json["status"])),
      reason: text(json["reason"]),
      reading: reading(json["reading"]),
      started_at: time(json["started_at"]) || DateTime.utc_now(),
      finished_at: time(json["finished_at"]),
      wait_until: time(json["wait_until"]),
      sources:
        for %{"source" => name} = s <- list(json["sources"]), source = source(name) do
          %{
            source: source,
            chunks: number(s["chunks"]),
            done: number(s["done"]),
            failed: number(s["failed"]),
            candidates: number(s["candidates"]),
            facts: number(s["facts"])
          }
        end,
      failed:
        for %{"chunk" => "" <> _ = id, "source" => name} = f <- list(json["failed"]),
            source = source(name) do
          %{
            chunk_id: id,
            source: source,
            n: number(f["n"]),
            target: text(f["target"]),
            reason: text(f["reason"])
          }
        end,
      facts: number(json["facts"]),
      secrets: number(json["secrets"]),
      queued_behind: for("" <> _ = name <- list(json["queued_behind"]), do: name),
      merge_stopped: json["merge_stopped"] == true
    }
  end

  defp missing(%{"step" => "questions", "saved" => n}) when is_integer(n), do: {:questions, n}
  defp missing(%{"step" => "sources"}), do: :sources
  defp missing(%{"step" => "inputs"}), do: :inputs
  defp missing(%{"step" => "extractor"}), do: :extractor
  defp missing(_newer), do: nil

  defp reading(%{"stalled_at" => at} = json) do
    if at = time(at), do: %{bytes: number(json["bytes"]), stalled_at: at}
  end

  defp reading(_none), do: nil

  # The step counts these and draws none of them.
  defp pending(%{"files" => files, "sources" => sources, "read" => read})
       when is_integer(files) and is_integer(sources) and is_integer(read) do
    %{
      files: List.duplicate(nil, files),
      sources: List.duplicate(nil, sources),
      refresh: List.duplicate(nil, read),
      check?: false
    }
  end

  defp pending(_none), do: nil

  defp digest_of(%{"item" => "" <> _ = id, "coverage" => %{} = coverage} = json, name) do
    at = time(json["settled_at"])

    %{
      item: %Pending.Item{id: id, status: if(at, do: :settled, else: :open), settled_at: at},
      facts: number(json["facts"]),
      secrets: number(json["secrets"]),
      coverage: %{done: number(coverage["done"]), total: number(coverage["total"])},
      source_count: number(json["source_count"]),
      by_source:
        for %{"id" => id, "label" => label, "count" => n} <- list(json["sources"]) do
          %{id: id, label: label, count: n}
        end,
      merges:
        for %{"kind" => kind, "a_id" => a_id, "b_id" => b_id, "a" => a, "b" => b, "why" => why} <-
              list(json["merges"]) do
          %{kind: kind, a_id: a_id, b_id: b_id, a: a, b: b, why: why}
        end,
      merges_note: if(json["one_domain"], do: "Some merges can only be reviewed on #{name}.")
    }
  end

  defp digest_of(_none, _name), do: nil

  defp source(name), do: Enum.find(@sources, &(to_string(&1) == name))
  defp list(list) when is_list(list), do: list
  defp list(_none), do: []
  defp number(n) when is_integer(n), do: n
  defp number(_none), do: 0
  defp text("" <> _ = text) when text != "", do: text
  defp text(_none), do: nil

  defp time("" <> _ = text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil
end
