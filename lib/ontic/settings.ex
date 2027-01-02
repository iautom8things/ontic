defmodule Ontic.Settings do
  @moduledoc """
  Each scope (:workspace or {:project, uuid}) has one version across all its keys.
  Version zero inherits everything. Undo and restore append a new version.
  """
  import Ecto.Query
  alias Ontic.{Ledger, Repo, Secrets}
  alias Ontic.Settings.{Head, Resolve, Revision, Schema, SessionRef}

  # Each limit's name as an atom, made while this compiles. Nothing else may have named it yet.
  @limit_keys Enum.map(Schema.limits(), fn {name, _range} -> {name, String.to_atom(name)} end)

  def current(scope) do
    {name, _} = scope_key(scope)

    case Head.current(name) do
      nil -> nil
      revision -> %{revision | values: Schema.decode(revision.values)}
    end
  end

  @doc "A workspace limit: the value saved on the page, else `default_limit/1`."
  def limit(key) when is_atom(key) do
    case Map.fetch!(Resolve.committed(), Atom.to_string(key)) do
      %{source: "default"} -> default_limit(key)
      %{value: value} -> value
    end
  end

  @doc "Every workspace limit as it stands now, with the version to change them by."
  @spec limits() :: {%{String.t() => integer()}, non_neg_integer()}
  def limits do
    head = current(:workspace)
    saved = if head, do: Revision.public_values(head), else: %{}

    values =
      Map.new(@limit_keys, fn {name, key} -> {name, saved[name] || default_limit(key)} end)

    {values, (head && head.version) || 0}
  end

  @doc "A limit nobody saved on the page: the config file's value, else the built-in one."
  def default_limit(key) when is_atom(key) do
    name = Atom.to_string(key)
    value = Ontic.Env.get(key, nil)

    if Schema.limit?(name, value),
      do: value,
      else: configured(key) || Schema.defaults()[name]
  end

  # Where a config file set these before they were settings. Taken as written:
  # a worker cap of 0 there keeps every worker in the queue.
  defp configured(:helper_cap), do: Ontic.Env.get(:helper_limit, nil)
  defp configured(:helper_max), do: Ontic.Env.get(Ontic.Helpers, [])[:max_helpers]
  defp configured(:worker_cap), do: Ontic.Env.get(Ontic.Workers, [])[:cap]
  defp configured(:house_daily_cap), do: Ontic.Env.get(Ontic.House, [])[:daily_cap]
  defp configured(_), do: nil

  @doc """
  Whether `actor` may use the switches of this machine: the owner, and an agent here or on a
  linked machine, whose tool (`Ontic.Tools.Machine`) asks which agents those are.
  """
  @spec switches?(Ledger.actor()) :: boolean()
  def switches?(:owner), do: true
  def switches?({:agent, _agent, _session, _turn}), do: true
  def switches?({:remote_agent, _peer, _agent, _session, _domain}), do: true
  def switches?(_other), do: false

  def put(actor, scope, key, value, expected_version),
    do: put_all(actor, scope, %{Schema.canonical(key) => value}, expected_version)

  defp put_all(actor, scope, changes, expected_version) do
    {name, _} = scope_key(scope)

    with true <- Enum.all?(changes, fn {key, value} -> Schema.valid?(name, key, value) end),
         :ok <- screen(changes) do
      edit(actor, scope, expected_version, fn previous ->
        values = if previous, do: previous.values, else: %{}
        {:ok, Map.merge(values, changes)}
      end)
    else
      false -> {:error, :invalid_settings}
      error -> error
    end
  end

  @doc """
  Saves one workspace setting whatever its version is, for a switch, and makes it count at once.
  """
  @spec put_now(Ledger.actor(), String.t(), term()) :: :ok | {:error, term()}
  def put_now(actor, key, value), do: put_now(actor, %{key => value})

  @doc "The same for several settings in one change."
  @spec put_now(Ledger.actor(), %{String.t() => term()}) :: :ok | {:error, term()}
  def put_now(actor, changes) when is_map(changes), do: try_now(actor, changes, 2)

  # Another change of the settings can land between the read and the write.
  defp try_now(actor, changes, tries) do
    head = current(:workspace)

    case put_all(actor, :workspace, changes, (head && head.version) || 0) do
      {:error, {:stale, _}} when tries > 1 -> try_now(actor, changes, tries - 1)
      {:error, why} -> {:error, why}
      _saved -> Resolve.catch_up()
    end
  end

  @doc """
  The same in the transaction that the caller has open, so they are saved with its other writes or
  not at all. They count once it commits. Nothing screens them, so they are never typed words.
  """
  @spec put_within!(Ledger.actor(), %{String.t() => term()}) :: :ok
  def put_within!(_actor, changes) when changes == %{}, do: :ok

  def put_within!(actor, changes) do
    Repo.advisory_lock!("settings:workspace")
    head = current(:workspace)
    values = if head, do: head.values, else: %{}

    {:ok, _saved} =
      edit(actor, :workspace, (head && head.version) || 0, fn _previous ->
        {:ok, Map.merge(values, changes)}
      end)

    Repo.after_commit(&Resolve.catch_up/0)
  end

  def put_limits(_actor, changes, _expected_version) when changes == %{}, do: {:ok, :unchanged}

  def put_limits(actor, changes, expected_version) do
    if Enum.all?(changes, fn {key, value} -> Schema.limit?(key, value) end) do
      edit(actor, :workspace, expected_version, fn previous ->
        values = if previous, do: previous.values, else: %{}
        {:ok, Map.merge(values, Schema.normalize(changes))}
      end)
    else
      {:error, :invalid_settings}
    end
  end

  @doc "Raise a workspace limit under the same lock and ledger change as its approval."
  def raise_limit(change, key, needed) do
    key = Schema.canonical(key)

    cond do
      not Schema.limit?(key, needed) ->
        {:error, :invalid_settings}

      true ->
        Repo.advisory_lock!("settings:workspace")
        head = current(:workspace)
        values = if head, do: head.values, else: %{}

        saved = Map.get_lazy(values, key, fn -> default_limit(String.to_existing_atom(key)) end)

        if saved >= needed do
          :ok
        else
          build = fn _ -> {:ok, Map.put(values, key, needed)} end

          with {:ok, _} <-
                 edit(:owner, :workspace, (head && head.version) || 0, build, within: change),
               do: :ok
        end
    end
  end

  # Keep quotes intact and batch the raw leaves into one scanner invocation.
  defp screen(values) do
    case Secrets.screen(Enum.join(screen_lines(nil, values), "\n")) do
      :clean -> :ok
      _ -> {:error, :unsafe_text}
    end
  end

  defp screen_lines(_, values) when is_map(values) do
    Enum.flat_map(values, fn {key, value} -> [key | screen_lines(key, value)] end)
  end

  defp screen_lines(key, values) when is_list(values),
    do: Enum.flat_map(values, &screen_lines(key, &1))

  defp screen_lines(key, value) when is_binary(value), do: [value, ~s(#{key}="#{value}")]
  defp screen_lines(_, _), do: []

  @doc false
  def initialize(actor, :keep_this_setup) do
    {values, private} = Ontic.Settings.Import.snapshot()

    snapshot = Map.put(values, "private", private)

    with :ok <- Schema.validate("workspace", values), :ok <- screen(snapshot) do
      edit(actor, :workspace, 0, fn _ -> {:ok, snapshot} end)
    end
  end

  def initialize(actor, values) do
    with :ok <- Schema.validate("workspace", values), :ok <- screen(values) do
      edit(actor, :workspace, 0, fn _ -> {:ok, values} end)
    end
  end

  def undo(actor, scope, version) do
    case current(scope) do
      %Revision{version: ^version, change_id: change_id} ->
        restore(actor, scope, version - 1, version, undoes_change_id: change_id)

      %Revision{version: actual} ->
        {:error, {:stale, actual}}

      nil when version == 0 ->
        {:error, :unknown_revision}

      nil ->
        {:error, {:stale, 0}}
    end
  end

  def restore(actor, scope, target, expected_version) when is_integer(target) do
    restore(actor, scope, target, expected_version, [])
  end

  defp restore(actor, scope, target, expected_version, opts) do
    {name, _} = scope_key(scope)

    edit(
      actor,
      scope,
      expected_version,
      fn
        %Revision{scope: ^name} when target == 0 ->
          {:ok, %{}}

        %Revision{scope: ^name} when target > 0 ->
          case Repo.get_by(Revision, scope: name, version: target) do
            nil -> {:error, :unknown_revision}
            revision -> {:ok, Schema.decode(revision.values)}
          end

        _ ->
          {:error, :unknown_revision}
      end,
      Keyword.put(opts, :restores_ref, "setting_revisions:#{name}:#{target}")
    )
  end

  defp edit(actor, scope, expected, build, opts \\ []) do
    {name, project_id} = scope_key(scope)

    Ledger.transact(
      actor,
      "Changed settings",
      fn change ->
        Repo.advisory_lock!("settings:" <> name)
        previous = current(scope)
        version = if previous, do: previous.version, else: 0

        with true <- version === expected,
             {:ok, values} <- build.(previous),
             # Preserve unknown keys from newer revisions. New input is validated at entry.
             :ok <-
               Schema.validate(
                 name,
                 Map.take(Schema.normalize(values), Map.keys(Schema.defaults()))
               ) do
          revision =
            Repo.insert!(%Revision{
              scope: name,
              project_id: project_id,
              version: version + 1,
              values: Schema.encode(values),
              change_id: change.id
            })

          Repo.insert!(%Head{scope: name, project_id: project_id, revision_id: revision.id},
            conflict_target: :scope,
            on_conflict: {:replace, [:revision_id, :updated_at]}
          )

          {:ok, %{revision | values: Schema.decode(revision.values)}}
        else
          false -> {:error, {:stale, version}}
          error -> error
        end
      end,
      opts
    )
    |> tap(fn
      {:ok, {_, revision}} -> Resolve.sandbox_write(revision)
      _ -> :ok
    end)
  end

  defp scope_key(:workspace), do: {"workspace", nil}

  defp scope_key({:project, id}) do
    uuid = Ecto.UUID.cast!(id)
    {uuid, uuid}
  end

  @doc false
  def pin!(session) do
    scopes = Enum.reject(["workspace", session.project_id], &is_nil/1)
    ids = Repo.all(from h in Head, where: h.scope in ^scopes, select: h.revision_id)

    if ids != [] do
      {:ok, _} =
        Ledger.transact({:system, :runtime}, "Recorded session settings", fn _ ->
          now = DateTime.utc_now()

          rows =
            for id <- ids do
              %{
                id: Ecto.UUID.generate(version: 7),
                inserted_at: now,
                session_id: session.id,
                project_id: session.project_id,
                revision_id: id
              }
            end

          Repo.insert_all(SessionRef, rows)
          {:ok, :pinned}
        end)
    end

    session
  end
end
