defmodule Ontic.Settings.Resolve do
  @moduledoc "Why this choice? Project edits override workspace edits, then built-in defaults."
  alias Ontic.Repo
  alias Ontic.Repo.Dialect
  alias Ontic.Settings.{Head, Revision, Schema}

  def warm do
    refresh()
  rescue
    error ->
      if Dialect.missing_table?(error),
        do: :persistent_term.erase(cache_key()),
        else: reraise(error, __STACKTRACE__)
  end

  def refresh do
    before = :persistent_term.get(cache_key(), %{})
    heads = load()
    :persistent_term.put(cache_key(), heads)
    notify(before, heads)
  end

  def subscribe,
    do: Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Env.test_topic("workspace_limits"))

  @doc "Hears :shortcuts_changed when the owner changed a keyboard shortcut."
  def subscribe_shortcuts,
    do: Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Env.test_topic("shortcuts"))

  defp notify(before, heads) do
    old = resolve_for(before, nil)
    current = resolve_for(heads, nil)

    changed = diff(old, current)
    changes = Map.take(changed, Map.keys(Schema.limits()))

    if changed["shortcuts"] do
      topic = Ontic.Env.test_topic("shortcuts")
      Phoenix.PubSub.broadcast(Ontic.PubSub, topic, :shortcuts_changed)
    end

    if changed["terminals"], do: Ontic.Terminals.switched(current["terminals"].value)
    if changed["temporary"], do: Ontic.Fleet.Copies.switched()
    Ontic.Safety.Switches.switched(changed)

    if changes != %{} do
      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Ontic.Env.test_topic("workspace_limits"),
        {:workspace_limits, changes}
      )
    end

    :ok
  end

  @doc """
  Reads the committed choices now, for a caller that goes on with what it just saved: the
  listener hears of it a moment later. A test's sandbox has its own write already.
  """
  def catch_up, do: if(sandbox_slot(), do: :ok, else: refresh())

  # Sandbox writes never reach the PostgreSQL listener. Each test owns one
  # cache entry and shares it only with processes inheriting its TestEnv.
  @doc false
  def sandbox_write(%Revision{scope: "workspace"} = revision) do
    if slot = sandbox_slot() do
      {table, key} = slot
      before = sandbox_heads(slot)
      head = %{version: revision.version, values: Revision.public_values(revision)}
      heads = %{"workspace" => head}
      :ets.insert(table, {key, heads})
      notify(before, heads)
    else
      :ok
    end
  end

  def sandbox_write(_), do: :ok

  defp committed_heads do
    case sandbox_slot() do
      nil -> :persistent_term.get(cache_key(), nil) || load()
      slot -> sandbox_heads(slot)
    end
  end

  defp sandbox_slot do
    case Ontic.Env.get(__MODULE__, nil) do
      {_, {:cache, pid, _}} when node(pid) != node() -> nil
      {table, _} = slot -> if :ets.whereis(table) != :undefined, do: slot
      nil -> nil
    end
  end

  defp sandbox_heads({table, key}), do: :ets.lookup_element(table, key, 2, %{})

  defp cache_key, do: {__MODULE__, Repo.get_dynamic_repo()}

  defp load do
    Map.new(Repo.all(Head.revisions()), fn revision ->
      {revision.scope, %{version: revision.version, values: Revision.public_values(revision)}}
    end)
  end

  def explain(project_id \\ nil) do
    resolve_for(load(), project_id)
  end

  @doc "The last committed choices seen by the ledger listener."
  def committed(project_id \\ nil) do
    resolve_for(committed_heads(), project_id)
  end

  defp resolve_for(heads, project_id) do
    resolve([{"project", heads[project_id]}, {"workspace", heads["workspace"]}])
  end

  defp resolve(layers) do
    Map.new(Schema.defaults(), fn {key, default} ->
      fallback = %{source: "default", version: 0, value: default}

      choice =
        Enum.find_value(layers, fallback, fn {source, revision} ->
          if revision && Map.has_key?(revision.values, key),
            do: %{source: source, version: revision.version, value: revision.values[key]}
        end)

      {key, choice}
    end)
  end

  def export(project_id \\ nil),
    do: Map.new(explain(project_id), fn {k, choice} -> {k, choice.value} end)

  def diff(before, after_choices) do
    for key <- Map.keys(Schema.defaults()),
        before[key].value != after_choices[key].value,
        into: %{} do
      {key, %{before: before[key], after: after_choices[key]}}
    end
  end
end
