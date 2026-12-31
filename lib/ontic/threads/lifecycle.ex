defmodule Ontic.Threads.Lifecycle do
  @moduledoc "Local thread and helper changes made by agents."

  import Ecto.Query, only: [dynamic: 1, dynamic: 2, from: 2]

  alias Ontic.{Ledger, Repo, Runtime, Secrets, Threads, Workers}
  alias Ontic.Repo.Dialect
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.Session
  alias Ontic.ThreadGroups.Open
  alias Ontic.Threads.Thread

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
    permit = fn worker -> worker.started_by_agent_id == agent_id end

    case Workers.stop(caller, ref, permit: permit) do
      {:ok, _stopped} -> {:ok, %{key: ref, title: Workers.get(ref).title, archived: true}}
      {:error, :not_permitted} -> @missing
      {:error, _message} = error -> error
    end
  end

  defp change_thread(ctx, action, key, args) do
    case thread_id(key, ctx.session) do
      {:ok, id} -> write(ctx, action, scoped_thread(ctx.session, id), args: args)
      :error -> @missing
    end
  end

  @doc """
  Runs `action` on the one thread `query` finds, which is asked again on the locked row.
  Option `:permit` gets that row and answers `:ok` or `{:error, text}`, which refuses.
  """
  def write(ctx, action, query, opts \\ []) do
    permit = Keyword.get(opts, :permit, fn _thread -> :ok end)

    with {:ok, attrs} <- attributes(action, Keyword.get(opts, :args, %{})),
         %Thread{id: id} = snapshot <- Repo.one(query) do
      attrs = screen_previous_title(attrs, snapshot)

      Runtime.with_launch_lock({:thread, id}, fn ->
        change(ctx, action, id, query, attrs, permit)
      end)
    else
      nil -> @missing
      error -> error
    end
  end

  @doc "The thread id that `key` names: me, thread:<id> or a bare id."
  def thread_id("me", session), do: Ontic.UUID.cast_text(session.thread_id)
  def thread_id("thread:" <> id, _session), do: Ontic.UUID.cast_text(id)
  def thread_id(id, _session), do: Ontic.UUID.cast_text(id)

  @doc "Whether the title of a rename is one line, or `{:error, text}`."
  def one_line(title) when is_binary(title) do
    if String.contains?(title, <<0>>) or Regex.match?(~r/\R/u, title),
      do: {:error, "Use a single line for the title."},
      else: :ok
  end

  def one_line(_none), do: :ok

  defp attributes("thread.rename", args) do
    with :ok <- one_line(args["title"]),
         {:ok, title} <- Ontic.Tools.Schema.required(args, "title") do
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

  defp change(ctx, action, id, query, attrs, permit) do
    write = fn change ->
      with %Thread{} = thread <- lock_target(query),
           :ok <- permit.(thread) do
        apply_action(action, thread, ctx.session, attrs, change)
      else
        nil -> @missing
        {:error, _text} = refused -> refused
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

  defp scoped_thread(session, id),
    do: from(t in Thread, where: t.id == ^id, where: ^scope(session))

  @doc "The threads every agent may change: its project's, and its own standalone one."
  def scope(session) do
    project = session.project_id
    in_project = if project, do: dynamic([t], t.project_id == ^project), else: false
    own = session.thread_id
    own_standalone = if own, do: dynamic([t], t.id == ^own and is_nil(t.project_id)), else: false
    dynamic(^in_project or ^own_standalone)
  end

  @doc "Lock the lifecycle row, or nil when it left the scoped query while we waited."
  def lock_target(query), do: Repo.one(from t in query, lock: "FOR UPDATE")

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

    if (not same_project? and unowned_session?(thread.id, session)) or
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

    Ledger.record!(%{
      change_id: Dialect.stored_id(change.id),
      table_name: before.__meta__.source,
      row_id: before.id,
      op: "UPDATE",
      old: old,
      project_id: before.project_id && Dialect.stored_id(before.project_id)
    })
  end

  # Only a thread.open brief proves who started a shared PM's session. One from a linked machine
  # is for its thread, whose opener `Ontic.Threads.Opened` has checked.
  defp unowned_session?(id, caller) do
    owned =
      from r in Row,
        where: r.via == ^Open.via(),
        where: ^sent_by(caller),
        select: r.session_id

    Repo.exists?(
      from s in Session,
        where: s.thread_id == ^id and s.status != :ended and s.id not in subquery(owned)
    )
  end

  defp sent_by(%{instance: machine}), do: dynamic([r], r.sender_instance == ^machine)

  defp sent_by(%{id: id}),
    do: dynamic([r], is_nil(r.sender_instance) and r.sender_session_id == ^id)
end
