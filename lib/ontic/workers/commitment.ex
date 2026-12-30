defmodule Ontic.Workers.Commitment do
  @moduledoc """
  Unified commitment ledger for projects and threads:

    * **Ticket commitments** (`pm_commitments`): owner instructions per revision
      (`propose`, `accept`, `hold`, `resume`, `verify`). Generalized across ALL
      projects with a lead PM (`Ontic.Threads.PMPilot.enabled?/1`).
    * **Agent promises** (`agent_promises` via `Ontic.Workers.Promise`): durable
      follow-up promises ("I'll verify CI after deploy", "I'll follow up on Jira X")
      recorded via `commitments.track` / `commitments.resolve` so promises never
      disappear into chat scrollback.
  """
  use Ontic, :schema

  import Ecto.Query

  alias Ontic.{Attention, Repo, Secrets}
  alias Ontic.Bw.Store
  alias Ontic.Holds.Notify
  alias Ontic.Projects.{BoardLinks, Project}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{PMPilot, Thread}
  alias Ontic.Workers.{Promise, Proposal}

  @type t :: %__MODULE__{}

  @topic "commitments"

  schema "pm_commitments" do
    field :project_id, Ecto.UUID
    field :owner_id, Ecto.UUID
    field :board, :string
    field :ticket, :string
    field :revision, :integer
    field :instruction, :string
    field :outcome, :string
    field :evidence, :string
    field :source, :string
    field :request_id, :string
    field :quote, :string
    field :approved, :boolean, default: false
    field :cancelled_at, :utc_datetime_usec
    field :dispatch_after, :utc_datetime_usec
    field :dispatched_at, :utc_datetime_usec
    field :dispatch_session_id, Ecto.UUID
    field :notice_state, :string
    field :attempts, :integer, default: 0
    field :failure, :string
    field :retry_at, :utc_datetime_usec
    field :observed, :string
    field :generation, :integer, default: 0
    timestamps()
  end

  @refused "This instruction could not be applied. Check the ticket and current project access."
  @stale "The PM needs a current, unused owner instruction for this ticket."

  @doc "PubSub topic for commitment/promise changes."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc "Broadcasts commitment changes for `project_id` / `thread_id`."
  @spec broadcast(String.t() | nil, String.t() | nil) :: :ok
  def broadcast(project_id \\ nil, thread_id \\ nil) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:commitments_changed, project_id, thread_id})
    if is_binary(project_id), do: Proposal.notify(project_id)
    Attention.broadcast()
    :ok
  end

  @doc """
  Legacy single-pilot accessor; returns the pinned project when a single UUID
  is configured, or the first enabled project when `:all` is active.
  Prefer `for_project/1` or `projects/0` in new code.
  """
  @spec pilot() :: Project.t() | nil
  def pilot do
    case PMPilot.project_id() do
      nil -> nil
      :all -> List.first(PMPilot.enabled_projects())
      id when is_binary(id) -> for_project(id)
    end
  end

  @doc "Returns the project if it has PM workspace enabled and a non-chief lead agent."
  @spec for_project(String.t() | Project.t() | nil) :: Project.t() | nil
  def for_project(project_or_id), do: PMPilot.workspace_project(project_or_id)

  @doc "All projects with PM workspace enabled."
  @spec projects() :: [Project.t()]
  def projects, do: PMPilot.enabled_projects()

  @spec current(String.t(), String.t()) :: t() | nil
  def current(project_id, ticket) do
    Repo.one(
      from c in __MODULE__,
        where: c.project_id == ^project_id and c.ticket == ^ticket,
        order_by: [desc: c.revision],
        limit: 1
    )
  end

  @spec latest(Project.t() | String.t()) :: [t()]
  def latest(%Project{id: id}), do: latest(id)

  def latest(project_id) when is_binary(project_id) do
    newest =
      from(c in __MODULE__, where: c.project_id == ^project_id)
      |> Repo.newest([:ticket], desc: :revision)

    Repo.all(from c in __MODULE__, where: c.id in subquery(newest), order_by: c.ticket)
  end

  @spec pending(Project.t()) :: [t()]
  def pending(project) do
    now = DateTime.utc_now()

    Repo.all(
      from c in __MODULE__,
        left_join: newer in __MODULE__,
        on:
          newer.project_id == c.project_id and newer.ticket == c.ticket and
            newer.revision > c.revision,
        where:
          c.project_id == ^project.id and c.owner_id == ^project.lead_agent_id and
            is_nil(newer.id) and c.instruction == "accept" and c.dispatch_after > ^now and
            is_nil(c.cancelled_at),
        order_by: c.dispatch_after
    )
  end

  ## Unified Open Commitments (Ticket Commitments + Agent Promises)

  @doc """
  Returns all open commitments for `project_id` (or `%Project{}`): both open
  ticket commitments (persisting past the 15s Undo window!) and open/blocked
  agent promises.
  """
  @spec list_open_for_project(Project.t() | String.t() | nil) :: [map()]
  def list_open_for_project(nil), do: []
  def list_open_for_project(%Project{id: id}), do: list_open_for_project(id)

  def list_open_for_project(project_id) when is_binary(project_id) do
    case Ecto.UUID.cast(project_id) do
      {:ok, uuid} ->
        now = DateTime.utc_now()

        tickets =
          uuid
          |> latest()
          |> Enum.filter(&open_ticket_commitment?/1)
          |> Enum.map(&ticket_item(&1, now))

        promises =
          Repo.all(
            from p in Promise,
              where: p.project_id == ^uuid and p.status in [:open, :blocked],
              order_by: [desc: p.inserted_at]
          )
          |> Enum.map(&promise_item/1)

        sort_open(tickets ++ promises)

      :error ->
        []
    end
  end

  @doc """
  Returns all open commitments for a thread or canonical agent chat.

  Accepts:
    * `thread_id` (UUID string of an `Ontic.Threads.Thread`)
    * `%Ontic.Threads.Thread{}`
    * `{:thread, thread_id}`
    * `{:chat, agent_id}` or `{:agent, agent_id}` (canonical chat)
    * `nil` (returns `[]`)

  Includes thread-scoped open/blocked agent promises AND, for a project PM
  thread or canonical PM chat, open project ticket commitments (not vanishing
  after 15s) and project-scoped promises.
  """
  @spec list_open_for_thread(term()) :: [map()]
  def list_open_for_thread(nil), do: []
  def list_open_for_thread({:thread, id}), do: list_open_for_thread(id)

  def list_open_for_thread({kind, agent_id})
      when kind in [:chat, :agent] and is_binary(agent_id) do
    case Ecto.UUID.cast(agent_id) do
      {:ok, uuid} ->
        agent = Ontic.Agents.get(uuid)
        project_id = agent && agent.project_id

        direct_promises =
          Repo.all(
            from p in Promise,
              where:
                p.agent_id == ^uuid and is_nil(p.thread_id) and p.status in [:open, :blocked],
              order_by: [desc: p.inserted_at]
          )
          |> Enum.map(&promise_item/1)

        project_items =
          if is_binary(project_id), do: list_open_for_project(project_id), else: []

        (direct_promises ++ project_items)
        |> Enum.uniq_by(&{&1.kind, &1.id})
        |> sort_open()

      :error ->
        []
    end
  end

  def list_open_for_thread(%Thread{} = thread) do
    now = DateTime.utc_now()

    thread_promises =
      Repo.all(
        from p in Promise,
          where: p.thread_id == ^thread.id and p.status in [:open, :blocked],
          order_by: [desc: p.inserted_at]
      )
      |> Enum.map(&promise_item/1)

    project_items =
      if is_binary(thread.project_id) do
        tickets =
          thread.project_id
          |> latest()
          |> Enum.filter(&open_ticket_commitment?/1)
          |> Enum.map(&ticket_item(&1, now))

        project_promises =
          Repo.all(
            from p in Promise,
              where:
                p.project_id == ^thread.project_id and is_nil(p.thread_id) and
                  p.status in [:open, :blocked],
              order_by: [desc: p.inserted_at]
          )
          |> Enum.map(&promise_item/1)

        tickets ++ project_promises
      else
        []
      end

    (thread_promises ++ project_items)
    |> Enum.uniq_by(&{&1.kind, &1.id})
    |> sort_open()
  end

  def list_open_for_thread(thread_id) when is_binary(thread_id) do
    case Ecto.UUID.cast(thread_id) do
      {:ok, uuid} ->
        case Repo.get(Thread, uuid) do
          %Thread{} = thread ->
            list_open_for_thread(thread)

          nil ->
            # Fallback if a caller passed an agent_id or project_id directly
            case Ontic.Agents.get(uuid) do
              %{id: aid} -> list_open_for_thread({:chat, aid})
              nil -> list_open_for_project(uuid)
            end
        end

      :error ->
        []
    end
  end

  def list_open_for_thread(_other), do: []

  @doc """
  All failed ticket commitments (latest revision per ticket with non-nil `failure`
  and not cancelled/verified) plus all `:blocked` agent promises across projects.
  Used by `Ontic.Attention.state/1` to surface loud commitment failures on Home.
  """
  @spec failed_commitments() :: [map()]
  def failed_commitments do
    now = DateTime.utc_now()

    failed_tickets =
      Repo.all(
        from c in __MODULE__,
          left_join: newer in __MODULE__,
          on:
            newer.project_id == c.project_id and newer.ticket == c.ticket and
              newer.revision > c.revision,
          where:
            is_nil(newer.id) and is_nil(c.cancelled_at) and c.instruction != "verify" and
              not is_nil(c.failure) and c.failure != "",
          order_by: [desc: c.updated_at]
      )
      |> Enum.map(&ticket_item(&1, now))

    blocked_promises =
      Repo.all(
        from p in Promise,
          where: p.status == :blocked,
          order_by: [desc: p.updated_at]
      )
      |> Enum.map(&promise_item/1)

    sort_open(failed_tickets ++ blocked_promises)
  end

  @doc "Records a new durable agent promise (used by `commitments.track`)."
  @spec track_promise(Session.t(), map()) :: {:ok, Promise.t()} | {:error, String.t()}
  def track_promise(%Session{} = session, attrs) when is_map(attrs) do
    summary = attrs[:summary] |> to_string() |> String.trim()
    next_action = attrs[:next_action] && String.trim(to_string(attrs[:next_action]))
    next_action = if next_action == "", do: nil, else: next_action
    wake_trigger = attrs[:wake_trigger] || :manual
    status = attrs[:status] || :open
    due_at = normalize_usec(attrs[:due_at])
    project_id = Map.get(attrs, :project_id, session.project_id)
    domain = Map.get(attrs, :domain) || session.domain || :work

    cond do
      summary == "" ->
        {:error, "summary is required."}

      wake_trigger not in Promise.wake_triggers() ->
        {:error, "Invalid wake_trigger."}

      status not in [:open, :blocked] ->
        {:error, "Initial status must be open or blocked."}

      Secrets.screen(Enum.join(Enum.reject([summary, next_action], &is_nil/1), "\n")) != :clean ->
        {:error,
         "That commitment text looks like it holds a secret (or could not be screened), so it was not saved."}

      true ->
        case Repo.insert(%Promise{
               project_id: project_id,
               thread_id: session.thread_id,
               session_id: session.id,
               agent_id: session.agent_id,
               domain: domain,
               summary: summary,
               next_action: next_action,
               wake_trigger: wake_trigger,
               status: status,
               due_at: due_at
             }) do
          {:ok, promise} ->
            _ = Ontic.Jobs.PromiseWake.schedule(promise)
            broadcast(promise.project_id, promise.thread_id)
            {:ok, promise}

          {:error, _changeset} ->
            {:error, "Could not save commitment."}
        end
    end
  end

  defp normalize_usec(%DateTime{microsecond: {us, _}} = dt),
    do: %{dt | microsecond: {us, 6}}

  defp normalize_usec(_other), do: nil

  @doc """
  Resolves or updates a tracked agent promise (`id`).

  `opts` may be a status atom (`:done | :cancelled | :blocked | :open`), a
  resolution string (which marks it `:done`), or a keyword list
  `[status: :done, resolution: "...", work_only: false]`.
  """
  @spec resolve_promise(String.t(), atom() | String.t() | keyword()) ::
          {:ok, Promise.t()} | {:error, String.t()}
  def resolve_promise(id, opts \\ [])

  def resolve_promise(id, status) when is_atom(status),
    do: resolve_promise(id, status: status)

  def resolve_promise(id, resolution) when is_binary(resolution),
    do: resolve_promise(id, status: :done, resolution: resolution)

  def resolve_promise(id, opts) when is_binary(id) and is_list(opts) do
    status = Keyword.get(opts, :status, :done)
    resolution = Keyword.get(opts, :resolution)
    work_only? = Keyword.get(opts, :work_only, false)

    clean_resolution =
      if is_binary(resolution) and String.trim(resolution) != "",
        do: String.trim(resolution),
        else: nil

    with {:ok, uuid} <- cast_uuid(id, "Unknown commitment #{id}."),
         %Promise{} = promise <- Repo.get(Promise, uuid) || {:error, "Unknown commitment #{id}."},
         :ok <-
           if(work_only? and promise.domain != :work,
             do: {:error, "This session cannot update a personal commitment."},
             else: :ok
           ),
         :ok <-
           if(status in Promise.statuses(), do: :ok, else: {:error, "Invalid commitment status."}),
         :ok <-
           if(is_nil(clean_resolution) or Secrets.screen(clean_resolution) == :clean,
             do: :ok,
             else: {:error, "Resolution text could not pass secret screening."}
           ) do
      resolved_at = if status in [:done, :cancelled], do: DateTime.utc_now(), else: nil

      changes = %{
        status: status,
        resolved_at: resolved_at
      }

      changes =
        if clean_resolution, do: Map.put(changes, :resolution, clean_resolution), else: changes

      case promise |> Ecto.Changeset.change(changes) |> Repo.update() do
        {:ok, updated} ->
          broadcast(updated.project_id, updated.thread_id)
          {:ok, updated}

        {:error, _} ->
          {:error, "Could not update commitment."}
      end
    end
  end

  def resolve_promise(_, _), do: {:error, "Commitment id is required."}

  @doc """
  Puts away a failed ticket commitment or a blocked agent promise the owner
  dismissed. The ticket stays as it is and no agent is told.
  `undo_dismiss/1` brings it back.
  """
  @spec dismiss(String.t()) :: :ok | {:error, term()}
  def dismiss(id) do
    with {:ok, record} <- fetch(id) do
      case record do
        %Promise{status: :blocked} ->
          put_status(record, :cancelled)

        %Promise{} ->
          {:error, :settled}

        %__MODULE__{} ->
          put_cancelled(record, &is_nil(&1.cancelled_at), DateTime.utc_now())
      end
    end
  end

  @doc "Brings back what `dismiss/1` put away, unless it changed since."
  @spec undo_dismiss(String.t()) :: :ok | {:error, term()}
  def undo_dismiss(id) do
    with {:ok, record} <- fetch(id) do
      case record do
        %Promise{status: :cancelled} -> put_status(record, :blocked)
        %Promise{} -> {:error, :changed_since}
        %__MODULE__{} -> put_cancelled(record, &(&1.cancelled_at != nil), nil)
      end
    end
  end

  defp fetch(id) do
    with {:ok, uuid} <- cast_uuid(id, :not_found) do
      case Repo.get(__MODULE__, uuid) || Repo.get(Promise, uuid) do
        nil -> {:error, :not_found}
        record -> {:ok, record}
      end
    end
  end

  defp put_status(promise, status) do
    with {:ok, _promise} <- resolve_promise(promise.id, status: status), do: :ok
  end

  # Only the newest instruction of a ticket counts, so an older one stays as it was.
  defp put_cancelled(%{id: id} = row, fits?, at) do
    Repo.transact(fn ->
      lock_instruction(row.project_id, row.ticket)

      case current(row.project_id, row.ticket) do
        %__MODULE__{id: ^id} = now ->
          if fits?.(now),
            do: now |> Ecto.Changeset.change(cancelled_at: at) |> Repo.update(),
            else: {:error, :changed_since}

        _newer ->
          {:error, :changed_since}
      end
    end)
    |> case do
      {:ok, _row} -> broadcast(row.project_id, nil)
      error -> error
    end
  end

  @doc """
  Retries a failed ticket commitment (`pm_commitments`) or reopens and wakes a
  blocked agent promise (`agent_promises`).
  """
  @spec retry_commitment(String.t()) :: {:ok, t() | Promise.t()} | {:error, term()}
  def retry_commitment(id) when is_binary(id) do
    with {:ok, uuid} <- cast_uuid(id, :not_found) do
      case Repo.get(__MODULE__, uuid) do
        %__MODULE__{} = row ->
          now = DateTime.utc_now()

          {:ok, updated} =
            row
            |> Ecto.Changeset.change(
              failure: nil,
              attempts: 0,
              retry_at: nil,
              observed: nil,
              dispatch_after: now
            )
            |> Repo.update()

          broadcast(updated.project_id, nil)
          Ontic.Workers.Server.reconcile(updated.project_id)
          {:ok, updated}

        nil ->
          case Repo.get(Promise, uuid) do
            %Promise{} = promise ->
              {:ok, updated} =
                promise
                |> Ecto.Changeset.change(status: :open, resolved_at: nil)
                |> Repo.update()

              if is_binary(updated.session_id) do
                text =
                  "#{Ontic.Identity.display_name()} retried blocked commitment: #{updated.summary}." <>
                    if(updated.next_action, do: " Next step: #{updated.next_action}", else: "")

                Notify.deliver_or_enqueue(
                  updated.session_id,
                  text,
                  "commitment retry",
                  "commitment-retry:#{updated.id}:#{DateTime.to_unix(DateTime.utc_now(), :microsecond)}"
                )
              end

              broadcast(updated.project_id, updated.thread_id)
              {:ok, updated}

            nil ->
              {:error, :not_found}
          end
      end
    end
  end

  def retry_commitment(_), do: {:error, :not_found}

  defp cast_uuid(id, error) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, error}
    end
  end

  defp open_ticket_commitment?(%__MODULE__{cancelled_at: %DateTime{}}), do: false
  defp open_ticket_commitment?(%__MODULE__{instruction: "verify"}), do: false
  defp open_ticket_commitment?(%__MODULE__{}), do: true

  defp ticket_item(%__MODULE__{} = row, now) do
    undoable? =
      row.instruction == "accept" and is_nil(row.cancelled_at) and
        not is_nil(row.dispatch_after) and DateTime.compare(row.dispatch_after, now) == :gt

    status =
      cond do
        is_binary(row.failure) and row.failure != "" -> :failed
        row.instruction == "hold" -> :blocked
        undoable? -> :pending_undo
        true -> :open
      end

    %{
      kind: :ticket,
      id: row.id,
      project_id: row.project_id,
      thread_id: nil,
      session_id: row.dispatch_session_id,
      agent_id: row.owner_id,
      ticket: row.ticket,
      revision: row.revision,
      instruction: row.instruction,
      summary: row.outcome,
      next_action: nil,
      wake_trigger: :worker_done,
      status: status,
      failure: row.failure,
      undoable?: undoable?,
      dispatch_after: row.dispatch_after,
      dispatched_at: row.dispatched_at,
      due_at: nil,
      inserted_at: row.inserted_at,
      updated_at: row.updated_at,
      record: row
    }
  end

  defp promise_item(%Promise{} = p) do
    %{
      kind: :promise,
      id: p.id,
      project_id: p.project_id,
      thread_id: p.thread_id,
      session_id: p.session_id,
      agent_id: p.agent_id,
      ticket: nil,
      revision: nil,
      instruction: nil,
      summary: p.summary,
      next_action: p.next_action,
      wake_trigger: p.wake_trigger,
      status: p.status,
      failure: if(p.status == :blocked, do: p.next_action || "Blocked"),
      undoable?: false,
      dispatch_after: nil,
      dispatched_at: nil,
      due_at: p.due_at,
      inserted_at: p.inserted_at,
      updated_at: p.updated_at,
      record: p
    }
  end

  defp sort_open(items) do
    rank = %{failed: 0, blocked: 1, pending_undo: 2, open: 3}

    Enum.sort_by(items, fn item ->
      ts = if item.updated_at, do: -DateTime.to_unix(item.updated_at, :microsecond), else: 0
      {Map.get(rank, item.status, 4), ts}
    end)
  end

  ## Owner Instructions & Revisions

  @type result :: {:ok, t()} | {:error, String.t()}
  @spec command(String.t(), String.t(), String.t(), String.t(), String.t()) :: result()
  def command(project_id, lead, source, mid, text) do
    with %Project{id: ^project_id, lead_agent_id: ^lead} = project <- for_project(project_id),
         [action, ticket, version | rest] <- String.split(text, ~r/\s+/, parts: 4),
         true <- Regex.match?(~r/^[a-zA-Z0-9_.-]+$/, ticket),
         {revision, ""} <- Integer.parse(version),
         {:ok, row} <-
           instruct(
             project,
             %{by: :owner, id: mid, source: source, text: "/pm " <> text, expected: revision},
             action,
             ticket,
             List.first(rest)
           ) do
      {:ok, row}
    else
      _ -> {:error, @refused}
    end
  end

  @spec undo(Project.t(), String.t()) :: result()
  def undo(project, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{project_id: pid, instruction: "accept"} = row when pid == project.id <-
           Repo.get(__MODULE__, uuid) do
      case instruct(
             project,
             %{
               by: :owner,
               id: "undo-" <> uuid,
               text: "Undo",
               revoke: true,
               source: row.source,
               expected: row.revision
             },
             "hold",
             row.ticket,
             nil
           ) do
        {:ok, held} ->
          cancel_started_worker(project, row)
          {:ok, held}

        error ->
          error
      end
    else
      _ -> {:error, @refused}
    end
  end

  defp cancel_started_worker(project, row) do
    worker =
      Repo.one(
        from w in Ontic.Workers.Worker,
          where:
            w.project_id == ^project.id and
              w.status in [:queued, :starting, :started] and
              (w.pm_instruction_id == ^row.id or w.ticket_id == ^row.ticket or
                 w.ticket_ref == ^row.ticket),
          order_by: [desc: w.updated_at],
          limit: 1
      )

    if worker do
      _ = Ontic.Workers.stop(Ontic.Workers.owner(project), worker.ticket_ref)
    end

    :ok
  end

  @doc false
  def lock_instruction(project_id, ticket),
    do: Repo.advisory_lock!("pm-instruction:#{project_id}:#{ticket}")

  @spec instruct(Project.t(), map(), String.t(), String.t(), String.t() | nil) :: result()
  def instruct(
        project,
        %{by: :owner, text: quote, id: mid, source: _} = message,
        action,
        ticket,
        detail
      ) do
    id = project.id
    lead = project.lead_agent_id

    expected =
      Map.get_lazy(message, :expected, fn ->
        case current(id, ticket) do
          nil -> 0
          row -> row.revision
        end
      end)

    with %Project{id: ^id, lead_agent_id: ^lead} <- for_project(id),
         true <- valid?(action, detail, quote) do
      Repo.transact(fn ->
        lock_instruction(id, ticket)
        previous = current(id, ticket)

        cond do
          previous && previous.request_id == mid && previous.quote == quote ->
            {:ok, previous}

          previous && previous.request_id == mid ->
            {:error, @refused}

          expected != ((previous && previous.revision) || 0) ->
            {:error, @refused}

          true ->
            record(project, message, action, ticket, previous, expected, detail)
        end
      end)
    else
      _ -> {:error, @refused}
    end
  end

  def instruct(_, _, _, _, _), do: {:error, @refused}

  defp valid?(action, detail, quote) do
    (action in ~w(hold resume) or (action in ~w(accept propose verify) and is_binary(detail))) and
      Ontic.Secrets.screen(quote <> "\n" <> (detail || "")) == :clean
  end

  defp record(project, message, action, ticket, previous, revision, detail) do
    with true <- transition?(previous, action),
         true <- ticket != "@deploy" or action in ~w(hold resume),
         board when is_binary(board) <- board(project, ticket, previous, action) do
      outcome =
        cond do
          ticket == "@deploy" -> "Project deploy"
          action in ~w(propose accept) -> detail
          is_nil(previous) -> ticket
          true -> previous.outcome
        end

      began =
        cond do
          ticket == "@deploy" -> nil
          action in ~w(hold resume verify) -> previous && previous.dispatched_at
          true -> nil
        end

      row = %__MODULE__{
        project_id: project.id,
        owner_id: project.lead_agent_id,
        board: board,
        ticket: ticket,
        revision: revision + 1,
        instruction: action,
        outcome: outcome,
        source: message.source,
        request_id: message.id,
        quote: message.text,
        evidence: if(action == "verify", do: detail),
        dispatched_at: began,
        cancelled_at: if(message[:revoke], do: DateTime.utc_now()),
        approved:
          action == "accept" or
            (action in ~w(hold resume) and not Map.get(message, :revoke, false) and
               previous != nil and previous.approved and
               is_nil(previous.cancelled_at)),
        dispatch_after:
          case action do
            "accept" -> nil
            carry when carry in ~w(hold resume) -> previous && previous.dispatch_after
            _ -> nil
          end
      }

      case Repo.insert(
             Ecto.Changeset.unique_constraint(Ecto.Changeset.change(row), [
               :project_id,
               :request_id
             ])
           ) do
        {:ok, saved} -> {:ok, saved}
        _ -> {:error, @refused}
      end
    else
      _ -> {:error, @refused}
    end
  end

  @spec active?(t()) :: boolean()
  def active?(row),
    do: row.approved and is_nil(row.cancelled_at) and row.instruction in ~w(accept resume)

  @doc "What the owner's message `mid` recorded in the project, or nil."
  @spec recorded(String.t(), String.t()) :: t() | nil
  def recorded(project_id, mid),
    do: Repo.get_by(__MODULE__, project_id: project_id, request_id: mid)

  @spec cancel!(Ontic.Workers.Worker.t(), DateTime.t()) :: :ok
  def cancel!(%{pm_instruction_id: nil}, _), do: :ok

  def cancel!(worker, now) do
    ticket = worker.ticket_id || worker.ticket_ref
    lock_instruction(worker.project_id, ticket)

    queued = Repo.get!(__MODULE__, worker.pm_instruction_id)
    row = current(worker.project_id, ticket)

    # Holds and releases inherit the queued approval. A fresh accept replaces it.
    replacement =
      from c in __MODULE__,
        where:
          c.project_id == ^worker.project_id and c.ticket == ^ticket and
            c.instruction == "accept" and c.revision > ^queued.revision

    if row && row.approved && !Repo.exists?(replacement) do
      Repo.update!(Ecto.Changeset.change(row, cancelled_at: now, approved: false))
    end

    :ok
  end

  @spec due?(t()) :: boolean()
  def due?(%{dispatch_after: nil}), do: true
  def due?(row), do: DateTime.compare(row.dispatch_after, DateTime.utc_now()) != :gt

  # Allow owner `hold -> accept` re-scoping directly as well as `hold -> resume`.
  defp transition?(_, "accept"), do: true
  defp transition?(nil, action), do: action in ~w(propose hold)
  defp transition?(%{instruction: "hold"}, action), do: action == "resume"

  defp transition?(%{instruction: "propose"}, "hold"), do: true
  defp transition?(%{approved: false}, "verify"), do: false

  defp transition?(%{instruction: prior}, action),
    do: prior in ~w(accept resume) and action in ~w(hold verify)

  @spec boards(Project.t()) :: [map()]
  def boards(project) do
    Enum.filter(BoardLinks.for_project(project), fn board ->
      project.domain == :personal or board[:domain] == :work
    end)
  end

  # A board outage must never prevent a hold.
  defp board(_, "@deploy", _, action) when action in ~w(hold resume), do: "@deploy"
  defp board(_, _, %{} = previous, "hold"), do: previous.board

  defp board(project, ticket, previous, _) do
    matches = for %{path: path} <- boards(project), Store.get_summary(path, ticket), do: path

    case matches do
      [path] when is_nil(previous) or previous.board == path -> path
      _ -> nil
    end
  end

  @spec receipt(t()) :: String.t()
  def receipt(%{ticket: "@deploy", instruction: "hold", project_id: id, id: row_id}) do
    case current(id, "@deploy") do
      %{id: ^row_id} ->
        case Repo.get(Project, id) do
          %Project{slug: "ontic"} -> Ontic.Ops.ShipReceipt.deploy_hold_receipt()
          _ -> "Deploy hold recorded for this project. It does not stop Ontic updates."
        end

      _ ->
        "A newer deploy instruction replaced this hold."
    end
  end

  def receipt(%{ticket: "@deploy", instruction: "resume"}),
    do: "Deploy hold lifted. No deploy started."

  def receipt(%{ticket: target} = row) do
    case row.instruction do
      "hold" when not is_nil(row.dispatched_at) ->
        "#{target} dispatch already began. Future worker starts for this ticket are on hold."

      "hold" ->
        "On hold. No new worker can start for #{target}."

      "resume" when not row.approved ->
        "Hold lifted for #{target}. Start it yourself, or accept it so its PM can."

      "resume" ->
        "#{target} is no longer on hold."

      "propose" ->
        "#{target} proposed. Waiting for approval."

      "verify" ->
        "#{target} verified by the owner."

      "accept" ->
        "Accepted #{target}. The goal is “#{row.outcome}”. You wrote “#{row.quote}”"
    end
  end

  @spec lead?(String.t() | nil) :: boolean()
  def lead?(agent_id) when is_binary(agent_id) do
    case PMPilot.project_id() do
      nil ->
        false

      :all ->
        case Ontic.Agents.get(agent_id) do
          %{project_id: pid, slug: slug} when is_binary(pid) and slug != "chief-of-staff" ->
            match?(%Project{lead_agent_id: ^agent_id}, for_project(pid))

          _ ->
            false
        end

      id when is_binary(id) ->
        match?(%Project{lead_agent_id: ^agent_id}, for_project(id))
    end
  end

  def lead?(_), do: false

  @spec authorize(map(), map(), String.t() | nil) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  def authorize(caller, ticket, revision) do
    project = ticket.project && for_project(ticket.project.id)

    cond do
      (is_binary(revision) and project) && caller.agent_id == project.lead_agent_id ->
        authorize_lead(caller, project, ticket, revision)

      is_binary(revision) ->
        {:error, @stale}

      project != nil ->
        case current(project.id, ticket.ref) do
          nil ->
            {:ok, nil}

          %__MODULE__{} = row ->
            cond do
              not protected_board?(row.board, ticket.board) ->
                {:ok, nil}

              # Allow the lead PM to retry/restart workers on already-accepted tickets
              # even without passing pm_revision again.
              caller.agent_id == project.lead_agent_id and active?(row) ->
                authorize_lead(caller, project, ticket, to_string(row.revision))

              # The owner's own tap needs no earlier approval. When this one does
              # not let the work begin, the start records a new one
              # (`approve_start!/1`).
              owner?(caller[:actor]) ->
                if active?(row) and ready(project, row) == :ok,
                  do: {:ok, row.id},
                  else: {:ok, nil}

              true ->
                {:error, @stale}
            end
        end

      true ->
        {:ok, nil}
    end
  end

  @doc "Whether `actor` is the owner, here or on another of their machines."
  @spec owner?(Ontic.Ledger.actor() | nil) :: boolean()
  def owner?(:owner), do: true
  def owner?({:owner, _from}), do: true
  def owner?(_actor), do: false

  # The request ids of the owner's taps on Start. Only `approve_start!/1` writes one.
  @start "start-"

  @doc """
  Records the owner's tap on Start for `worker`'s ticket as its newest instruction,
  if the ticket has any. The tap is the approval, also after a hold or a change. A
  hold they place later still stops the worker. Runs in the transaction that takes
  the worker.
  """
  @spec approve_start!(Ontic.Workers.Worker.t()) :: :ok
  def approve_start!(%{pm_instruction_id: nil, project_id: project_id} = worker)
      when is_binary(project_id) do
    ticket = worker.ticket_id || worker.ticket_ref
    lock_instruction(project_id, ticket)
    row = current(project_id, ticket)

    if row && protected_board?(row.board, worker.board) do
      Repo.insert!(%__MODULE__{
        project_id: project_id,
        owner_id: Repo.get!(Project, project_id).lead_agent_id || row.owner_id,
        board: row.board,
        ticket: ticket,
        revision: row.revision + 1,
        instruction: "accept",
        outcome: row.outcome,
        source: "/workers",
        request_id: @start <> Ecto.UUID.generate(),
        quote: "Start",
        approved: true,
        # The worker starts with this tap, so the lead is not asked to start one.
        dispatched_at: DateTime.utc_now()
      })
    end

    :ok
  end

  def approve_start!(_worker), do: :ok

  defp owner_started?(row), do: active?(row) and String.starts_with?(row.request_id, @start)

  defp authorize_lead(caller, project, ticket, revision) do
    with %Session{agent_id: lead, kind: :chat, project_id: pid} = session
         when lead == project.lead_agent_id and pid == project.id <-
           Repo.get(Session, caller.session_id),
         true <- valid_pm_thread?(session, project.id),
         %__MODULE__{} = row <- current(project.id, ticket.ref),
         true <- row.board == ticket.board and to_string(row.revision) == revision do
      case ready(project, row) do
        :ok ->
          {:ok, row.id}

        {:wait, seconds} ->
          {:error, "Wait #{seconds}s for the owner's Undo window before starting #{row.ticket}."}

        _ ->
          {:error, @stale}
      end
    else
      _ -> {:error, @stale}
    end
  end

  defp valid_pm_thread?(%Session{thread_id: nil}, _project_id), do: true

  defp valid_pm_thread?(%Session{thread_id: thread_id}, project_id) do
    Repo.exists?(
      from t in Thread,
        where: t.id == ^thread_id and t.project_id == ^project_id and is_nil(t.archived_at)
    )
  end

  # A linked worktree shares the ticket key. An unreadable checkout must
  # never turn a protected ticket into an ordinary start.
  defp protected_board?(board, board), do: true

  defp protected_board?(left, right) when is_binary(left) and is_binary(right) do
    with {:ok, a} <- Ontic.Bw.Identity.identify(left),
         {:ok, b} <- Ontic.Bw.Identity.identify(right) do
      a.instance_id == b.instance_id and a.common_dir == b.common_dir and
        a.fingerprint == b.fingerprint
    else
      _ -> true
    end
  end

  defp protected_board?(_, _), do: true

  defp ready(project, row) do
    with true <- row.owner_id == project.lead_agent_id,
         true <- active?(row),
         :ok <- check_due(row),
         :ready <- condition(row),
         true <- Enum.any?(boards(project), &(&1.path == row.board)) do
      if Ontic.Ops.Quiet.draining?(), do: :defer, else: :ok
    else
      {:wait, seconds} -> {:wait, seconds}
      state when state in [:unavailable, :blocked] -> :defer
      _ -> {:error, @stale}
    end
  end

  defp check_due(%{dispatch_after: nil}), do: :ok

  defp check_due(%{dispatch_after: at}) do
    diff = DateTime.diff(at, DateTime.utc_now(), :second)
    if diff <= 0, do: :ok, else: {:wait, max(diff, 1)}
  end

  @spec condition(t()) :: :ready | :unavailable | :closed | :blocked
  def condition(row) do
    # Do not let dirty untracked files in a checkout stall all PM dispatches;
    # still verify board sync state, pending deletes, and head SHA consistency.
    with %{state: :ready, syncing?: false, sha: sha, pending_deletes: pending} =
           snapshot <- Store.board(row.board),
         false <- Map.has_key?(pending, row.ticket),
         %{} = ticket <- Store.get_summary(row.board, row.ticket),
         state = readiness(row.board, ticket),
         {:ok, ^sha} <- Ontic.Bw.Boards.head_sha(row.board),
         ^snapshot <- Store.board(row.board) do
      state
    else
      _ -> :unavailable
    end
  end

  defp readiness(board, ticket) do
    cond do
      ticket["status"] == "closed" -> :closed
      ticket["status"] not in ~w(open in_progress) -> :blocked
      Ontic.Bw.Workbench.unresolved_blockers(board, ticket) != [] -> :blocked
      Enum.any?(Ontic.Identity.board_labels(), &(&1 in (ticket["labels"] || []))) -> :blocked
      true -> :ready
    end
  end

  @spec current_notice?(String.t(), Session.t()) :: boolean()
  def current_notice?("ship-" <> _, %Session{
        agent_id: lead,
        project_id: id,
        kind: :chat,
        thread_id: nil
      }) do
    match?(%Project{id: ^id, lead_agent_id: ^lead}, for_project(id))
  end

  def current_notice?("pm-" <> <<id::binary-size(36), "-", _::binary>>, session) do
    with %Session{agent_id: lead, project_id: project_id, kind: :chat, thread_id: nil}
         when is_binary(project_id) <- session,
         %Project{id: ^project_id, lead_agent_id: ^lead} <- for_project(project_id),
         {:ok, uuid} <- Ecto.UUID.cast(id),
         %{project_id: ^project_id, owner_id: ^lead, ticket: ticket} <- Repo.get(__MODULE__, uuid),
         %{id: ^uuid} = row <- current(project_id, ticket) do
      active?(row)
    else
      _ -> false
    end
  end

  def current_notice?(_, _), do: false

  @spec check(Ontic.Workers.Worker.t()) :: :ok | :defer | {:error, String.t()}
  def check(%{pm_instruction_id: nil}), do: :ok

  def check(worker) do
    with %Project{} = project <- for_project(worker.project_id),
         %__MODULE__{} = row <- current(project.id, worker.ticket_id || worker.ticket_ref),
         true <- row.id == worker.pm_instruction_id and row.board == worker.board do
      case ready(project, row) do
        {:wait, _seconds} -> :defer
        other -> other
      end
    else
      _ -> {:error, @stale}
    end
  end

  @spec reserved?(Session.t()) :: boolean()
  def reserved?(%Session{kind: :worker, status: :starting, id: id}) do
    Repo.exists?(from c in __MODULE__, where: c.dispatch_session_id == ^id)
  end

  def reserved?(_), do: false

  # Impact.admit holds the transaction through session creation and token issue.
  @spec admit!(Session.t(), keyword()) :: Session.t()
  def admit!(%Session{kind: :worker, ticket_ref: ref} = session, opts) when is_binary(ref) do
    worker = Ontic.Workers.get(ref)
    ticket = (worker && worker.ticket_id) || ref

    project_id =
      cond do
        worker && worker.pm_instruction_id -> worker.project_id
        worker && worker.project_id -> worker.project_id
        session.project_id -> session.project_id
        true -> nil
      end

    row =
      if project_id do
        lock_instruction(project_id, ticket)
        current(project_id, ticket)
      end

    cond do
      opts[:pm_instruction_id] ->
        reserve!(session, worker, row, opts)

      row && (is_nil(worker) || protected_board?(row.board, worker.board)) ->
        unless owner_started?(row) or resume?(worker, row, session, opts[:resume]),
          do: refuse!()

      worker && worker.pm_instruction_id ->
        refuse!()

      true ->
        :ok
    end

    session
  end

  def admit!(session, _), do: session

  # A worker can resume into a newer session without changing its original link.
  # The workspace switch gates new work. An existing reservation survives rollback.
  defp resume?(%{pm_instruction_id: id} = worker, row, session, %Session{} = previous)
       when is_binary(id) do
    with true <- row.instruction != "hold" and session.project_id == worker.project_id,
         %{dispatch_session_id: reserved} when is_binary(reserved) <- Repo.get(__MODULE__, id),
         %Session{} = original <- Repo.get(Session, reserved) do
      previous.kind == :worker and previous.ticket_ref == worker.ticket_ref and
        previous.project_id == worker.project_id and previous.agent_id == original.agent_id and
        DateTime.compare(previous.inserted_at, original.inserted_at) != :lt
    else
      _ -> false
    end
  end

  defp resume?(_, _, _, _), do: false

  defp reserve!(session, worker, row, opts) do
    unless worker && row && worker.status == :starting && worker.pm_instruction_id == row.id &&
             opts[:pm_instruction_id] == row.id && session.project_id == row.project_id,
           do: refuse!()

    case check(worker) do
      :ok ->
        row
        |> Ecto.Changeset.change(
          dispatched_at: row.dispatched_at || DateTime.utc_now(),
          dispatch_session_id: session.id,
          failure: nil,
          retry_at: nil
        )
        |> Repo.update!()

        {:ok, _} = Ontic.Runtime.Inbox.system(session.id, opts[:pm_kickoff], "kickoff")

      :defer ->
        Repo.rollback(:pm_defer)

      _ ->
        refuse!()
    end
  end

  defp refuse!, do: Repo.rollback({:refused, @stale})
end
