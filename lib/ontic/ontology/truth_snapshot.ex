defmodule Ontic.Ontology.TruthSnapshot do
  @moduledoc """
  Signed, project-scoped JSONL. The first line authenticates all following
  bytes. Only confirmed, selected facts and their explicitly shared premises can leave.
  The receiver supplies the trusted Ed25519 public key independently.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [list_of: 3]
  alias Ontic.{Paths, Repo, Secrets}
  alias Ontic.Fleet.Peer
  alias Ontic.Ontology.{Fact, Ref, Source, TruthImport, TruthRevision}
  alias Ontic.Ontology.TruthSnapshot.Files
  alias Ontic.Projects.Project

  @limit 4_194_304
  @snapshot_file ".ontic/truth.jsonl"

  def limit, do: @limit

  def export(project, refs, seed, withdrawals \\ []) do
    with true <- Enum.all?(refs ++ withdrawals, &Ref.valid?/1),
         true <- MapSet.disjoint?(MapSet.new(refs), MapSet.new(withdrawals)),
         claims <- claims(project, refs, withdrawals),
         scope = %{
           version: 1,
           project: project.slug,
           domain: project.domain,
           withdraw: withdrawals |> Enum.uniq() |> Enum.sort()
         },
         body = Enum.map_join([scope | claims], &(Source.locator_key(&1) <> "\n")),
         :ok <- scan(body) do
      signature = :crypto.sign(:eddsa, :none, body, [seed, :ed25519])
      data = Jason.encode!(%{signature: Base.encode64(signature)}) <> "\n" <> body
      if byte_size(data) <= @limit, do: {:ok, data}, else: {:error, :too_large}
    else
      false -> {:error, :invalid_selection}
      error -> error
    end
  end

  def write(project, dir, refs, seed, withdrawals \\ []) do
    file = Path.join(dir, @snapshot_file)

    with {:ok, bytes} <- export(project, refs, seed, withdrawals) do
      Files.write(file, bytes)
    end
  end

  def read(project, dir, public) do
    file = Path.join(dir, @snapshot_file)

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @limit <- File.lstat(file),
         {:ok, bytes} <- File.read(file) do
      TruthImport.receive_snapshot(project, bytes, public)
    else
      {:ok, _} -> {:error, :invalid_snapshot}
      error -> error
    end
  end

  def request(peer, project, public) do
    url = "/peer/v1/projects/#{project.slug}/truth"

    with true <- Ontic.Instances.may_call_here?(peer),
         {:ok, req} <- Peer.rpc(peer),
         {:ok, %{status: 200, body: bytes}} when is_binary(bytes) <-
           Req.get(req, url: url, redirect: false, decode_body: false),
         {:ok, ids} <-
           TruthImport.receive_peer(project, bytes, public, fn ->
             acknowledge(req, url, bytes)
           end) do
      {:ok, ids}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp acknowledge(req, url, bytes) do
    case Req.post(req,
           url: url <> "/ack",
           redirect: false,
           json: %{receipt: TruthRevision.digest(bytes)}
         ) do
      {:ok, %{status: 204}} -> :ok
      _ -> :error
    end
  end

  @doc """
  The signed snapshot for `peer`. The first pass builds the body and stores
  nothing. The scan then runs with no transaction open. The next pass builds
  the body again under the locks, and issues the revision and runs `finish`
  on the signed bytes only when the body is byte for byte the one scanned.
  """
  def for_peer(peer, project, finish \\ & &1), do: for_peer(peer, project, finish, nil, 3)

  defp for_peer(peer, project, finish, scanned, scans_left) do
    # Read the grant again on each pass: it can be withdrawn during a scan.
    with %{^peer => projects} when is_map(projects) <- TruthRevision.grants(),
         {:ok, seed} <- seed(),
         {:ok, {:scan, body}} when scans_left > 0 <-
           publish(peer, project, projects[project.slug], seed, scanned, finish),
         :ok <- scan(body) do
      for_peer(peer, project, finish, body, scans_left - 1)
    else
      {:ok, {:published, result}} -> {:ok, result}
      {:error, reason} when reason != :unsafe_snapshot -> {:error, reason}
      _ -> {:error, :forbidden}
    end
  end

  defp publish(peer, project, grant, seed, scanned, finish) do
    Repo.transaction(fn ->
      Repo.advisory_shared_lock!(Ontic.Ontology.decision_key(project.id))
      Repo.advisory_lock!("truth_publish:" <> project.id)

      # The caller authorized this slug and domain. Either can change during a scan.
      project =
        Repo.get_by(Project, id: project.id, slug: project.slug, domain: project.domain) ||
          Repo.rollback(:forbidden)

      case payloads(project, %{peer => grant}, seed) do
        %{^peer => {scope, claims, digest}} ->
          revision = TruthRevision.next(project, peer, digest)
          body = Source.locator_key(Map.put(scope, :revision, revision)) <> "\n" <> claims

          if body == scanned do
            TruthRevision.issue(project, peer, digest, revision)
            {:published, finish.(sign!(body, seed))}
          else
            {:scan, body}
          end

        _ ->
          Repo.rollback(:forbidden)
      end
    end)
  end

  defp sign!(body, seed) do
    signature = :crypto.sign(:eddsa, :none, body, [seed, :ed25519])
    bytes = Jason.encode!(%{signature: Base.encode64(signature)}) <> "\n" <> body
    if byte_size(bytes) > @limit, do: Repo.rollback(:too_large)
    bytes
  end

  def fingerprints(project, grants) do
    case seed() do
      {:ok, seed} ->
        Map.new(payloads(project, grants, seed), fn {peer, {_, _, digest}} -> {peer, digest} end)

      _ ->
        %{}
    end
  end

  defp seed do
    case File.read(Path.join(Paths.config_dir(), "truth.key")) do
      {:ok, seed} when byte_size(seed) == 32 -> {:ok, seed}
      _ -> {:error, :forbidden}
    end
  end

  defp payloads(project, grants, seed) do
    selections =
      for {peer, %{"refs" => refs, "withdraw" => ids, "domain" => domain}} <- grants,
          domain == Atom.to_string(project.domain),
          is_list(refs) and is_list(ids),
          Enum.all?(refs ++ ids, &Ref.valid?/1),
          MapSet.disjoint?(MapSet.new(refs), MapSet.new(ids)),
          do: {peer, {Enum.uniq(Enum.sort(refs)), Enum.uniq(Enum.sort(ids))}}

    if selections == [] do
      %{}
    else
      {public, _} = :crypto.generate_key(:eddsa, :ed25519, seed)
      rules = Ontic.Ontology.Impact.rules(project.id)
      policy = TruthRevision.policy_for_rules(rules)
      all_refs = Enum.flat_map(selections, fn {_, {refs, _}} -> refs end)
      facts = candidates(project, Enum.uniq(all_refs))

      selections
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
      |> Enum.flat_map(fn {{refs, ids}, peers} ->
        rows = select_claims(project, facts, refs, ids)
        granted = MapSet.new(rows, & &1.ref)
        complete = Enum.all?(rules, fn {ref, _, _} -> MapSet.member?(granted, ref) end)
        body = Enum.map_join(rows, &(Source.locator_key(&1) <> "\n"))

        scope = %{
          version: 2,
          project: project.slug,
          domain: project.domain,
          withdraw: ids,
          policy: if(complete, do: policy)
        }

        fingerprint = TruthRevision.digest([public, Source.locator_key(scope), body])

        for peer <- peers do
          signed = Map.put(scope, :recipient, peer)
          digest = TruthRevision.digest([fingerprint, peer])
          {peer, {signed, body, digest}}
        end
      end)
      |> Map.new()
    end
  end

  defp scan(body) do
    case Secrets.screen(body) do
      :clean -> :ok
      _ -> {:error, :unsafe_snapshot}
    end
  end

  defp claims(project, refs, withdrawals) do
    select_claims(project, candidates(project, refs), refs, withdrawals)
  end

  defp candidates(project, refs) do
    Repo.all(
      from f in Fact,
        join: s in assoc(f, :subject),
        left_join: o in assoc(f, :object_node),
        where: f.ref in ^refs or f.qualifiers["scope"] == "shared",
        where:
          f.project_id == ^project.id and f.status == :current and
            f.review == :confirmed and is_nil(f.retired_at),
        preload: [subject: s, object_node: o],
        select:
          {f,
           type(
             list_of(
               "premise_fact_id",
               "FROM fact_derivations WHERE derived_fact_id = ? AND retired_at IS NULL",
               [f.id]
             ),
             {:array, Ecto.UUID}
           )},
        order_by: f.ref
    )
  end

  defp select_claims(project, facts, refs, withdrawals) do
    selected = MapSet.new(refs)
    excluded = MapSet.new(withdrawals)

    eligible =
      Enum.filter(facts, fn {f, _} ->
        (MapSet.member?(selected, f.ref) or f.qualifiers["scope"] == "shared") and
          not MapSet.member?(excluded, f.ref) and
          String.downcase(String.trim(f.qualifiers["scope"] || "")) != "private" and
          Enum.all?([f.subject, f.object_node], &shareable?(&1, project))
      end)

    dependencies = Map.new(eligible, fn {f, ids} -> {f.id, ids} end)
    rows = order(Enum.map(eligible, &elem(&1, 0)), dependencies, %{}, [], project)
    by_ref = Map.new(rows, &{&1.ref, &1.premises})
    needed = closure(Map.keys(Map.take(by_ref, refs)), by_ref, MapSet.new())
    Enum.filter(rows, &MapSet.member?(needed, &1.ref))
  end

  defp closure([], _, seen), do: seen

  defp closure([id | rest], deps, seen) do
    if MapSet.member?(seen, id) do
      closure(rest, deps, seen)
    else
      closure(Map.get(deps, id, []) ++ rest, deps, MapSet.put(seen, id))
    end
  end

  defp shareable?(nil, _), do: true

  defp shareable?(node, project) do
    node.domain == project.domain and node.project_id in [nil, project.id] and
      is_nil(node.retired_at) and node.props["private"] != true and
      (node.kind_key != "project" or node.id == project.node_id)
  end

  # A missing premise, a cycle and every dependent of either stay behind.
  defp order(facts, deps, sent, acc, project) do
    {ready, rest} =
      Enum.split_with(facts, fn f ->
        Enum.all?(Map.get(deps, f.id, []), &Map.has_key?(sent, &1))
      end)

    if ready == [] do
      Enum.reverse(acc)
    else
      {sent, acc} =
        Enum.reduce(ready, {sent, acc}, fn f, {sent, acc} ->
          row = %{
            ref: f.ref,
            predicate: f.predicate,
            subject: node_ref(f.subject, project),
            object: node_ref(f.object_node, project),
            value: f.value,
            qualifiers: f.qualifiers,
            premises: Enum.sort(Enum.map(Map.get(deps, f.id, []), &Map.fetch!(sent, &1)))
          }

          {Map.put(sent, f.id, f.ref), [row | acc]}
        end)

      order(rest, deps, sent, acc, project)
    end
  end

  defp node_ref(nil, _), do: nil
  defp node_ref(%{id: id}, %{node_id: id}), do: "project"
  defp node_ref(node, _), do: %{id: node.id, kind: node.kind_key, name: node.name}
end
