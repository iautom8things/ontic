defmodule Ontic.Threads.Lifecycle do
  @moduledoc "Local thread and helper changes made by agents."

  import Ecto.Query, only: [dynamic: 2, from: 2]

  alias Ontic.{Domains, Ledger, Repo, Runtime, Secrets, Threads, Workers}
  alias Ontic.Repo.Dialect
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.Session
  alias Ontic.ThreadGroups.Open
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @missing {:error, "No thread in your project has that id."}

  def run(ctx, "thread.archive" = action, key, args) do
    case thread_id(key, ctx.session) do
      {:ok, _id} -> change_thread(ctx, action, key, args)
      :error -> archive_worker(ctx, key)
    end
  end

  def run(ctx, action, key, args), do: change_thread(ctx, action, key, args)

  # A worker's thread has no row of its own, only its ref. Archiving it stops
  # the worker, for the agent that started it and may still reach it. Any
  # other ref reads as missing, so a refusal never says a worker exists.
  defp archive_worker(%{agent: %{id: agent_id}, session: session} = ctx, ref) do
    caller = %{actor: ctx.actor, agent_id: agent_id, session_id: session.id, project: nil}

    # Workers.stop asks this again under its lock.
    permit = fn worker ->
      lock_profiles([{session.harness, session.profile}])

      worker.started_by_agent_id == agent_id and not revoked?(session) and
        permitted_target?(worker, {session.harness, session.profile})
    end

    case Workers.stop(caller, ref, permit: permit) do
      {:ok, _stopped} -> {:ok, %{key: ref, title: Workers.get(ref).title, archived: true}}
      {:error, :not_permitted} -> @missing
      {:error, _message} = error -> error
    end
  end

  defp change_thread(ctx, action, key, args) do
    with {:ok, id} <- thread_id(key, ctx.session),
         {:ok, attrs} <- attributes(action, args),
         query = scoped_thread(ctx.session, id),
         %Thread{} = snapshot <- Repo.one(query),
         true <- permitted_target?(snapshot, {ctx.session.harness, ctx.session.profile}) do
      attrs = screen_previous_title(attrs, snapshot)

      Runtime.with_launch_lock({:thread, id}, fn ->
        change(ctx, action, id, query, attrs, 1)
      end)
    else
      nil -> @missing
      false -> @missing
      :error -> @missing
      error -> error
    end
  end

  defp thread_id("me", session), do: Ontic.UUID.cast_text(session.thread_id)
  defp thread_id("thread:" <> id, _session), do: Ontic.UUID.cast_text(id)
  defp thread_id(id, _session), do: Ontic.UUID.cast_text(id)

  defp attributes("thread.rename", args) do
    with {:ok, title} <- Ontic.Tools.Schema.required(args, "title") do
      if Secrets.screen(title) == :clean do
        {:ok, %{title: title, title_source: :agent}}
      else
        {:error, "The title did not pass the secret check."}
      end
    end
  end

  defp attributes("thread.unsettle", _), do: {:ok, %{settled_at: nil}}
  defp attributes("thread.unarchive", _), do: {:ok, %{archived_at: nil}}
  defp attributes(_, _), do: {:ok, %{}}

  defp screen_previous_title(%{title: _} = attrs, %{title: title}) when is_binary(title) do
    if Secrets.screen(title) == :clean, do: Map.put(attrs, :screened_title, title), else: attrs
  end

  defp screen_previous_title(attrs, _), do: attrs

  defp change(ctx, action, id, query, attrs, retries) do
    write = fn change ->
      case lock_target(ctx.session, query) do
        %Thread{} = thread -> apply_action(action, thread, ctx.session, attrs, change)
        :moved when retries > 0 -> {:error, :retry}
        _ -> @missing
      end
    end

    commit = fn ->
      Ledger.transact(ctx.actor, action <> " " <> id, write, screen_reason: false)
    end

    result =
      if action == "thread.archive", do: Threads.with_turn_lock(id, commit), else: commit.()

    case result do
      {:ok, {change, thread}} ->
        if action == "thread.archive",
          do: Threads.finish_agent_archive(thread),
          else: Threads.changed(id)

        result(thread, change.id)

      {:error, :retry} ->
        # Release the old profile locks before acquiring the new pair in order.
        change(ctx, action, id, query, attrs, retries - 1)

      {:error, {:unchanged, thread}} ->
        result(thread, nil)

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, _} ->
        {:error, "The thread could not be changed."}
    end
  end

  defp result(thread, change_id) do
    {:ok,
     %{
       key: "thread:" <> thread.id,
       change_id: change_id,
       title: thread.title,
       archived: thread.archived_at != nil,
       settled: thread.settled_at != nil
     }}
  end

  defp scoped_thread(session, id) do
    project = session.project_id
    in_project = if project, do: dynamic([t], t.project_id == ^project), else: false
    own_standalone = session.thread_id == id
    scope = dynamic([t], ^in_project or (^own_standalone and is_nil(t.project_id)))
    from t in Thread, where: t.id == ^id, where: ^scope
  end

  @doc """
  Lock the caller and target profiles before locking the lifecycle row.
  Return :moved if the row left the scoped profile query while we waited.
  """
  def lock_target(caller, query) do
    with {harness, name} <- Repo.one(from t in query, select: {t.harness, t.profile}) do
      lock_profiles([{caller.harness, caller.profile}, {harness, name}])

      target =
        Repo.one(
          from t in query, where: t.harness == ^harness and t.profile == ^name, lock: "FOR UPDATE"
        )

      profile = {caller.harness, caller.profile}

      cond do
        is_nil(target) -> :moved
        revoked?(caller) -> nil
        permitted_target?(target, profile) -> target
        true -> nil
      end
    end
  end

  defp lock_profiles(profiles) do
    named =
      Enum.reduce(profiles, false, fn {harness, name}, any ->
        dynamic([m], ^any or (m.harness == ^harness and m.profile == ^name))
      end)

    Repo.all(
      from m in ProfileDomain,
        where: ^named,
        order_by: m.id,
        select: m.id,
        lock: "FOR SHARE"
    )
  end

  # A Personal session whose profile has since moved to Work.
  defp revoked?(session),
    do:
      session.domain == :personal and
        not Domains.allowed?(:personal, {session.harness, session.profile})

  defp permitted_target?(%Worker{} = worker, profile) do
    project = worker.project_id && Repo.get(Ontic.Projects.Project, worker.project_id)
    Domains.allowed?(project || worker.domain, profile)
  end

  defp permitted_target?(%Thread{} = thread, profile) do
    domain = Threads.domain(thread)
    domain != nil and Domains.allowed?(domain, profile)
  end

  defp permitted_target?(%Session{} = helper, profile) do
    Domains.allowed?(helper.domain, profile) and
      Domains.allowed?(Domains.domain_of({helper.harness, helper.profile}), profile) and
      (is_nil(helper.project_id) or
         Domains.allowed?(Repo.get!(Ontic.Projects.Project, helper.project_id), profile))
  end

  defp apply_action("thread.rename", %{title: title} = thread, _, %{title: title}, _),
    do: {:error, {:unchanged, thread}}

  defp apply_action("thread.rename", thread, _, attrs, change) do
    {screened, attrs} = Map.pop(attrs, :screened_title)
    # A concurrent owner edit can replace the title after the scan.
    previous = if thread.title == screened, do: thread.title, else: "[redacted]"
    update(thread, attrs, change, %{thread | title: previous})
  end

  defp apply_action("thread.settle", thread, _, _, change) do
    update(
      thread,
      %{settled_at: thread.settled_at || Threads.quiet_settle_at(thread.id), snoozed_until: nil},
      change
    )
  end

  defp apply_action("thread.archive", thread, session, _, change) do
    same_project? = is_binary(thread.project_id) and thread.project_id == session.project_id

    if (not same_project? and unowned_session?(thread.id, session.id)) or
         Runtime.SideChat.whereis(thread.id) != nil do
      {:error, "This thread has a live session you cannot end. Settle it instead."}
    else
      update(thread, %{archived_at: thread.archived_at || DateTime.utc_now()}, change)
    end
  end

  defp apply_action(_, thread, _, attrs, change), do: update(thread, attrs, change)

  defp update(thread, attrs, change, before \\ nil) do
    changeset = Ecto.Changeset.change(thread, attrs)

    if changeset.changes == %{} do
      {:error, {:unchanged, thread}}
    else
      with {:ok, updated} <- Repo.update(changeset) do
        audit!(change, before || thread, updated, Map.keys(attrs))
        {:ok, updated}
      end
    end
  end

  # These tables have no ledger trigger. Keep only reversible lifecycle
  # fields, never a session's pointer, launch data or message text.
  def audit!(change, before, after_row, fields, metadata \\ %{}) do
    old =
      metadata
      |> Map.merge(Map.take(before, fields))
      |> Map.put(:new, Map.take(after_row, fields))

    {1, _} =
      Repo.insert_all("change_rows", [
        %{
          change_id: Dialect.stored_id(change.id),
          table_name: before.__meta__.source,
          row_id: before.id,
          op: "UPDATE",
          old: old,
          project_id: before.project_id && Dialect.stored_id(before.project_id)
        }
      ])
  end

  # Only a local thread.open brief proves who started a shared PM's session.
  defp unowned_session?(id, caller) do
    owned =
      from r in Row,
        where:
          r.via == ^Open.via() and is_nil(r.sender_instance) and r.sender_session_id == ^caller,
        select: r.session_id

    Repo.exists?(
      from s in Session,
        where: s.thread_id == ^id and s.status != :ended and s.id not in subquery(owned)
    )
  end
end
