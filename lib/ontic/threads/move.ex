defmodule Ontic.Threads.Move do
  @moduledoc """
  Moving a plain thread into a project (ontic.runtime.session.req.move_into_project).

  The plain chat agent calls `thread.propose_project` when the owner starts
  working on one of their projects. `propose/4` stores one open
  `thread_move` item for the thread (a new one replaces the last), which
  lights the thread's waiting count and Home's Waiting on you, and the
  thread draws it as the Move into project card where the call ran.

  `accept/4` is the owner's yes, in one change: the chosen profile pair is
  saved when the card offered one,
  the thread is filed under the project and handed to its PM
  (`project.lead_agent_id`), so it gets the project's context and tools,
  and when the project has a repo the thread is bound to a new Ontic
  worktree on `thread/<short id>` (`Ontic.Jobs.WorktreeCreate`), never the
  main checkout. The live session then ends, so the next message starts
  there with the handoff. `decline/1` is their no.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Domains, Ledger, Pending, Projects, Repo, Runtime, Threads}
  alias Ontic.Agents.Agent
  alias Ontic.Harness.Models
  alias Ontic.Pending.Item
  alias Ontic.Projects.Project
  alias Ontic.Threads.Thread
  alias Ontic.Worktrees.Inventory

  @kind :thread_move
  @reason_max 200
  @replaced "Replaced by a newer ask."
  @stayed "Stayed"

  @doc "The longest reason a proposal keeps."
  @spec reason_max() :: pos_integer()
  def reason_max, do: @reason_max

  @doc "The branch a thread moved into a repo project runs on: `thread/<last 6 of its id>`."
  @spec branch(Thread.t() | String.t()) :: String.t()
  def branch(%Thread{id: id}), do: branch(id)

  def branch(id) when is_binary(id),
    do: "thread/" <> String.slice(String.replace(id, "-", ""), -6, 6)

  @doc """
  Stores the agent's proposal to move `thread` into the project `slug`,
  with `reason` (cut to #{@reason_max} characters). Refuses, in words an
  agent reads, a thread already in a project or bound to a worktree, an
  agent that belongs to a project, and a project that does not exist.
  """
  @spec propose(Ledger.actor(), Thread.t() | nil, String.t() | nil, String.t() | nil) ::
          {:ok, Item.t()} | {:error, String.t()}
  def propose(actor, thread, slug, reason) do
    # copy: agent
    with {:thread, %Thread{} = thread} <- {:thread, thread},
         {:free, %Thread{project_id: nil, worktree_state: nil}} <- {:free, thread},
         {:agent, %Agent{project_id: nil}} <- {:agent, Agents.get(thread.agent_id)},
         {:asked, false} <- {:asked, stayed?(thread.id)},
         {:project, %Project{} = project} <-
           {:project, is_binary(slug) && Projects.get_by_slug(slug, as: :owner)} do
      reason = reason |> to_string() |> String.trim() |> String.slice(0, @reason_max)
      refs = %{"thread_id" => thread.id, "project_id" => project.id, "reason" => reason}

      # The agent's reason goes through the ledger's secret screen.
      Ledger.transact(
        actor,
        "Asked to move a thread into #{project.name}",
        fn change ->
          for item <- open(thread.id),
              do: Pending.settle!(change, item, @replaced)

          {:ok,
           Pending.open!(actor, %{
             kind: @kind,
             summary: "Move this thread into #{project.name}",
             refs: change.texts.refs,
             project_id: project.id
           })}
        end,
        texts: %{refs: {Item, :refs, refs}}
      )
      |> unwrap()
    else
      {:thread, _} ->
        {:error, "Only a thread can move into a project. This chat is not one."}

      {:free, _} ->
        {:error, "This thread already belongs to a project."}

      {:agent, _} ->
        {:error, "Only a chat with no project can move into one."}

      {:asked, _} ->
        {:error,
         "#{Ontic.Identity.display_name()} chose that this thread stays where it is. Do not ask again."}

      {:project, _} ->
        {:error,
         "No project has the slug #{slug}. Ask #{Ontic.Identity.display_name()} which one they mean."}
    end
  end

  # Stay is the answer for good.
  defp stayed?(thread_id) do
    Repo.exists?(
      from i in Item,
        where:
          i.kind == ^@kind and i.status == :settled and i.receipt == ^@stayed and
            fragment("?->>'thread_id' = ?", i.refs, ^thread_id)
    )
  end

  @doc "The open proposals for thread `thread_id`, newest first."
  @spec open(String.t()) :: [Item.t()]
  def open(thread_id) do
    Repo.all(
      from i in Item,
        where:
          i.kind == ^@kind and i.status == :open and
            fragment("?->>'thread_id' = ?", i.refs, ^thread_id),
        order_by: [desc: i.inserted_at]
    )
  end

  @doc """
  The owner's yes on proposal `item`: moves its thread into its project as
  the moduledoc says. `pair`, `{harness, profile}` or nil, is a profile
  picked on the card when the thread's own may not run the project.
  Answers `{:ok, thread}` or `{:error, text}`.
  """
  @spec accept(Item.t() | String.t(), {atom(), String.t()} | nil, keyword()) ::
          {:ok, Thread.t()} | {:error, String.t()}
  def accept(item, pair \\ nil, opts \\ [])

  def accept(id, pair, opts) when is_binary(id), do: accept(Pending.get(id), pair, opts)

  def accept(%Item{kind: @kind, status: :open} = item, pair, opts) do
    with %Thread{} = thread <- Threads.get(item.refs["thread_id"]),
         %Project{} = project <- Projects.get(item.refs["project_id"], as: :owner) do
      Threads.accept_project(thread, project, pair, Keyword.put(opts, :item, item))
    else
      nil -> {:error, "The thread or its project is gone."}
    end
  end

  def accept(_item, _pair, _opts), do: {:error, "This ask was already answered."}

  @doc false
  # Threads.accept_project/4's body.
  def move(%Thread{} = thread, %Project{} = project, pair, opts) do
    {harness, profile} = pair || {thread.harness, thread.profile}
    repo = Inventory.repo(project)

    cond do
      thread.project_id != nil or thread.worktree_state != nil ->
        {:error, "This thread already belongs to a project."}

      reason = Domains.refusal({harness, profile}) ->
        {:error, reason}

      true ->
        actor = Keyword.get(opts, :by, :owner)

        result =
          Ledger.transact(actor, "Moved a thread into #{project.name}", fn change ->
            with {:ok, thread} <- repick(thread, harness, profile),
                 {:ok, thread} <- hand_over(thread, project),
                 {:ok, thread} <- bind(thread, repo) do
              if item = opts[:item], do: Pending.settle!(change, item, receipt(project, repo))
              {:ok, thread}
            end
          end)
          |> unwrap()

        with {:ok, thread} <- result do
          end_live(thread)
          Threads.moved(thread)
          {:ok, thread}
        end
    end
  end

  @doc """
  Sets up a moved thread's worktree again after its setup failed: the
  thread goes back to pending on the same branch and the job runs anew.
  """
  @spec retry(Thread.t()) :: {:ok, Thread.t()} | {:error, term()}
  def retry(%Thread{worktree_state: :failed} = thread) do
    with repo when is_binary(repo) <- Threads.repo(thread) do
      Repo.transact(fn ->
        thread
        |> Ecto.Changeset.change(worktree_state: nil, worktree_error: nil)
        |> Repo.update!()
        |> Threads.bind_worktree(repo, thread.worktree_branch || branch(thread))
      end)
    else
      _ -> {:error, "This project has no git repo in its domain."}
    end
  end

  def retry(_thread), do: {:error, "Nothing to set up again."}

  @doc """
  How proposal `item` ended for `thread`: `:open` while it waits,
  `:moved` only when the owner's yes filed the thread under its project,
  `:stayed` on their no, `:replaced` when a newer ask took its place, and
  `:closed` for any other settle, such as Got it on Home.
  """
  @spec outcome(Item.t(), Thread.t()) :: :open | :moved | :stayed | :replaced | :closed
  def outcome(%Item{status: :open}, _thread), do: :open
  def outcome(%Item{receipt: @stayed}, _thread), do: :stayed
  def outcome(%Item{receipt: @replaced}, _thread), do: :replaced

  def outcome(%Item{receipt: receipt, refs: %{"project_id" => id}}, %Thread{project_id: id})
      when is_binary(id) do
    case receipt do
      "Moved into " <> _ -> :moved
      "Attached to " <> _ -> :moved
      _other -> :closed
    end
  end

  def outcome(_item, _thread), do: :closed

  @doc "The owner's no on proposal `item`: the thread stays where it is."
  @spec decline(Item.t() | String.t()) :: {:ok, Item.t()} | {:error, String.t()}
  def decline(id) when is_binary(id), do: decline(Pending.get(id))

  def decline(%Item{kind: @kind, status: :open} = item) do
    case Pending.settle(:owner, item.id, @stayed) do
      {:ok, item} ->
        # Each open page of the thread draws the card again, on a linked machine too.
        Threads.changed(item.refs["thread_id"])
        {:ok, item}

      {:error, _} ->
        {:error, "This ask was already answered."}
    end
  end

  def decline(_item), do: {:error, "This ask was already answered."}

  defp repick(%Thread{harness: harness, profile: profile} = thread, harness, profile),
    do: {:ok, thread}

  # The new profile keeps the thread's model and effort when it offers
  # them, else its own default model and effort.
  defp repick(thread, harness, profile) do
    known = Models.models(harness, profile) ++ Models.models(harness)

    model =
      if harness == thread.harness and thread.model in known,
        do: thread.model,
        else: hd(known)

    effort = thread.effort && to_string(thread.effort)
    effort = if effort in Models.efforts(harness, profile, model), do: effort

    with {:ok, model, effort} <- Models.check(harness, profile, model, effort) do
      thread
      |> Thread.changeset(%{
        harness: harness,
        profile: profile,
        model: model,
        effort: effort,
        service_tier: nil,
        access_program: nil
      })
      |> Repo.update()
      |> words()
    end
  end

  defp hand_over(thread, project) do
    agent_id = project.lead_agent_id || thread.agent_id

    thread
    |> Ecto.Changeset.change(project_id: project.id, domain: project.domain, agent_id: agent_id)
    |> Repo.update()
    |> words()
  end

  defp bind(thread, nil), do: {:ok, thread}

  defp bind(thread, repo), do: Threads.bind_worktree(thread, repo, branch(thread))

  defp receipt(project, nil), do: "Attached to #{project.name}"
  defp receipt(project, _repo), do: "Moved into #{project.name}"

  defp end_live(thread) do
    with sid when is_binary(sid) <- Runtime.lookup({:thread, thread.id}),
         do: Runtime.switch_harness(sid)

    :ok
  end

  defp words({:ok, _} = ok), do: ok

  defp words({:error, %Ecto.Changeset{}}),
    do: {:error, "The thread could not be saved. Try again."}

  defp words({:error, _} = error), do: error

  defp unwrap({:ok, {_change, result}}), do: {:ok, result}
  defp unwrap({:error, text}) when is_binary(text), do: {:error, text}
  defp unwrap({:error, _reason}), do: {:error, "The move did not save. Try again."}
end
