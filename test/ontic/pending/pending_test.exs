defmodule Ontic.Pending.PendingTest do
  # Pending items never expire, list in inserted_at order, and settle only
  # when the owner acts, recording the change that settled them.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ontic.Repo.Dialect, only: [query_error: 0, stored_id: 1]

  alias Ontic.{Ledger, Ontology, Pending, Projects}
  alias Ontic.Ontology.Node
  alias Ontic.Pending.Item

  setup do
    Ontology.Seeds.run!()
    :ok
  end

  defp backdate!(item, at) do
    {:ok, _} =
      Ledger.transact({:system, :fixture}, "backdate", fn _ ->
        {:ok, item |> Ecto.Changeset.change(inserted_at: at) |> Repo.update!()}
      end)
  end

  @tag spec: "ontic.ontology.req.pending_items_never_expire"
  test "a month-old conflict item is still open, and resolving it settles it with its change" do
    triage = Projects.get_by_slug("triage")
    node = Repo.get!(Node, triage.node_id)

    {:ok, _} =
      Ontology.propose_link_kind(:owner, %{
        key: "poll_interval_pending",
        label: "poll interval",
        object: :value,
        cardinality: :one
      })

    at = %{subject_id: node.id, predicate: "poll_interval_pending", project_id: triage.id}
    {:ok, _} = Ontology.assert({:system, :fixture}, Map.put(at, :value, "30 seconds"))

    {:ok, %{fact: sixty, conflict: conflict}} =
      Ontology.assert({:system, :fixture}, Map.put(at, :value, "60 seconds"))

    [item] = Pending.list_open(DateTime.utc_now(), kind: :conflict)
    backdate!(item, ~U[2026-11-01 09:00:00.000000Z])

    assert [%Item{id: id, status: :open}] =
             Pending.list_open(~U[2026-12-04 09:00:00.000000Z], kind: :conflict)

    assert id == item.id
    assert Pending.list_open(~U[2026-10-31 09:00:00.000000Z], kind: :conflict) == []

    {:ok, _} = Ontology.resolve_conflict(:owner, conflict.id, :b)
    settled = Pending.get(item.id)
    assert settled.status == :settled
    assert settled.receipt =~ sixty.ref

    assert %Ledger.Change{actor_kind: :owner} =
             Repo.get!(Ledger.Change, settled.settled_change_id)

    assert Pending.list_open(~U[2026-12-04 09:00:00.000000Z], kind: :conflict) == []
    assert Repo.get!(Ontology.Fact, sixty.id).status == :current
  end

  @tag spec: "ontic.platform.list_ordering"
  test "the pending list comes back in inserted_at order, whatever the ids" do
    ids = for _ <- 1..3, do: Ecto.UUID.generate(version: 7)
    times = for us <- 1..3, do: DateTime.add(~U[2026-12-04 09:00:00.000000Z], us, :microsecond)

    {:ok, _} =
      Ledger.transact({:system, :fixture}, "three items", fn _ ->
        {:ok,
         for {id, at} <- Enum.zip(Enum.reverse(ids), times) do
           Repo.insert!(%Item{id: id, kind: :report, summary: "item #{id}", inserted_at: at})
         end}
      end)

    assert Enum.map(Pending.list_open(~U[2026-12-05 00:00:00.000000Z]), & &1.inserted_at) == times

    ordered_by_id =
      for path <- Path.wildcard("lib/**/*.ex"),
          source = File.read!(path),
          source =~ "order_by",
          order <- id_orders(source),
          do: {path, order}

    assert ordered_by_id == []
  end

  defp id_orders(source) do
    {_, orders} =
      Macro.prewalk(Code.string_to_quoted!(source), [], fn
        {:from, meta, [binding, opts]} = query, acc when is_list(opts) ->
          if opts[:lock] in ["FOR UPDATE", "FOR SHARE"] do
            # Unwrap only this query's sort keys so prewalk still visits subqueries.
            children =
              Enum.map(opts, fn
                {:order_by, expr} -> expr
                other -> other
              end)

            {{:from, meta, [binding, children]}, acc}
          else
            {query, acc}
          end

        {:order_by, expr} = node, acc ->
          {node, record_id_order(expr, expr, acc)}

        {:order_by, _, [_ | _] = args} = node, acc ->
          {node, record_id_order(List.last(args), node, acc)}

        {{:., _, [_, :order_by]}, _, [_ | _] = args} = node, acc ->
          {node, record_id_order(List.last(args), node, acc)}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(orders)
  end

  defp record_id_order(expr, node, acc) do
    # Dot access, field/2 and literal sort keys all contain the atom :id.
    if :id in Macro.prewalker(expr), do: [Macro.to_string(node) | acc], else: acc
  end

  @tag spec: "ontic.platform.schema_conventions"
  test "pending_items refuses a kind outside its check constraint" do
    items = Repo.aggregate(Item, :count)

    assert_raise query_error(), ~r/pending_items_kind/, fn ->
      Ledger.transact({:system, :fixture}, "bogus", fn _ ->
        {:ok,
         Repo.query!(
           "INSERT INTO pending_items (id, kind, summary, inserted_at, updated_at) VALUES ($1, 'bogus', 'x', $2, $2)",
           [stored_id(Ecto.UUID.generate()), NaiveDateTime.utc_now()]
         )}
      end)
    end

    assert Repo.aggregate(Item, :count) == items

    # Every kind the schema knows passes the check.
    {:ok, _} =
      Ledger.transact({:system, :fixture}, "one of each", fn _ ->
        {:ok, Enum.each(Item.kinds(), &Repo.insert!(%Item{kind: &1, summary: "#{&1}"}))}
      end)

    assert :message_loop in Item.kinds()
    assert Repo.aggregate(Item, :count) == items + length(Item.kinds())
  end

  describe "Restore" do
    @tag spec: "ontic.ontology.req.pending_items_never_expire"
    test "only the owner restores: an agent's Restore writes nothing and the item stays open" do
      pm = Ontic.Agents.get("triage-pm")
      chief = {:agent, Ontic.Agents.get("chief-of-staff").id, Ecto.UUID.generate(), 1}
      {:ok, %{item: item}} = Ontic.Agents.update(chief, pm, %{permission: :ask}, 1)

      assert {:error, :owner_only} = Pending.restore(chief, item.id)
      assert Pending.get(item.id).status == :open
      assert Ontic.Agents.get("triage-pm").version == 2

      assert {:ok, %{version: %{n: 3, permission: :run_free}}} = Pending.restore(:owner, item.id)
      assert Pending.get(item.id).status == :settled
    end
  end
end
