defmodule Ontic.Domains.Antigravity do
  @moduledoc """
  Writes down what was true of Antigravity's login before its name changed
  (ontic.domains.antigravity_login).

  Until 2026-12-28 Ontic called that login `personal` on every host but a starter and took
  it for personal, whatever account it was. Now it is `default`, as Claude's and Codex's own
  login, and its mark says whose it is. A login with no mark counts as work, so the new name
  must not start without one where the old one was personal.

  `upgrade!/0` runs with the seeds, before them, and once, which its change in the ledger
  tells. Old agents, threads and sessions keep the name they have, and its row.

    * A mark the old name has goes over to the new one, with its switch.
    * With no mark, a machine that has personal among its domains gets Personal.
    * On a machine that serves work only a mark that came from the name alone becomes Work,
      and so do the sessions stored as personal for it. It stays Personal when the owner or
      an agent set it, or when the machine holds anything else that is personal.

  Both names have the one mark, always. Two marks on one login would turn an old private
  thread into work as soon as it takes the new name.

  A row `default` may be there before, seeded by an older release from a host file that has
  the new name. The mark of the old name wins over it, unless the owner marked `default`.
  A mark that went over stays the owner's (`Ontic.Domains.AccountMarks`), so no linked
  machine's older mark takes its place.

  The change keeps the old values of each row it wrote, the sessions' too.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Bw.Boards
  alias Ontic.CommandRoutines.Routine
  alias Ontic.Domains.{AccountMarks, ProfileDomain}
  alias Ontic.{Instances, Ledger, Repo}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.Node
  alias Ontic.Projects.Project
  alias Ontic.Repo.Dialect
  alias Ontic.Schedules.Schedule
  alias Ontic.Sessions.Session
  alias Ontic.Spaces.Space
  alias Ontic.Threads.Thread
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Worker

  require Logger

  @old "personal"
  @new "default"
  @did "Antigravity's login is named default now"

  @spec upgrade!() :: :ok
  def upgrade! do
    {old, seeded} = {row(@old), row(@new)}

    if not done?() and (old != nil or used?() or (seeded == nil and before?())) do
      mark = mark(old, seeded)
      sessions = if mark == :work and Instances.work_default?(), do: stored_personal(), else: []

      if sessions != [],
        do: Logger.info("Antigravity: #{length(sessions)} sessions go from personal to work")

      reason =
        "#{@did}, marked #{mark}, #{@old} too. " <>
          "#{length(sessions)} sessions went from personal to work"

      {:ok, _} =
        Ledger.transact({:system, :seeds}, reason, fn change ->
          from = old || seeded || %ProfileDomain{}
          key = if from.domain == mark, do: from.account_key
          changes = %{domain: mark, account_key: key, disabled: from.disabled, note: from.note}

          for {row, name} <- [{old, @old}, {seeded, @new}],
              do:
                (row || %ProfileDomain{harness: :antigravity, profile: name})
                |> Ecto.Changeset.change(changes)
                |> Repo.insert_or_update!()

          {:ok, Enum.each(sessions, &work!(&1, change))}
        end)
    end

    :ok
  end

  @doc """
  Whether the login is Personal on a machine that serves work only just because that machine
  still holds something personal. Settings says so beside it.
  """
  @spec kept?() :: boolean()
  def kept? do
    with true <- Instances.work_default?(),
         %{domain: :personal} = login <- row(@new),
         do: not AccountMarks.by_hand?(login),
         else: (_ -> false)
  end

  defp mark(old, seeded) do
    stored = (old && old.domain) || (seeded && seeded.domain)

    cond do
      seeded && AccountMarks.by_hand?(seeded) -> seeded.domain
      not Instances.work_default?() -> stored || :personal
      old && AccountMarks.by_hand?(old) -> old.domain
      stored == :work or not personal?() -> :work
      true -> :personal
    end
  end

  # Something personal here that does not come from the name.
  defp personal? do
    Enum.any?([Project, Worker, Node, Space, Schedule, Routine, Watch], fn schema ->
      Repo.exists?(from r in schema, where: r.domain == :personal)
    end) or
      Enum.any?(Boards.entries(), &(&1.domain == :personal)) or
      Enum.any?([Session, ProfileDomain], fn schema ->
        Repo.exists?(from r in schema, where: r.domain == :personal and r.harness != :antigravity)
      end)
  end

  defp stored_personal do
    if personal?(),
      do: [],
      else:
        Repo.all(
          from s in Session,
            where: s.harness == :antigravity and s.domain == :personal,
            select: %{id: s.id, project_id: s.project_id}
        )
  end

  # Sessions have no trigger of the ledger, so the change records them itself.
  defp work!(session, change) do
    {1, _} =
      Repo.update_all(from(s in Session, where: s.id == ^session.id), set: [domain: :work])

    Ledger.record!(%{
      change_id: Dialect.stored_id(change.id),
      table_name: "sessions",
      row_id: session.id,
      op: "UPDATE",
      old: %{"domain" => "personal"},
      project_id: session.project_id && Dialect.stored_id(session.project_id)
    })
  end

  defp done? do
    from(c in Change,
      where: c.actor_kind == :system and c.actor_id == "seeds",
      select: c.reason
    )
    |> Repo.all()
    |> Enum.any?(&String.starts_with?(&1 || "", @did))
  end

  defp used? do
    Enum.any?([Version, Thread, Session], fn schema ->
      Repo.exists?(from r in schema, where: r.harness == :antigravity and r.profile == @old)
    end)
  end

  # Ontic ran here before, and what it found of Antigravity it showed as personal. A starter
  # had no such name.
  defp before?, do: not Instances.starter?() and Repo.exists?(Agent)

  defp row(name), do: Repo.get_by(ProfileDomain, harness: :antigravity, profile: name)
end
