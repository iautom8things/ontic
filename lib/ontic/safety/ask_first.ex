defmodule Ontic.Safety.AskFirst do
  @moduledoc """
  What keeps an agent that asks first from ending in Run free
  (ontic.web.shell.req.safety_page, ontic.workers.keeps_ask).

  The owner has two switches for it on /settings/safety. "Agents run free" sets every agent,
  thread, worker and helper (`switch/2`). From then on the machine has a pick, and new agents
  start as it says (`default/1`). "Agents that ask can start free ones" is the switch
  `:ask_first` of `Ontic.Safety.Switches`. While it is off, what a session that asks starts asks
  too, also on a linked machine, which gets the word "ask" with the start.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Helpers, Ledger, Repo, Settings}
  alias Ontic.Fleet.Protocol
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Safety.Switches
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @type permission :: :ask | :run_free

  @doc "Whether an agent that asks can start one that runs free, and turn on Run free for one."
  @spec starts_free?() :: boolean()
  def starts_free?, do: Switches.on?(:ask_first)

  @doc "Whether what `session` starts has to ask, as it does itself."
  @spec keeps?(Session.t() | nil) :: boolean()
  def keeps?(nil), do: false
  def keeps?(session), do: not starts_free?() and Helpers.permission(session) == :ask

  @doc """
  The same for a caller of `Ontic.Workers`. One on a linked machine has `ask?` when that
  machine sent the word, which counts whatever the switch here says.
  """
  @spec caller?(map()) :: boolean()
  def caller?(%{ask?: true}), do: true
  def caller?(%{session_id: "" <> _ = id}), do: Session |> Repo.get(id) |> keeps?()
  def caller?(_caller), do: false

  @doc "Whether the linked machine `name` keeps the word \"ask\", or why nothing goes there."
  @spec there(String.t()) :: :ok | {:error, String.t()}
  # copy: agent
  def there(name) do
    case Protocol.has?(name, :ask_first) do
      true ->
        :ok

      false ->
        {:error,
         "You ask first, so what you start has to ask too, and #{name} runs an older Ontic that cannot keep that. Nothing started there. Update it there first."}

      nil ->
        {:error,
         "You ask first, so what you start has to ask too, and this machine has not heard from #{name} yet whether it can keep that. Nothing started there. Try again once it is online."}
    end
  end

  @doc "Whether the owner picked how agents run here, with a preset or by hand."
  @spec picked?() :: boolean()
  def picked?, do: setting("safety_preset") != nil

  @doc "What a new agent starts with: the owner's pick, or `today` before there is one."
  @spec default(permission()) :: permission()
  def default(today) do
    cond do
      not picked?() -> today
      setting("permission") == "run_free" -> :run_free
      true -> :ask
    end
  end

  defp setting(key), do: Settings.Resolve.committed()[key].value

  @doc """
  Makes every agent, thread, worker and helper run free or ask first, also those that wait or
  ended, since each of them can start again. New agents follow.
  """
  @spec switch(Ledger.actor(), boolean()) :: :ok | {:error, term()}
  def switch(:owner, free?) when is_boolean(free?) do
    permission = if free?, do: :run_free, else: :ask
    by_hand = if picked?(), do: %{}, else: %{"safety_preset" => "by_hand"}
    saved = Map.put(by_hand, "permission", to_string(permission))

    with :ok <- Settings.put_now(:owner, saved) do
      :ok = rows(permission)
      # One that cannot be saved keeps none of the others from it.
      failed = agents(permission)
      :ok = sessions(permission)
      Switches.tell(:run_free, free?)
      List.first(failed, :ok)
    end
  end

  def switch(_agent_or_system, _free?), do: {:error, :owner_only}

  # A worker without a pick takes Run free from whoever started it, so each one gets its own.
  defp rows(permission) do
    words = if permission == :ask, do: "ask first", else: "run free"

    {:ok, _} =
      Ledger.transact(:owner, "Made all threads and workers #{words}", fn _change ->
        Repo.update_all(from(t in Thread, where: t.permission != ^permission),
          set: [permission: permission, updated_at: DateTime.utc_now()]
        )

        # Their `updated_at` says when one failed and since when one waits, so it stays.
        Repo.update_all(
          from(w in Worker, where: is_nil(w.permission) or w.permission != ^permission),
          set: [permission: permission]
        )

        {:ok, nil}
      end)

    :ok
  end

  defp agents(permission) do
    agents = Agents.list(include_archived: true)
    versions = Agents.current_versions(agents)

    for agent <- agents,
        versions[agent.id].permission != permission,
        {:error, _reason} = failed <- [save(agent, permission, 2)],
        do: failed
  end

  # Another save can land between the read and the write.
  defp save(agent, permission, tries) do
    case Agents.update(:owner, agent, %{permission: permission}, agent.version) do
      {:error, {:stale, _n}} when tries > 1 ->
        agent.id |> Agents.get() |> save(permission, tries - 1)

      {:error, :no_change} ->
        :ok

      other ->
        other
    end
  end

  # An ended helper that is opened again runs in the mode of its row. An ended chat or worker
  # starts a new one. A machine can have thousands of ended helpers, so they change in one go.
  defp sessions(permission) do
    _ = ended_helpers(permission)

    sessions =
      Repo.all(
        from s in Session, where: s.kind in [:chat, :worker, :helper] and s.status != :ended
      )

    for session <- sessions,
        Helpers.permission(session) != permission or (permission == :ask and runs_free?(session)),
        do: Helpers.set_permission(session.id, permission)

    :ok
  end

  @doc "Whether the gate lets the live `session` run free now, whatever its record says."
  @spec runs_free?(Session.t()) :: boolean()
  def runs_free?(session), do: Gate.run_free?(Rows.get(session.id) || %{})

  defp ended_helpers(:ask) do
    Repo.update_all(
      from(s in Session,
        where: s.kind == :helper and s.status == :ended,
        where: is_nil(s.mode) or s.mode != :ask
      ),
      set: [mode: :ask]
    )
  end

  defp ended_helpers(:run_free) do
    Repo.update_all(
      from(s in Session,
        where: s.kind == :helper and s.status == :ended,
        where: is_nil(s.mode) or s.mode == :ask
      ),
      set: [mode: :gate_answered]
    )
  end
end
