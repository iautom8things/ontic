defmodule Ontic.Ledger.Listener do
  @moduledoc """
  Turns committed changes into page broadcasts. It holds its own
  `Postgrex.Notifications` connection and LISTENs on `ontic_changes`, where
  a deferred trigger on `changes` sends each change's id, the tables it
  touched and its projects at commit. Postgres delivers only what commits, so
  a rolled-back change never reaches a page, and a commit from any connection
  (psql, a migration, another VM) reaches every page.

  For each notification it:

    * refreshes `Ontic.Look.Cache` when the change touched the look, then
      broadcasts `{:look_changed, n, who, what, labels}` on `look` for the version
      the change wrote;
    * refreshes `Ontic.Settings.Resolve` when a settings head moves;
    * refreshes `Ontic.Spaces`' cache when the change touched `spaces`;
    * broadcasts `{:ledger_changed, notice}` once on every topic the touched
      tables declare (`Ontic.Ledger.Schema`), with `project:<id>` for each
      project of a table that declares `:project`.

  It warms the caches once it is listening, so no commit falls between the
  warm-up and the first notification. No other code broadcasts a committed
  change. Its connection does not reconnect on its own: when Postgres goes
  away the listener exits with it, and its supervisor starts it again, which
  warms the cache over whatever committed while it was gone.

  Options: `:name`, `:repo` (a dynamic repo for `Ontic.Repo`) and
  `:connection` (Postgrex options over the repo's config).
  """
  use GenServer

  require Logger

  alias Ontic.Look
  alias Ontic.Ledger.Schema
  alias OnticWeb.Live.Look, as: LookHook

  @channel "ontic_changes"
  @look_tables ["look_tokens", "look_versions", "look_preset_revisions"]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl GenServer
  def init(opts) do
    if repo = opts[:repo], do: Ontic.Repo.put_dynamic_repo(repo)

    connection =
      Ontic.Repo.config()
      |> Keyword.drop([:pool, :pool_size, :name])
      |> Keyword.merge(Keyword.get(opts, :connection, []))
      |> Keyword.put(:auto_reconnect, false)

    {:ok, conn} = Postgrex.Notifications.start_link(connection)
    {:ok, _ref} = Postgrex.Notifications.listen(conn, @channel)
    {:ok, _} = Postgrex.Notifications.listen(conn, "ontic_impact")
    Look.Cache.warm()
    Ontic.Spaces.warm()
    Ontic.Settings.Resolve.warm()
    if Process.whereis(Ontic.Runtime.Registry), do: Ontic.Ontology.Impact.dispatch()
    {:ok, %{conn: conn}}
  end

  @impl GenServer
  def handle_info({:notification, _conn, _ref, @channel, payload}, state) do
    payload |> Ontic.Ledger.decode_notice() |> complete() |> dispatch()
    {:noreply, state}
  end

  def handle_info({:notification, _, _, "ontic_impact", payload}, state) do
    with [session, row] <- String.split(payload, "/"),
         {:ok, id} <- Ecto.UUID.cast(row),
         pid when is_pid(pid) <- Ontic.Runtime.whereis(session) do
      send(pid, {:policy_correction, id})
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A notice too long for pg_notify carries only the change id.
  defp complete(%{truncated: true, change_id: id}), do: Ontic.Ledger.notice(id)
  defp complete(notice), do: notice

  defp dispatch(notice) do
    notice = Map.delete(notice, :truncated)

    if Enum.any?(notice.tables, &(&1 in @look_tables)) do
      Look.Cache.refresh()

      case Look.version_for_change(notice.change_id) do
        nil ->
          :ok

        version ->
          labels = %{
            who: LookHook.who(version.who),
            did: LookHook.did(version),
            undo?: version.diff != []
          }

          broadcast("look", {:look_changed, version.n, version.who, version.what, labels})
      end
    end

    if "setting_heads" in notice.tables, do: Ontic.Settings.Resolve.refresh()
    if "spaces" in notice.tables, do: Ontic.Spaces.refresh()
    if "agents" in notice.tables, do: Ontic.Agents.Icon.clear_chief_pick()

    notice
    |> topics(Schema.modules())
    |> Enum.each(&broadcast(&1, {:ledger_changed, notice}))
  end

  @doc """
  The topics a notice reaches: each topic the touched tables' schemas declare
  among `modules`, with `project:<id>` for each of the notice's projects
  where a schema declares `:project`.
  """
  @spec topics(map(), [module()]) :: [String.t()]
  def topics(%{tables: tables, project_ids: project_ids}, modules) do
    for table <- tables,
        topic <- Schema.topics(table, modules),
        name <- names(topic, project_ids),
        uniq: true,
        do: name
  end

  defp names(:project, project_ids), do: Enum.map(project_ids, &"project:#{&1}")
  defp names(topic, _project_ids) when is_binary(topic), do: [topic]

  defp broadcast(topic, message), do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic, message)
end
