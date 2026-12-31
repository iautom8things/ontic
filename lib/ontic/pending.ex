defmodule Ontic.Pending do
  @moduledoc """
  What waits on the owner. Items never expire: no job or timer settles one, and
  an open item lists as open however old it is. Each settles only when they
  act (resolves the conflict, approves the proposal, confirms, overrides or
  restores the change), and settling records the change that settled it.

  Items are written inside the ledger change that raises them, with
  `open!/2`, so an item never exists without the write it is about.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Ledger, Projects, Repo}
  alias Ontic.Ontology.Fact
  alias Ontic.Pending.Item

  # Non-irreversible item kinds safe for atomic batch settle. Holds,
  # conflicts, proposals, agent changes, handover steps and thread moves
  # always require an individual decision.
  @batch_safe_kinds [
    :report,
    :digest,
    :unguarded_session,
    :protocol_drift,
    :message_loop,
    :quota_turn
  ]

  @doc "The non-irreversible item kinds permitted in `settle_batch/3`."
  @spec batch_safe_kinds() :: [atom()]
  def batch_safe_kinds, do: @batch_safe_kinds

  @doc """
  Writes an open item inside the running ledger change. `attrs` takes
  `kind`, `summary`, `refs`, `offers`, `project_id` and `agent_id`;
  `actor` names the agent that raised it, if any.
  """
  @spec open!(Ledger.actor(), map()) :: Item.t()
  def open!(actor, attrs) do
    Repo.insert!(%Item{
      kind: Map.fetch!(attrs, :kind),
      summary: Map.fetch!(attrs, :summary),
      refs: Map.get(attrs, :refs, %{}),
      offers: Map.get(attrs, :offers, []),
      project_id: Map.get(attrs, :project_id),
      agent_id: Map.get(attrs, :agent_id) || agent_id(actor)
    })
  end

  @doc """
  Tells the owner once, with a link to session `session_id`, that nobody could
  take the message `message_id` (an agent's answer or a worker's notice).
  """
  @spec undelivered(String.t(), String.t(), String.t() | nil) :: :ok
  def undelivered(message_id, summary, session_id) do
    actor = {:system, :delivery}

    {:ok, _} =
      Ledger.transact(actor, "Nobody could take an agent's answer", fn _change ->
        Repo.advisory_lock!("undelivered:" <> message_id)

        if open_for(:report, "message_id", message_id) == [] do
          open!(actor, %{
            kind: :report,
            summary: summary,
            refs: %{
              "about" => "undelivered",
              "message_id" => message_id,
              "session_id" => session_id
            }
          })
        end

        {:ok, message_id}
      end)

    :ok
  end

  @doc """
  The items open at `now`, oldest first. Options: `:kind` and
  `:project_id`.
  """
  @spec list_open(DateTime.t(), keyword()) :: [Item.t()]
  def list_open(now, opts \\ []) do
    query =
      from i in Item,
        where: i.status == :open and i.inserted_at <= ^now,
        order_by: [asc: i.inserted_at]

    opts
    |> Keyword.take([:kind, :project_id])
    |> Enum.reduce(query, fn {field, value}, q ->
      from i in q, where: field(i, ^field) == ^value
    end)
    |> Repo.all()
  end

  @doc "One item, or nil."
  @spec get(String.t()) :: Item.t() | nil
  def get(id), do: Repo.get(Item, id)

  @doc """
  Locks the decision before any agent or project row in the ledger transaction.
  Ordinary saves have no pending item.
  """
  @spec lock_open(Item.t() | nil) :: :ok | {:error, :not_found | :settled}
  def lock_open(nil), do: :ok

  def lock_open(%Item{id: id}) do
    case Repo.one(from i in Item, where: i.id == ^id, select: i.status, lock: "FOR UPDATE") do
      :open -> :ok
      :settled -> {:error, :settled}
      nil -> {:error, :not_found}
    end
  end

  @doc "The open items of `kind` whose refs hold `key` set to `value`."
  @spec open_for(atom(), String.t(), term()) :: [Item.t()]
  def open_for(kind, key, value) do
    Repo.all(
      from i in Item,
        where:
          i.kind == ^kind and i.status == :open and
            fragment("?->>? = ?", i.refs, ^key, ^to_string(value)),
        order_by: [asc: i.inserted_at]
    )
  end

  @doc "Open agent-changed items for these fact IDs, oldest first."
  @spec open_agent_changed_for_facts([String.t()]) :: [Item.t()]
  def open_agent_changed_for_facts(fact_ids) do
    Repo.all(
      from i in Item,
        where:
          i.kind == :agent_changed and i.status == :open and
            type(fragment("?->>'fact_id'", i.refs), :string) in ^fact_ids,
        order_by: [asc: i.inserted_at]
    )
  end

  @doc "Open items for this conflict, oldest first."
  @spec open_for_conflict(String.t()) :: [Item.t()]
  def open_for_conflict(conflict_id) do
    Repo.all(
      from i in Item,
        where:
          i.kind == :conflict and i.status == :open and
            fragment("?->>'conflict_id' = ?", i.refs, ^conflict_id),
        order_by: [asc: i.inserted_at]
    )
  end

  @doc false
  @spec settle_confirmed_facts!(Ledger.Change.t(), [String.t()], DateTime.t()) :: :ok
  def settle_confirmed_facts!(change, fact_ids, now) do
    from(i in Item,
      join: f in Fact,
      on: fragment("?->>'fact_id'", i.refs) == type(f.id, :string),
      where: i.kind == :agent_changed and i.status == :open and f.id in ^fact_ids,
      update: [
        set: [
          status: :settled,
          settled_change_id: ^change.id,
          settled_at: ^now,
          receipt: fragment("'Confirmed ' || ? || '.'", f.ref),
          updated_at: ^now
        ]
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  @doc """
  Settles `item` inside the running ledger change, recording the change
  and the receipt. An item already settled is left as it is.
  """
  @spec settle!(Ledger.Change.t(), Item.t(), String.t() | nil) :: Item.t()
  def settle!(change, %Item{status: :open} = item, receipt) do
    item
    |> Ecto.Changeset.change(
      status: :settled,
      settled_change_id: change.id,
      settled_at: DateTime.utc_now(),
      receipt: receipt
    )
    |> Repo.update!()
  end

  def settle!(_change, %Item{} = item, _receipt), do: item

  @doc """
  Settles an item as its own change, for an item the owner dismisses or thumbs
  up with nothing else to write.
  """
  @spec settle(Ledger.actor(), String.t(), String.t() | nil) ::
          {:ok, Item.t()} | {:error, :not_found | :settled}
  def settle(actor, item_id, receipt \\ nil) do
    case get(item_id) do
      nil ->
        {:error, :not_found}

      %Item{status: :settled} ->
        {:error, :settled}

      item ->
        texts = %{receipt: {Item, :receipt, receipt}}

        actor
        |> Ledger.transact(
          "Settled: " <> item.summary,
          fn change ->
            with :ok <- lock_open(item) do
              {:ok, settle!(change, item, change.texts.receipt)}
            end
          end,
          texts: texts
        )
        |> unwrap()
    end
  end

  @doc """
  Settles multiple safe, non-irreversible open items atomically under one
  shared ledger `change_id`, so a single Undo restores the entire batch.

  Refuses with `{:error, :unsafe_item}` (and settles nothing) if any open
  item in `ids` is not in `batch_safe_kinds/0` (or the caller's narrower
  `:allowed_kinds` subset). Only the owner may call this.

  Options:
    * `:actor` - defaults to `:owner`
    * `:reason` - ledger change reason
    * `:allowed_kinds` - optional subset of `batch_safe_kinds/0`
    * `:before_settle` - optional `(change, open_items -> {:ok, map()} | {:error, term()})`
  """
  @spec settle_batch(
          [String.t()],
          String.t() | atom() | (Item.t(), map() -> String.t() | nil) | nil,
          keyword()
        ) ::
          {:ok, %{change_id: String.t(), items: [Item.t()], count: pos_integer()}}
          | {:error, :owner_only | :empty | :nothing_to_settle | :unsafe_item | term()}
  def settle_batch(ids, resolution \\ nil, opts \\ []) do
    actor = Keyword.get(opts, :actor, :owner)

    with :ok <- owner_only(actor),
         [_ | _] = uuids <- cast_uuids(ids) do
      allowed = allowed_batch_kinds(Keyword.get(opts, :allowed_kinds))
      normalized = normalize_resolution(resolution)
      texts = if is_binary(normalized), do: %{receipt: {Item, :receipt, normalized}}, else: %{}
      reason = Keyword.get(opts, :reason) || default_batch_reason(length(uuids))
      before_settle = Keyword.get(opts, :before_settle)

      actor
      |> Ledger.transact(
        reason,
        fn change ->
          items =
            Repo.all(
              from i in Item,
                where: i.id in ^uuids,
                order_by: [asc: i.id],
                lock: "FOR UPDATE"
            )

          open = Enum.filter(items, &(&1.status == :open))

          cond do
            open == [] ->
              {:error, :nothing_to_settle}

            Enum.any?(open, &(&1.kind not in allowed)) ->
              {:error, :unsafe_item}

            true ->
              with {:ok, extra} <- run_before_settle(before_settle, change, open) do
                settled =
                  Enum.map(open, fn item ->
                    settle!(change, item, resolve_batch_receipt(normalized, change, item, extra))
                  end)

                {:ok, {settled, extra}}
              end
          end
        end,
        texts: texts,
        screen_reason: false
      )
      |> case do
        {:ok, {change, {settled, extra}}} ->
          {:ok, Map.merge(extra, %{change_id: change.id, items: settled, count: length(settled)})}

        {:error, _reason} = error ->
          error
      end
    else
      [] -> {:error, :empty}
      {:error, _reason} = error -> error
    end
  end

  defp cast_uuids(ids) do
    for id <- List.wrap(ids), {:ok, uuid} <- [Ecto.UUID.cast(id)], uniq: true, do: uuid
  end

  defp allowed_batch_kinds(nil), do: @batch_safe_kinds

  defp allowed_batch_kinds(kinds) when is_list(kinds),
    do: Enum.filter(kinds, &(&1 in @batch_safe_kinds))

  defp normalize_resolution(nil), do: nil
  defp normalize_resolution(text) when is_binary(text), do: text
  defp normalize_resolution(fun) when is_function(fun, 2), do: fun
  defp normalize_resolution(:thumbs_up), do: "Thumbs up."
  defp normalize_resolution(atom) when atom in [:read, :ack, :mark_handled], do: "Read on home."
  defp normalize_resolution(atom) when atom in [:clear_stale, :stale], do: "Cleared stale item."
  defp normalize_resolution(:dismiss), do: "Dismissed on home."
  defp normalize_resolution(atom) when is_atom(atom), do: Atom.to_string(atom)

  defp default_batch_reason(1), do: "Settled 1 item on home"
  defp default_batch_reason(n), do: "Settled #{n} items on home"

  defp run_before_settle(nil, _change, _items), do: {:ok, %{}}
  defp run_before_settle(fun, change, items) when is_function(fun, 2), do: fun.(change, items)

  defp resolve_batch_receipt(fun, _change, item, extra) when is_function(fun, 2),
    do: fun.(item, extra)

  defp resolve_batch_receipt(text, change, _item, _extra) when is_binary(text),
    do: Map.get(change.texts, :receipt, text)

  defp resolve_batch_receipt(_nil, _change, _item, _extra), do: nil

  @doc """
  The owner's Restore on an `agent_changed` item: puts back the agent version,
  with the name and project the agent had, or the project fields from before
  the change, and settles the item in the same change. The usual checks
  apply. A competing decision returns `{:error, :settled}`. A separate edit
  returns `{:error, {:stale, current}}` while the item remains open.
  Only the owner restores. Other actors receive `{:error, :owner_only}`.
  """
  @spec restore(Ledger.actor(), String.t()) :: {:ok, term()} | {:error, term()}
  def restore(actor, item_id) do
    with :ok <- owner_only(actor) do
      case get(item_id) do
        %Item{kind: :agent_changed, status: :open, refs: %{"agent_id" => agent_id} = refs} = item ->
          Agents.restore_version(actor, agent_id, refs["restore_to"], refs["version"],
            item: item,
            agent_attrs: agent_attrs(refs["from"])
          )

        %Item{kind: :agent_changed, status: :open, refs: %{"project_id" => id, "from" => from}} =
            item ->
          Projects.update(actor, id, project_from(from), item: item)

        nil ->
          {:error, :not_found}

        %Item{kind: :agent_changed, status: :settled} ->
          {:error, :settled}

        _item ->
          {:error, :nothing_to_restore}
      end
    end
  end

  @doc """
  What an `agent_changed` item changed, one `%{label:, from:, to:}` a field,
  as text. A long text gives only the lines that differ. A field that holds an
  id is left out, and so is all of a changed fact, since the summary says both.
  """
  @spec changes(Item.t()) :: [%{label: String.t(), from: String.t(), to: String.t()}]
  def changes(%Item{kind: :agent_changed, refs: %{"agent_id" => id, "fields" => fields} = refs}) do
    was = Repo.get_by(Agents.Version, agent_id: id, n: refs["restore_to"])
    now = Repo.get_by(Agents.Version, agent_id: id, n: refs["version"])

    if was && now do
      from = Map.merge(texts(was), refs["from"] || %{})
      to = Map.put(texts(now), "name", (Agents.get(id) || %{name: nil}).name)
      changed(fields, from, to)
    else
      []
    end
  end

  def changes(%Item{
        kind: :agent_changed,
        refs: %{"fields" => fields, "from" => %{} = from, "to" => %{} = to}
      }),
      do: changed(fields, from, to)

  def changes(_item), do: []

  defp texts(version), do: Map.new(Map.from_struct(version), fn {k, v} -> {to_string(k), v} end)

  defp changed(fields, from, to) do
    for field <- fields, not String.ends_with?(field, "_id") do
      {was, now} = differing(text(from[field]), text(to[field]))
      %{label: field |> String.replace("_", " ") |> String.capitalize(), from: was, to: now}
    end
  end

  defp differing(was, now) do
    {old, new} = {String.split(was, "\n"), String.split(now, "\n")}

    if length(old) > 1 or length(new) > 1,
      do: {cut(Enum.join(old -- new, "\n")), cut(Enum.join(new -- old, "\n"))},
      else: {cut(was), cut(now)}
  end

  defp cut(text), do: String.slice(text, 0, 600)

  defp text(nil), do: ""
  defp text(true), do: "on"
  defp text(false), do: "off"
  defp text(list) when is_list(list), do: Enum.map_join(list, ", ", &text/1)
  defp text(map) when is_map(map), do: Jason.encode!(map)
  defp text(value), do: to_string(value)

  defp owner_only(:owner), do: :ok
  defp owner_only({:owner, _id}), do: :ok
  defp owner_only(_actor), do: {:error, :owner_only}

  # The agent row's name and project before the change, when it changed them.
  defp agent_attrs(%{} = from) do
    for {key, field} <- [{"name", :name}, {"project_id", :project_id}],
        Map.has_key?(from, key),
        into: %{},
        do: {field, from[key]}
  end

  defp agent_attrs(_from), do: %{}

  # An item from before B2 names only the domain it moved from.
  defp project_from(domain) when is_binary(domain), do: %{"domain" => domain}
  defp project_from(%{} = from), do: from

  @doc "How an actor reads in an item's text."
  @spec who(Ledger.actor()) :: String.t()
  def who(:owner), do: "You"
  def who({:owner, _id}), do: "You"
  def who({:system, _name}), do: "Ontic"
  def who({:backfill, _run}), do: "The backfill"

  def who({:remote_agent, peer, agent, _session, _domain}),
    do: Ledger.Change.remote_agent("#{peer}/#{agent}")

  def who({:agent, ref, _session, _turn}) do
    case Agents.get(ref) do
      nil -> "An agent"
      agent -> agent.name
    end
  end

  @doc "The agent id of an agent actor, else nil."
  @spec agent_id(Ledger.actor()) :: String.t() | nil
  def agent_id({:agent, ref, _session, _turn}) do
    if agent = Agents.get(ref), do: agent.id
  end

  def agent_id(_actor), do: nil

  defp unwrap({:ok, {_change, result}}), do: {:ok, result}
  defp unwrap({:error, _reason} = error), do: error
end
