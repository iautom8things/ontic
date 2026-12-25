defmodule Ontic.Ontology.TruthRevision do
  @moduledoc """
  Each operator grant in truth.json names a project and domain. A receiver
  pins its publisher's hex Ed25519 public key in "publisher". A worker must
  fetch that publisher's current signed revision and acknowledge it over
  the authenticated operator channel before checkout. Only matching local
  owner directives count as executable policy.
  """
  use Ontic, :schema
  import Ecto.Query
  alias Ontic.{Paths, Repo}
  alias Ontic.Ontology.{Impact, TruthSnapshot}

  schema "truth_revisions" do
    field :project_id, Ecto.UUID
    field :channel, :string
    field :revision, :integer
    field :digest, :string
    field :acknowledged, :boolean, default: false
  end

  def digest(data), do: :crypto.hash(:sha256, data) |> Base.encode16()

  def policy(project), do: policy_for_rules(Impact.rules(project.id))

  def policy_for_rules(rules) do
    rules
    |> Enum.map(fn {_, _, rule} -> rule end)
    |> Enum.uniq()
    |> Enum.sort()
    |> :erlang.term_to_binary()
    |> digest()
  end

  defp get(id, channel), do: Repo.get_by(__MODULE__, project_id: id, channel: channel)

  @doc "The revision `digest` holds, or takes once `issue/4` stores it."
  def next(project, peer, digest) do
    case get(project.id, "out:" <> peer) do
      nil -> 1
      %{digest: ^digest, revision: n} -> n
      %{revision: n} -> n + 1
    end
  end

  def issue(project, peer, digest, revision) do
    channel = "out:" <> peer

    unless match?(%{digest: ^digest}, get(project.id, channel)),
      do: save(project.id, channel, revision, digest)
  end

  defp save(id, channel, n, digest) do
    Repo.insert!(%__MODULE__{project_id: id, channel: channel, revision: n, digest: digest},
      conflict_target: [:project_id, :channel],
      on_conflict: {:replace, [:revision, :digest, :acknowledged]}
    )
  end

  def accept!(id, publisher, scope, digest) do
    channel = "in:" <> publisher
    previous = get(id, channel)

    case scope do
      %{"version" => 1} when is_nil(previous) ->
        :ok

      %{"version" => 2, "revision" => n}
      when is_integer(n) and n in 1..9_223_372_036_854_775_807 ->
        cond do
          is_nil(previous) or n > previous.revision -> save(id, channel, n, digest)
          n == previous.revision and digest == previous.digest -> :unchanged
          true -> Repo.rollback(:stale_revision)
        end

      _ ->
        Repo.rollback(:invalid_snapshot)
    end
  end

  def acknowledge(project, peer, receipt) do
    TruthSnapshot.for_peer(peer, project, fn bytes ->
      if digest(bytes) != receipt, do: Repo.rollback(:stale_revision)

      get(project.id, "out:" <> peer)
      |> Ecto.Changeset.change(acknowledged: true)
      |> Repo.update!()
    end)
    |> case do
      {:ok, row} -> {:ok, row}
      _ -> {:error, :stale_revision}
    end
  end

  def grants do
    with {:ok, json} <- File.read(Path.join(Paths.config_dir(), "truth.json")),
         {:ok, grants} when is_map(grants) <- Jason.decode(json) do
      grants
    else
      {:error, :enoent} -> %{}
      _ -> :invalid
    end
  end

  def pending(project) do
    case grants() do
      :invalid ->
        ["Peer grants unavailable"]

      grants ->
        peers =
          for {name, projects} <- grants,
              is_map(projects),
              %{"refs" => _} = grant <- [projects[project.slug]],
              do: {name, grant}

        {online, offline} =
          Enum.split_with(peers, fn {name, _} ->
            case Ontic.Fleet.Store.get(name) do
              %{status: :online, allowed_domains: domains} -> project.domain in domains
              _ -> false
            end
          end)

        behind(project, online) ++
          Enum.map(offline, fn {name, _} ->
            "#{name} is offline or unavailable. Propagation pending."
          end)
    end
  end

  defp behind(_, []), do: []

  defp behind(project, online) do
    channels = for {name, _} <- online, do: "out:" <> name

    receipts =
      Repo.all(
        from r in __MODULE__,
          where: r.project_id == ^project.id and r.channel in ^channels and r.acknowledged,
          select: {r.channel, r.digest}
      )
      |> Map.new()

    acknowledged = Enum.filter(online, fn {name, _} -> Map.has_key?(receipts, "out:" <> name) end)
    current = TruthSnapshot.fingerprints(project, acknowledged)

    for {name, _} <- online,
        not Map.has_key?(current, name) or current[name] != receipts["out:" <> name],
        do: "#{name} is behind. Propagation pending."
  end

  def peer({:remote_agent, name, _, _, _}), do: name
  def peer({:owner, "peer:" <> name}), do: name
  def peer(_), do: nil

  def authorize(nil, _), do: :ok
  def authorize(_, nil), do: :ok

  def authorize(name, project) do
    case grants() do
      :invalid ->
        refused()

      grants ->
        case get_in(grants, [name, project.slug]) do
          nil ->
            if Impact.rules(project.id) == [], do: :ok, else: refused()

          %{"publisher" => hex, "domain" => domain} when is_binary(hex) ->
            with %{status: :online, allowed_domains: domains} <- Ontic.Fleet.Store.get(name),
                 true <- project.domain in domains,
                 true <- domain == to_string(project.domain),
                 {:ok, public} when byte_size(public) == 32 <- Base.decode16(hex, case: :mixed),
                 {:ok, _} <- TruthSnapshot.request(name, project, public) do
              :ok
            else
              _ -> refused()
            end

          _ ->
            refused()
        end
    end
  rescue
    _ -> refused()
  end

  defp refused,
    do:
      {:error,
       "Peer policy is pending. Sync the signed decisions and confirm matching rules here."}
end
