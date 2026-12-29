defmodule Ontic.Ledger.Listener do
  @moduledoc """
  Turns committed changes into page broadcasts. `Ontic.Ledger.transact/4`
  queues each change's id with `Ontic.Repo.after_commit/1`, which sends it here
  once the outermost transaction commits, so a rolled-back change never reaches
  a page. The listener then reads the tables and projects the change touched.
  A commit from another OS process (psql, a migration, another VM) is not
  announced; the caches pick it up when the listener next starts.

  For each change it:

    * refreshes `Ontic.Look.Cache` when the change touched the look, then
      broadcasts `{:look_changed, n, who, what, labels}` on `look` for the version
      the change wrote;
    * refreshes `Ontic.Settings.Resolve` when a settings head moves;
    * refreshes `Ontic.Spaces`' cache when the change touched `spaces`;
    * broadcasts `{:ledger_changed, notice}` once on every topic the touched
      tables declare (`Ontic.Ledger.Schema`), with `project:<id>` for each
      project of a table that declares `:project`.

  `{:policy_correction, session_id, row_id}` goes to that worker's session.

  It warms the caches as it starts. Its name is registered before that, so a
  commit during the warm-up waits in the mailbox, and the warm-up reads any
  commit from before it. No other code broadcasts a committed change.

  A message that raises, as on a database timeout, is logged and tried once
  more a second later, so the ones behind it still go out. A second raise
  crashes the listener, and its supervisor starts it again with warm caches.

  Options: `:name` and `:repo` (a dynamic repo for `Ontic.Repo`).
  """
  use GenServer

  require Logger

  alias Ontic.Look
  alias Ontic.Ledger.Schema
  alias OnticWeb.Live.Look, as: LookHook

  @retry_ms 1_000
  @look_tables ["look_tokens", "look_versions", "look_preset_revisions"]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl GenServer
  def init(opts) do
    if repo = opts[:repo], do: Ontic.Repo.put_dynamic_repo(repo)

    Look.Cache.warm()
    Ontic.Spaces.warm()
    Ontic.Settings.Resolve.warm()
    Ontic.Events.warm()
    if Process.whereis(Ontic.Runtime.Registry), do: Ontic.Ontology.Impact.dispatch()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info({:retry, message}, state) do
    handle(message)
    {:noreply, state}
  end

  def handle_info(message, state) do
    handle(message)
    {:noreply, state}
  catch
    kind, reason ->
      Logger.error(
        "Ontic.Ledger.Listener: trying #{inspect(message)} again: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      Process.send_after(self(), {:retry, message}, @retry_ms)
      {:noreply, state}
  end

  defp handle({:change, id}), do: id |> Ontic.Ledger.notice() |> publish()

  defp handle({:policy_correction, session, row}) do
    if pid = Ontic.Runtime.whereis(session), do: send(pid, {:policy_correction, row})
  end

  defp handle(_message), do: :ok

  @doc false
  def publish(notice) do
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
