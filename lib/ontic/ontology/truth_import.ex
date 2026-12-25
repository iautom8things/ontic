defmodule Ontic.Ontology.TruthImport do
  @moduledoc "One receipt per publisher, destination project and remote claim, including withdrawal tombstones."
  use Ontic, :schema
  import Ecto.Query
  alias Ontic.{Ledger, Ontology, Repo, Secrets}
  alias Ontic.Ontology.{Fact, FactSource, Ref, Source, TruthRevision}

  @actor {:system, :truth_snapshot}

  schema "truth_import_receipts" do
    field :project_id, Ecto.UUID
    field :publisher, :string
    field :ref, :string
    field :fact_id, Ecto.UUID
    field :source_id, Ecto.UUID
    field :created, :boolean, default: false
    field :proposal_retired_at, :utc_datetime_usec
    field :withdrawn, :boolean, default: false
    timestamps()
  end

  def receive_snapshot(project, bytes, public), do: receive_signed(project, bytes, public, nil)

  def receive_peer(project, bytes, public, acknowledge \\ fn -> :ok end),
    do: receive_signed(project, bytes, public, acknowledge)

  defp receive_signed(project, bytes, public, acknowledge)
       when is_binary(bytes) and byte_size(public) == 32 do
    with true <- byte_size(bytes) <= Ontic.Ontology.TruthSnapshot.limit(),
         [header, body] <- :binary.split(bytes, "\n"),
         {:ok, %{"signature" => encoded} = envelope} when is_binary(encoded) <-
           Jason.decode(header),
         {:ok, sig} when byte_size(sig) == 64 <- Base.decode64(encoded),
         true <- :crypto.verify(:eddsa, :none, body, sig, [public, :ed25519]),
         :clean <- Secrets.screen(body),
         publisher = Base.encode16(public),
         {:ok, [scope | rows]} <- decode_lines(body),
         :clean <- screen_decoded([envelope, publisher, scope, rows]),
         %{"version" => version, "project" => slug, "domain" => domain, "withdraw" => ids}
         when is_list(ids) and version in [1, 2] <- scope,
         true <- valid_recipient?(scope, acknowledge),
         true <- slug == project.slug and domain == Atom.to_string(project.domain),
         true <- Enum.all?(ids, &(is_binary(&1) and Ref.valid?(&1))) do
      import_rows = fn finish ->
        apply_snapshot(project, publisher, scope, rows, TruthRevision.digest(body), finish)
      end

      if acknowledge, do: acknowledged(import_rows, acknowledge), else: import_rows.(& &1)
    else
      _ -> {:error, :invalid_snapshot}
    end
  end

  defp receive_signed(_, _, _, _), do: {:error, :invalid_snapshot}

  # Prove the import applies, undo it, ask the publisher with no transaction
  # open, then apply it. Every check runs again on the second pass, and a stop
  # anywhere before its commit leaves nothing, so a retry starts clean.
  defp acknowledged(import_rows, acknowledge) do
    with {:error, :applies} <- import_rows.(fn _ids -> Repo.rollback(:applies) end) do
      if acknowledge.() == :ok, do: import_rows.(& &1), else: {:error, :stale_revision}
    end
  end

  defp valid_recipient?(%{"version" => 1}, nil), do: true

  defp valid_recipient?(%{"version" => 2, "recipient" => name}, ack)
       when is_binary(name) and is_function(ack, 0),
       do: name == Ontic.Instances.name()

  defp valid_recipient?(_, _), do: false

  defp decode_lines(body) do
    body
    |> String.split("\n", trim: true)
    |> Enum.reduce_while([], fn line, rows ->
      case Jason.decode(line) do
        {:ok, row} -> {:cont, [row | rows]}
        {:error, _} -> {:halt, :invalid}
      end
    end)
    |> case do
      :invalid -> :invalid
      rows -> {:ok, Enum.reverse(rows)}
    end
  end

  # Scan the actual keys and values, including escaped strings. One line per
  # string keeps adjacent fields separate without starting a scanner per field.
  defp screen_decoded(payload) do
    payload |> decoded_text() |> IO.iodata_to_binary() |> Secrets.screen()
  end

  defp decoded_text(value) when is_binary(value), do: [value, ?\n]
  defp decoded_text(values) when is_list(values), do: Enum.map(values, &decoded_text/1)

  defp decoded_text(map) when is_map(map),
    do: for({key, value} <- map, do: [decoded_text(key), decoded_text(value)])

  defp decoded_text(_scalar), do: []

  defp apply_snapshot(project, publisher, signed, rows, digest, finish) do
    Repo.transaction(fn ->
      # Withdrawals and sources take project foreign key locks. Follow
      # project updates' owner-first order and recheck the signed scope.
      id = Ecto.UUID.cast!(project.id)
      Ontology.lock_owner!(id)
      Repo.advisory_lock!("truth_import:" <> id)

      project =
        Repo.one(
          from p in Ontic.Projects.Project,
            where: p.id == ^id and p.slug == ^project.slug and p.domain == ^project.domain,
            lock: "FOR KEY SHARE"
        ) || Repo.rollback(:invalid_snapshot)

      if signed["version"] == 2 do
        Repo.advisory_shared_lock!(Ontology.decision_key(id))

        if signed["policy"] != TruthRevision.policy(project),
          do: Repo.rollback(:pending_policy)
      end

      ids =
        case TruthRevision.accept!(id, publisher, signed, digest) do
          :unchanged ->
            %{}

          _ ->
            scope = %__MODULE__{project_id: project.id, publisher: publisher}
            Enum.each(signed["withdraw"], &withdraw(scope, &1, project.domain))
            Enum.reduce(rows, %{}, &propose(&1, &2, project, scope))
        end

      finish.(ids)
    end)
  end

  defp receipt(scope, ref) do
    Repo.get_by(__MODULE__, project_id: scope.project_id, publisher: scope.publisher, ref: ref) ||
      recover_receipt(scope, ref)
  end

  defp locator(scope, ref),
    do: %{"publisher" => scope.publisher, "ref" => ref, "project_id" => scope.project_id}

  # Either a withdrawal or a replay can be the first message after an upgrade.
  # The original citation and the source's withdrawal time survive rollback.
  defp recover_receipt(scope, ref) do
    key = Source.locator_key(locator(scope, ref))

    citation =
      from s in Source,
        left_join: fs in FactSource,
        on: fs.source_id == s.id,
        left_join: f in Fact,
        on: f.id == fs.fact_id,
        where:
          s.kind == :truth_snapshot and s.project_id == ^scope.project_id and
            s.locator_key == ^key and (not is_nil(f.id) or not is_nil(s.gone_at)),
        order_by: [asc: fs.inserted_at],
        limit: 1,
        select: {s, f}

    if pair = Repo.one(citation) do
      {source, fact} = pair

      Repo.insert!(%{
        scope
        | ref: ref,
          fact_id: fact && fact.id,
          source_id: source.id,
          created: not is_nil(fact) and original_source_id(fact) == source.id,
          withdrawn: not is_nil(source.gone_at)
      })
    end
  end

  # A peer can propose a decision, never assert an owner directive.
  defp propose(
         %{"predicate" => "agreement", "qualifiers" => qualifiers} = row,
         seen,
         project,
         scope
       )
       when is_map(qualifiers) do
    propose(%{row | "predicate" => "note", "qualifiers" => %{}}, seen, project, scope)
  end

  defp propose(row, seen, project, scope) do
    with %{
           "ref" => ref,
           "premises" => refs,
           "subject" => subject,
           "object" => object,
           "predicate" => predicate,
           "value" => value,
           "qualifiers" => qualifiers
         }
         when is_binary(predicate) and is_list(refs) and is_map(qualifiers) <- row,
         true <- Ref.valid?(ref) and not Map.has_key?(seen, ref),
         true <- Enum.all?(refs, &Map.has_key?(seen, &1)) do
      premises = Enum.map(refs, &Map.fetch!(seen, &1))

      id =
        case receipt(scope, ref) do
          %{withdrawn: true} ->
            nil

          %{fact_id: id} ->
            id

          nil ->
            if nil not in premises do
              attrs = %{
                subject_id: resolve(subject, project, scope),
                predicate: predicate,
                object_id: resolve(object, project, scope),
                value: value,
                project_id: project.id,
                qualifiers: qualifiers,
                derived_from: premises
              }

              insert(scope, ref, attrs, project.domain)
            end
        end

      Map.put(seen, ref, id)
    else
      _ -> Repo.rollback(:invalid_claim)
    end
  end

  defp record_source(scope, ref, gone_at) do
    locator = locator(scope, ref)
    reason = if gone_at, do: "Publisher withdrew #{ref}", else: "Received signed claim #{ref}"

    {:ok, {_, source}} =
      Ledger.transact(@actor, reason, fn _ ->
        source = %Source{
          kind: :truth_snapshot,
          locator: locator,
          locator_key: Source.locator_key(locator),
          project_id: scope.project_id,
          gone_at: gone_at
        }

        conflict = if gone_at, do: [set: [gone_at: gone_at]], else: :nothing
        Repo.insert!(source, on_conflict: conflict, conflict_target: [:kind, :locator_key])

        {:ok,
         Repo.get_by!(Source,
           kind: source.kind,
           locator_key: source.locator_key,
           project_id: scope.project_id
         )}
      end)

    source
  end

  defp insert(scope, ref, attrs, domain) do
    source = record_source(scope, ref, nil)
    attrs = Map.put(attrs, :sources, [%{source_id: source.id}])

    case Ontology.assert(@actor, attrs, as: {:agent, domain}) do
      {:ok, %{fact: fact, outcome: outcome}} ->
        Repo.insert!(%{
          scope
          | ref: ref,
            fact_id: fact.id,
            source_id: source.id,
            created: outcome != :merged
        })

        fact.id

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  # Creation is permanent. Later corroboration only changes active support.
  defp original_source_id(fact) do
    Repo.one(
      from fs in FactSource,
        join: source in Source,
        on: source.id == fs.source_id and source.kind == :truth_snapshot,
        join: citation in "change_rows",
        on:
          citation.table_name == "fact_sources" and citation.row_id == type(fs.id, :string) and
            citation.op == "INSERT",
        join: creation in "change_rows",
        on:
          creation.change_id == citation.change_id and creation.table_name == "facts" and
            creation.row_id == ^fact.id and creation.op == "INSERT",
        join: change in Ledger.Change,
        on: change.id == creation.change_id,
        where:
          fs.fact_id == ^fact.id and change.actor_kind == :system and
            change.actor_id == "truth_snapshot",
        select: fs.source_id
    )
  end

  defp active_support(fact) do
    from fs in FactSource,
      join: s in Source,
      on: s.id == fs.source_id,
      where: fs.fact_id == ^fact.id and is_nil(s.gone_at)
  end

  defp resolve(nil, _, _), do: nil
  defp resolve("project", project, _), do: project.node_id

  defp resolve(%{"kind" => kind, "id" => id, "name" => name}, project, scope)
       when is_binary(kind) and kind != "project" and is_binary(name) and is_binary(id) do
    with {:ok, ^id} <- Ontic.UUID.cast_text(id),
         origin = %{"publisher" => scope.publisher, "id" => id, "project" => project.id},
         suffix =
           :crypto.hash(:sha256, Source.locator_key(origin))
           |> Base.encode16()
           |> binary_part(0, 12),
         {:ok, %{props: %{"truth_origin" => ^origin}, id: local}} <-
           Ontology.create_node(@actor, %{
             kind: kind,
             name: "#{name} (#{suffix})",
             domain: project.domain,
             project_id: project.id,
             props: %{"truth_origin" => origin}
           }) do
      local
    else
      _ -> Repo.rollback(:unresolved_node)
    end
  end

  defp resolve(_, _, _), do: Repo.rollback(:invalid_node)

  defp withdraw(scope, ref, domain) do
    case receipt(scope, ref) do
      nil ->
        source = record_source(scope, ref, DateTime.utc_now())
        Repo.insert!(%{scope | ref: ref, source_id: source.id, withdrawn: true})

      %{withdrawn: true} ->
        :ok

      receipt ->
        receipt
        |> Ecto.Changeset.change(withdrawn: true)
        |> Repo.update!()
        |> mark_withdrawn(domain)
    end
  end

  defp mark_withdrawn(receipt, domain) do
    fact = Repo.get!(Fact, receipt.fact_id)
    Ontology.lock_fact_slot!(fact.subject_id, fact.predicate)
    fact = Repo.one!(from f in Fact, where: f.id == ^fact.id, lock: "FOR UPDATE")

    {:ok, _} =
      Ledger.transact(@actor, "Publisher withdrew #{receipt.ref}", fn _ ->
        source = Repo.get!(Source, receipt.source_id)
        {:ok, Repo.update!(Ecto.Changeset.change(source, gone_at: DateTime.utc_now()))}
      end)

    if Fact.standing?(fact) and fact.review == :unreviewed and
         not Repo.exists?(active_support(fact)) and not is_nil(original_source_id(fact)) do
      case Ontology.withdraw_proposal(fact, domain) do
        {:ok, retired} ->
          Repo.update!(Ecto.Changeset.change(receipt, proposal_retired_at: retired.retired_at))

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end
  end
end
