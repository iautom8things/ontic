defmodule Ontic.Workers do
  @moduledoc """
  Workers: one agent session per bw ticket or ad-hoc brief, started from
  the Worker template in a git worktree of its repo (ontic.workers). The PM
  steers them with the workers tools (`Ontic.Tools.Workers`) and the owner
  from /workers; both go through this module.

    * `start/3` finds the ticket on the configured boards
      (`Ontic.Workers.Tickets`), answers with the existing worker when the
      ticket has a live or queued one, asks `Ontic.Domains` before any
      worktree, queue row or launch, queues the worker when the cap is full,
      and otherwise makes or reuses the worktree (`Ontic.Worktrees`) and
      launches through `Ontic.Runtime.start_session/2`, the one launch path,
      keyed `{:worker, ticket_ref}` with the caller's session as parent.
      A harness, model, profile or effort the call names applies to that
      session only and writes no agent version.
    * At most `cap/0` worker sessions run at once (`config :ontic,
      Ontic.Workers, cap:`, default 8). The next one queues as a row, so the
      queue survives a restart in its order, and `promote/0` starts the
      oldest queued worker when a slot frees. `start_now/2` starts a queued
      worker above the cap, the owner's Start now anyway.
    * `stop/2` records who stopped a live worker through
      `Ontic.Ledger.transact/4` and ends its session; the worktree and the
      branch stay. On a queued worker it leaves the queue; on an ended one it
      errors and changes nothing. `message/3` puts one message in a live
      worker's session inbox.
    * A worker stores its starter’s mark only within the same domain when it starts or queues.
    * `start_brief/3` starts a worker on an ad-hoc brief instead of a
      ticket (ontic.workers.prompt_workers), on a project's or a listed
      repo's checkout, never an arbitrary path, so a repo with no bw board
      can have one. Its ref, `adhoc-<slug>-<4hex>`, is picked under the
      workers lock and never reuses an ended worker's. Both the caller's
      domain and login are checked before anything is written. The
      brief, screened through `Ontic.Secrets`, waits in a 0600 file
      (`Ontic.Paths.worker_brief/1`) while the worker is queued, starting
      or failed, so Start now and Retry find it, and goes once the kickoff
      reaches the session's inbox or the worker leaves the queue. `retry/3`
      starts any worker again the way it first ran.
    * `status/2` reads the records and the session's in-memory state and
      writes nothing. `apply_moves/4` writes the track
      (`Ontic.Workers.Track`) from the worker's own events, forward only.

  Nothing here removes a worktree, deletes a branch, runs gh or asks
  GitHub anything. `Ontic.Jobs.WorktreeSweep` puts away worktrees nobody
  uses and those of merged work, and a worker's comes back when it starts again.
  """
  import Ontic.Repo.Dialect, only: [overlaps: 2]

  import Ecto.Query,
    only: [from: 2, dynamic: 1, dynamic: 2, with_cte: 3, union_all: 2, subquery: 1]

  alias Ontic.{
    Agents,
    Bw,
    Domains,
    Harness,
    Ledger,
    Paths,
    Projects,
    Repo,
    Runtime,
    Secrets,
    StartModels,
    Threads
  }

  alias Ontic.Fleet.Served
  alias Ontic.{Terminals, Worktrees}
  alias Ontic.Agents.{Agent, Icon, Presence}
  alias Ontic.Harness.Models
  alias Ontic.Holds.Hold
  alias Ontic.OwnServers.Allowances
  alias Ontic.Pending
  alias Ontic.Pending.Item
  alias Ontic.Projects.{Project, Shared}
  alias Ontic.Repos.Catalog
  alias Ontic.Runtime.{Asks, Inbox, Launch, Reaper, Records}
  alias Ontic.Safety.AskFirst
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.Thread
  alias Ontic.Tools.{Render, Tokens}
  alias Ontic.Workers.{Admission, Commitment, Mail, Server, Signs, Team, Tickets, Worker}

  require Logger

  @ref ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/
  @harnesses ~w(claude codex antigravity grok)a
  @system {:system, :workers}
  @status_cap 50
  # Its program ended by itself or answered no more.
  @crashes [:crashed, :error, :hung]
  @work_files 20
  @slug_max 20
  @title_max 72
  @default_sync_start_wait_ms 25_000

  @typedoc """
  Who starts, stops or messages a worker: the ledger actor, the calling
  agent and session (nil for the owner) and the project a ticket falls back to
  when no project holds its board. One on a linked machine has `ask?` when that machine said that
  what it starts has to ask.
  """
  @type caller :: %{
          actor: Ledger.actor(),
          agent_id: String.t() | nil,
          session_id: String.t() | nil,
          project: Project.t() | nil
        }

  @doc "How many worker sessions run at once, a workspace limit."
  @spec cap() :: pos_integer()
  def cap, do: Ontic.Settings.limit(:worker_cap)

  @doc "The owner as a caller, with the project a page is filtered to."
  @spec owner(Project.t() | nil) :: caller()
  def owner(project \\ nil),
    do: %{actor: :owner, agent_id: nil, session_id: nil, project: project}

  @doc """
  An agent on another of the owner's machines as a caller
  (ontic.workers.remote_callers): a `:remote_agent` actor, with no local
  agent, session or project, so its worker's session has no parent here.
  """
  @spec remote_caller(Ledger.actor()) :: caller()
  def remote_caller({:remote_agent, _peer, _agent, _session_id, _domain} = actor),
    do: %{actor: actor, agent_id: nil, session_id: nil, project: nil}

  @doc "The worker of `ticket_ref`, or nil."
  @spec get(String.t()) :: Worker.t() | nil
  def get(ticket_ref), do: Repo.get_by(Worker, ticket_ref: ticket_ref)

  @doc "The ref of the worker that the session `id` here belongs or belonged to, or nil."
  @spec ref_of(term()) :: String.t() | nil
  def ref_of(id) do
    with {:ok, id} <- Ontic.UUID.cast_text(id),
         %Session{kind: :worker, ticket_ref: "" <> _ = ref} <- Repo.get(Session, id) do
      ref
    else
      _none -> nil
    end
  end

  # A ticket's later start is another run, with sessions of its own. A run's first session is
  # the one its row names, and what resumed it came after.
  defp same_run(worker, id) when is_nil(worker) or is_nil(id), do: :ok

  defp same_run(%Worker{ticket_ref: ref, session_id: first}, id) do
    with "" <> _ <- first,
         %Session{ticket_ref: ^ref} = named <- Repo.get(Session, id),
         %Session{inserted_at: began} <- Repo.get(Session, first),
         true <- named.id == first or DateTime.after?(named.inserted_at, began) do
      :ok
    else
      _another ->
        {:error,
         "That session is of an earlier run of #{ref}, which was started again since, so nothing was done. Name the ticket to reach the run it has now."}
    end
  end

  @doc """
  How a sentence names the worker on `ticket_ref`: "The bw-ev4 worker".
  A ticket's title names a worker in rows and headers, never as a
  sentence's subject: titles are imperatives, so "Stop the poller wants to
  run rm build" reads as an order.
  """
  @spec subject(String.t()) :: String.t()
  def subject(ticket_ref), do: "The #{ticket_ref} worker"

  ## Start

  @doc """
  Starts a worker on `ticket_ref` (ontic.workers.start_runs_worker).
  Options: `:harness`, `:model`, `:profile` and `:effort` (ontic.workers.effort).
  `notify: true` sends the calling session a notice when the worker goes idle
  after a turn, ends or fails to start from the queue
  (`notify_starter/2`). Answers
  `{:ok, answer}` with status starting or running (the ticket, harness,
  model, profile, worktree and session id), queued (its position and "All 8
  worker slots are busy, so it starts when one frees up."), or the existing
  worker's state; or `{:error, message}`.

  Before anything else it asks whether another of the owner's machines runs
  or queues a worker on the same ref (`Ontic.Fleet.Remote.live_worker/2`,
  ontic.workers.cross_host_duplicate) and, unless the call passes
  `anyway: true`, answers that worker's machine and state and starts
  nothing. The check reads the peers' last snapshots in memory, so it is
  advisory: the hard one-worker rule is this machine's own, under its
  `ontic_workers` advisory lock, and two machines starting the same
  ticket within one snapshot's coalesce window, or a peer out of reach,
  still get past it.

  `:place` and `:work` come with a start from a linked machine that nobody sent
  here by name. It never queues, and its answer has an `:admission`
  (`Ontic.Workers.Admission`).
  """
  @spec start(caller(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def start(caller, ticket_ref, opts \\ []) do
    caller
    |> once(opts[:start_id], fn ->
      with :ok <- Admission.allowed(caller.actor, opts[:place]),
           do: start_ticket(caller, ticket_ref, opts)
    end)
    |> Admission.answer(opts[:place])
  end

  # A start from a linked machine carries that machine's id for it
  # (ontic.workers.start_once). A known id answers with its worker, whatever became of
  # it, before anything reads the board. The answer names the id once the row holds it.
  defp once(_caller, nil, start), do: start.()

  defp once(caller, id, start) do
    result =
      case started_by_id(id) do
        nil -> start.()
        worker -> known(caller, worker, id)
      end

    with {:ok, answer} <- result do
      case started_by_id(id) do
        nil -> result
        worker -> {:ok, Map.merge(answer, %{start_id: id, start: run_of(worker, id)})}
      end
    end
  end

  # The id came with a key that does not see its worker, so the answer names nothing.
  defp known(caller, worker, id) do
    if visible_worker(caller, worker),
      do: existing_answer(caller, worker, id),
      else: {:error, "That start is not one this key can see."}
  end

  defp started_by_id(nil), do: nil

  defp started_by_id(id) do
    Repo.one(
      from w in Worker,
        where:
          overlaps(w.start_ids, type(^[id], {:array, Ecto.UUID})) or
            overlaps(w.past_start_ids, type(^[id], {:array, Ecto.UUID})),
        limit: 1
    )
  end

  defp run_of(worker, id), do: if(id in worker.start_ids, do: "current", else: "replaced")

  @doc """
  What became of the start `id` that a linked machine sent
  (ontic.workers.start_once): "current" or, when a later start runs the ticket
  now, "replaced", with its worker as `status/3` answers it and the start ids of
  the run that worker is on. `:hidden` when the caller's key does not see that
  worker, and nil for a start that never came.
  """
  @spec start_status(String.t(), DateTime.t(), keyword()) ::
          {String.t(), map(), [String.t()]} | :hidden | nil
  def start_status(id, now, opts) do
    with %Worker{} = worker <- started_by_id(id) do
      answer = status(worker.ticket_ref, now, opts)

      cond do
        answer == [] -> :hidden
        # A later run began in between, and the answer may be of that one.
        started_by_id(id).start_ids != worker.start_ids -> start_status(id, now, opts)
        true -> {run_of(worker, id), hd(answer), worker.start_ids}
      end
    end
  end

  @doc """
  Whether the linked machine `name` runs a start once by its id and begins it at a named branch,
  as `Ontic.Fleet.Remote.takes_starts?/1` says it. Nil while this machine has not heard from it.
  """
  @spec takes_starts?(String.t()) :: boolean() | nil
  def takes_starts?(name),
    do: name |> Ontic.Fleet.Store.get() |> Ontic.Fleet.Remote.takes_starts?()

  @doc "Whether the linked machine `name` finds a worker by its session. Nil as in `takes_starts?/1`."
  @spec finds_by_session?(String.t()) :: boolean() | nil
  def finds_by_session?(name),
    do: name |> Ontic.Fleet.Store.get() |> Ontic.Fleet.Remote.knows_workers?()

  @doc "The linked machine that runs the worker with the session `id`, and that worker, or nil."
  @spec with_session_there(String.t(), boolean()) :: {String.t(), map()} | nil
  defdelegate with_session_there(id, work?), to: Ontic.Fleet.Remote, as: :worker_with_session

  @doc "Why a start with `effort` does not go to the linked machine `name`, or nil."
  @spec effort_refusal(String.t(), String.t() | nil) :: String.t() | nil
  defdelegate effort_refusal(name, effort), to: Ontic.Fleet.Remote

  defp start_ticket(caller, ticket_ref, opts) do
    # A preview constrains lookup without turning a bare ticket into an explicit board claim.
    board = opts[:board] || opts[:preview_board]

    resolve = fn scope ->
      with {:ok, ticket} <-
             Tickets.resolve(caller.actor, ticket_ref, caller.project,
               board: board,
               scope: scope
             ),
           :ok <- visible_target(scope, ticket.project),
           do: {:ok, ticket}
    end

    with :ok <- not_quiet(),
         :ok <- valid_ref(ticket_ref),
         :ok <- valid_from(opts[:from]),
         {:ok, ticket} <- resolve.(start_scope(caller)),
         {:ok, identity, board_key} <- Bw.Identity.for_start(ticket.board, opts[:board_key]) do
      worker = Bw.TicketKey.worker(ticket.board, ticket_ref, identity)

      cond do
        worker && active(worker.ticket_ref) ->
          existing_answer(caller, worker, opts[:start_id])

        remote = elsewhere(caller, ticket_ref, board_key, opts) ->
          remote

        true ->
          start_new(caller, ticket, identity, opts)
      end
    end
  end

  @doc "Whether `from`, the branch a start names to begin at, can be one. Nil is none."
  @spec valid_from(String.t() | nil) :: :ok | {:error, String.t()}
  def valid_from(nil), do: :ok

  def valid_from(from),
    do: if(Worktrees.valid_branch?(from), do: :ok, else: {:error, Worktrees.bad_branch()})

  # Asked before any row changes, so a queued worker keeps its place for the
  # next ordinary boot (ontic.platform.quiet_boot).
  defp not_quiet do
    if Ontic.Application.quiet?(),
      do: {:error, "Ontic runs quiet, for reading only, so no worker starts."},
      else: :ok
  end

  # The advisory cross-host check (ontic.workers.cross_host_duplicate). A
  # work session never learns of a worker on a personal-only machine.
  defp elsewhere(caller, ref, board_key, opts) do
    with false <- opts[:anyway] == true,
         %{instance: name} = worker <- Ontic.Fleet.Remote.live_worker(ref, board_key: board_key),
         false <- Bw.scope(caller.actor) == {:agent, :work} and worker.domain == :personal do
      {:ok,
       %{
         ticket: ref,
         status: worker.state,
         instance: name,
         message: "#{ref} already has a worker on #{name}. Nothing new started."
       }}
    else
      _none -> nil
    end
  end

  defp worker_scope(%{actor: {:agent, _, sid, _}}) do
    case Repo.get(Session, sid) do
      nil ->
        {:agent, :work}

      session ->
        domain = Domains.reads(session)

        case Domains.shared_project_id(domain, session.project_id) do
          nil -> {:agent, domain}
          id -> {:agent, :work, id}
        end
    end
  end

  # The link of the caller gets all of the project (ontic.access.req.shared_project).
  defp worker_scope(%{whole?: true}), do: {:agent, :personal}
  defp worker_scope(caller), do: Bw.scope(caller.actor)

  # A personal board's tickets stay out of sight of a work session until the owner
  # agreed that its thread crosses.
  defp start_scope(caller) do
    scope = worker_scope(caller)
    session = work_scope?(scope) && caller[:session_id] && Repo.get(Session, caller.session_id)

    if session && Domains.Crossing.allowed?(session, :personal),
      do: {:agent, :personal},
      else: scope
  end

  # What `find` answers in the caller's scope. When only the other domain has it,
  # a thread whose owner agreed to cross gets it and any other a caution.
  defp in_reach(caller, what, find) do
    scope = worker_scope(caller)
    session = work_scope?(scope) && caller[:session_id] && Repo.get(Session, caller.session_id)

    with {no, _why} = missing when no in [:error, :missing] <- find.(scope) do
      wide = session && find.({:agent, :personal})

      if match?({:ok, _}, wide) do
        with :ok <- Domains.Crossing.check(session, :personal, what), do: wide
      else
        missing
      end
    end
  end

  defp visible_target({:agent, :work, id}, %Project{id: id}), do: :ok

  defp visible_target({:agent, :work, _}, %Project{domain: :personal}),
    do: {:error, Domains.rule()}

  defp visible_target({:agent, :work}, %Project{domain: :personal}), do: {:error, Domains.rule()}
  defp visible_target(_, _), do: :ok

  defp start_new(caller, %{ref: ref} = ticket, identity, opts) do
    with :ok <- if(opts[:again], do: :ok, else: Tickets.one_repo(ticket)),
         {:ok, instruction} <-
           Commitment.authorize(caller, ticket, opts[:pm_revision]),
         {:ok, run} <- run_on(opts),
         run = place(run, login_domain(caller, ticket_domain(ticket)), opts[:account]),
         :ok <- domain(caller, ticket.project || ticket_domain(ticket), run),
         {:ok, run} <- with_effort(run, opts),
         :ok <- Admission.login(run, opts[:place]) do
      key = Bw.TicketKey.claim!(identity, ref, not is_nil(opts[:board]))
      ref = key.worker_ref

      # A ticket on no project runs in its board's domain, which the row
      # keeps for the launch, a resume and the work-only reads.
      ticket =
        Map.merge(ticket, %{
          ref: ref,
          pm_instruction_id: instruction,
          ticket_key_id: key.id,
          ticket_id: key.ticket_id,
          notify: opts[:notify] == true,
          start_id: opts[:start_id],
          again: opts[:again],
          from: opts[:from],
          domain: if(ticket.project, do: Map.get(ticket, :domain), else: ticket_domain(ticket))
        })

      reserved =
        locked(caller.actor, "Started a worker on #{ref}", fn ->
          cond do
            refused = moved_on(ref, opts[:stuck]) ->
              {:error, refused}

            worker = started_by_id(opts[:start_id]) || active(ref) ->
              {:error, {:existing, worker}}

            busy = Admission.busy(opts, queue_required?()) ->
              {:error, {:busy, busy}}

            queue_required?() ->
              {:queued, worker} = enqueue!(ticket, run, caller)
              approve_start!(caller.actor, worker)
              {:queued, worker}

            true ->
              worker = upsert!(ticket, run, caller, %{status: :starting})
              approve_start!(caller.actor, worker)
              {:go, worker}
          end
        end)

      if Commitment.owner?(caller.actor),
        do: Commitment.broadcast(ticket.project && ticket.project.id)

      case reserved do
        {:error, {:existing, worker}} ->
          existing_answer(caller, worker, opts[:start_id])

        {:error, {:busy, why}} ->
          {:ok, %{admission: "busy", message: why}}

        {:error, message} ->
          {:error, message}

        {:queued, worker} ->
          queued(worker)

        {:go, worker} ->
          begin(worker, caller, opts[:place], %{description: ticket[:description]})
      end
    end
  end

  # A start with a place is answered before its worktree is made. Whoever sent it
  # hears the rest by its start id (ontic.workers.start_once).
  defp begin(worker, caller, place, kickoff_ctx \\ %{})

  defp begin(worker, caller, nil, kickoff_ctx),
    do: start_taken_bounded(worker, caller, kickoff_ctx)

  defp begin(worker, caller, _place, kickoff_ctx) do
    _ = start_taken_bounded(worker, caller, kickoff_ctx, 0)

    {:ok,
     %{
       admission: "accepted",
       ticket: worker.ticket_ref,
       status: "starting",
       message: "#{Ontic.Instances.name()} took #{worker.ticket_ref} and sets it up now."
     }}
  end

  defp asking_peer({:remote_agent, name, _, _, _}), do: name
  defp asking_peer({:owner, "peer:" <> name}), do: name
  defp asking_peer(_actor), do: nil

  defp approve_start!(actor, worker),
    do: if(Commitment.owner?(actor), do: Commitment.approve_start!(worker))

  defp sync_start_wait_ms do
    Keyword.get(config(), :sync_start_wait_ms, @default_sync_start_wait_ms)
  end

  defp start_worker_task(fun) do
    if Process.whereis(Ontic.Workers.Tasks),
      do: Task.Supervisor.start_child(Ontic.Workers.Tasks, fun),
      else: Task.start(fun)
  end

  @doc false
  def starter_key(ref), do: Runtime.registry_key({Ontic.Workers.Starter, ref})

  @doc false
  def starter_live?(ref) do
    Ontic.Runtime.Registry
    |> Registry.lookup(starter_key(ref))
    |> Enum.any?(fn {pid, _} -> Process.alive?(pid) end)
  end

  defp with_starter_registration(ref, fun) do
    key = starter_key(ref)
    registered? = match?({:ok, _}, Registry.register(Ontic.Runtime.Registry, key, :starter))
    Server.track_start(ref, self())
    prev_trap = Process.flag(:trap_exit, true)

    try do
      fun.()
    after
      Process.flag(:trap_exit, prev_trap)
      Server.untrack_start(ref, self())
      if registered?, do: Registry.unregister(Ontic.Runtime.Registry, key)
    end
  end

  defp stop_starter_process(ref) do
    for {pid, _} <- Registry.lookup(Ontic.Runtime.Registry, starter_key(ref)),
        pid != self(),
        Process.alive?(pid) do
      send(pid, {:cancel, ref})
      Process.exit(pid, :shutdown)
    end

    :ok
  end

  defp cancelled_start? do
    receive do
      {:cancel, _ref} -> true
      {:EXIT, _from, :shutdown} -> true
    after
      0 -> false
    end
  end

  @doc false
  def reclaim_stranded_start(ref, reason) do
    reclaimed =
      locked(@system, "Recovered stranded worker start on #{ref}", fn ->
        case get(ref) do
          %Worker{status: :starting} = worker ->
            if starter_live?(ref) or Runtime.live?({:worker, ref}) do
              {:error, :still_active}
            else
              message = "Worker startup stopped unexpectedly before launch finished."

              Logger.warning(
                "reclaiming stranded :starting worker #{ref} after starter exit: #{inspect(reason)}"
              )

              set!(worker, %{status: :failed, error: message})
            end

          _other ->
            {:error, :not_starting}
        end
      end)

    case reclaimed do
      %Worker{status: :failed} = failed ->
        notify_async(ref, {:failed, failed.error, failed_stamp(failed)})
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  The domain a found ticket's worker runs in:
  personal when its project is, else its board's.
  """
  @spec ticket_domain(%{project: Project.t() | nil, board: String.t()}) :: :work | :personal
  def ticket_domain(%{project: %Project{domain: :personal}}), do: :personal
  def ticket_domain(ticket), do: Bw.Boards.domain(ticket.board)

  # The harness, model and profile the call names, checked, and the ones the
  # session runs on: the Worker template's where the call names none.
  defp run_on(opts) do
    with {:ok, version} <- worker_version(),
         {:ok, harness} <- harness(opts[:harness]) do
      run = harness || version.harness
      profile = blank(opts[:profile])
      model = blank(opts[:model])

      {:ok,
       %{
         requested: %{harness: harness, model: model, profile: profile, effort: nil},
         harness: run,
         profile: profile || version.profile,
         model: model || model_for(run, version)
       }}
    end
  end

  # A new install makes its agents with the first thread, and a worker can come before it.
  defp worker_version do
    case template() || first_template() do
      %Agent{} = template ->
        {:ok, Agents.current_version(template)}

      nil ->
        {:error,
         "#{Ontic.Instances.name()} has no Worker agent yet. Sign in to an agent program there, then start the worker again."}
    end
  end

  defp first_template do
    case Ontic.Threads.with_first_agent(fn _agent -> {:ok, template()} end) do
      {:ok, template} ->
        template

      {:error, reason} ->
        Logger.warning("no Worker agent, and the first agents were not made: #{inspect(reason)}")
        nil
    end
  end

  # The effort the call names, checked against what the worker really runs on
  # (ontic.workers.effort). A Retry keeps the worker's own while its model takes it.
  defp with_effort(run, opts) do
    asked = blank(opts[:effort])

    case effort_fits(run, asked || opts[:own_effort] || to_level(run[:pick_effort])) do
      {:ok, effort} -> {:ok, put_in(run.requested[:effort], effort)}
      {:error, _why} when asked == nil -> {:ok, run}
      refused -> refused
    end
  end

  defp to_level(effort), do: effort && to_string(effort)

  defp effort_fits(_run, nil), do: {:ok, nil}

  defp effort_fits(run, effort) do
    with {:ok, _model, effort} <- Models.check(run.harness, run.profile, run.model, effort),
         do: {:ok, effort}
  end

  # A caller on another machine names the account it runs on. The worker takes the
  # login of that account here when its mark fits (ontic.domains.account_starts).
  defp place(%{requested: %{profile: nil}} = run, domain, account) do
    with {harness, profile} = login <- Ontic.Logins.of_account(account, run.harness),
         true <- Domains.fits?(domain, login) do
      requested = %{run.requested | harness: harness, profile: profile}
      %{run | profile: profile, requested: requested}
    else
      _ -> run |> on_pick(domain) |> for_domain(domain)
    end
  end

  defp place(run, domain, _account), do: run |> on_pick(domain) |> for_domain(domain)

  # What the owner picked for new workers of the domain, where the call names nothing else, or
  # that login alone, as the form on /workers does. It lands on the worker's row, so a queued start and Retry run on it too.
  defp on_pick(%{requested: asked} = run, domain) do
    with %Agent{} = template <- template(),
         %{harness: harness} = pick <- StartModels.pick(template, domain),
         true <- asked.harness in [nil, harness] and asked.profile in [nil, pick.profile],
         true <- asked.profile == nil or harness == run.harness,
         true <- asked.model == nil or harness == run.harness do
      picked = %{
        harness: harness,
        profile: pick.profile,
        model: asked.model || pick.model,
        effort: if(asked.model in [nil, pick.model], do: pick.effort)
      }

      run
      |> Map.merge(Map.delete(picked, :effort))
      |> Map.merge(%{requested: %{picked | effort: nil}, pick_effort: picked.effort})
    else
      _none_or_named -> run
    end
  end

  # A link for one domain gives its own logins, also in a project of the other one that the owner
  # opened to it.
  defp login_domain(caller, domain), do: link_domain(caller.actor) || domain

  # A worker the call names no profile for runs on a login of its ticket's
  # domain (ontic.workers.work_profile_default), so it answers its PM inside
  # that domain. The template's profile stays when it already fits, and when
  # this machine has none that fits better. The worker's row keeps the pick,
  # so a queued start and Retry run on it too.
  defp for_domain(%{requested: %{profile: nil}} = run, domain)
       when domain in [:work, :personal] do
    pair = {run.harness, run.profile}

    with false <- serves?(domain, pair) and Domains.enabled?(pair),
         {:ok, default} <- default(run, domain),
         true <- serves?(domain, {default.harness, default.profile}) do
      model =
        cond do
          run.requested.model -> run.requested.model
          default.harness == run.harness -> run.model
          true -> default.model
        end

      %{
        run
        | harness: default.harness,
          profile: default.profile,
          model: model,
          requested: %{run.requested | harness: default.harness, profile: default.profile}
      }
    else
      _keep -> run
    end
  end

  defp for_domain(run, _domain), do: run

  defp serves?(:work, profile), do: Domains.domain_of(profile) == :work
  defp serves?(:personal, profile), do: Domains.default?(:personal, profile)

  defp default(%{requested: %{harness: nil}}, domain), do: Domains.default_runtime(domain)

  defp default(%{harness: harness, model: model}, domain) do
    if profile = Domains.default_profile(harness, domain),
      do: {:ok, %{harness: harness, model: model, profile: profile}}
  end

  defp model_for(harness, %{harness: harness, model: model}), do: model
  defp model_for(harness, version), do: OnticWeb.AgentLive.Grid.model_for(harness, version.model)

  defp harness(nil), do: {:ok, nil}
  defp harness(""), do: {:ok, nil}
  defp harness(h) when h in @harnesses, do: {:ok, h}

  defp harness(h) when is_binary(h) do
    case Enum.find(@harnesses, &(Atom.to_string(&1) == String.downcase(String.trim(h)))) do
      nil -> {:error, "harness must be one of claude, codex, antigravity or grok."}
      found -> {:ok, found}
    end
  end

  defp harness(_h), do: {:error, "harness must be one of claude, codex, antigravity or grok."}

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank(_value), do: nil

  # ontic.workers.domain_rule_before_side_effects: the answer before any
  # worktree, queue row or launch. The owner starts a worker on any login; an
  # agent answers to Domains.agent_refusal/3 for its pick.
  defp domain(caller, project, run) do
    reason =
      Domains.link_refusal(link_domain(caller.actor), {run.harness, run.profile}) ||
        login_refusal(caller, project, {run.harness, run.profile})

    case reason do
      nil when is_struct(project, Project) ->
        case Ontic.Ontology.Impact.authorize(project.id, run) do
          :ok -> :ok
          {:error, {:refused, message}} -> {:error, message}
        end

      nil ->
        :ok

      reason ->
        {:error, reason}
    end
  end

  # The domains of a link decide its logins too, whatever this machine alone would allow.
  defp link_domain({:remote_agent, peer, _agent, _session, _domain}),
    do: Served.only_domain(peer)

  defp link_domain({:owner, "peer:" <> peer}), do: Ontic.Instances.only_domain(peer)
  defp link_domain(_here), do: nil

  # A queued worker starts under the link as it is by then.
  defp link_login(worker, pick) do
    only =
      cond do
        peer = worker.started_by_remote["peer"] -> Served.only_domain(peer)
        peer = worker.policy_peer -> Ontic.Instances.only_domain(peer)
        true -> nil
      end

    case Domains.link_refusal(only, {pick.harness, pick.profile}) do
      nil -> :ok
      why -> {:error, why}
    end
  end

  defp login_refusal(%{actor: {:agent, _, _, _}, session_id: id}, project, profile) do
    Domains.Crossing.login(id && Repo.get(Session, id), project, profile)
  end

  # With all of the project the owner said yes to a login of the link's domain.
  defp login_refusal(%{whole?: true}, _project, profile), do: Domains.refusal(profile)

  defp login_refusal(%{actor: {:remote_agent, _, _, _, _}}, project, profile),
    do: Domains.agent_refusal(project, profile)

  defp login_refusal(_caller, _project, profile), do: Domains.refusal(profile)

  defp queued(worker) do
    promote_async()
    position = position(worker)

    {:ok,
     %{
       ticket: worker.ticket_ref,
       status: "queued",
       position: position,
       message: queued_sentence()
     }}
  end

  @doc ~s(The queue's sentence: "All 8 worker slots are busy, so it starts when one frees up.")
  @spec queued_sentence() :: String.t()
  def queued_sentence,
    do: "All #{cap()} worker slots are busy, so it starts when one frees up."

  defp upsert!(ticket, run, caller, attrs) do
    worker = get(ticket.ref) || %Worker{ticket_ref: ticket.ref, session_ids: []}

    changes =
      %{
        title: ticket.title,
        project_id: ticket.project && ticket.project.id,
        board: ticket.board,
        pm_instruction_id: Map.get(ticket, :pm_instruction_id),
        ticket_key_id: Map.get(ticket, :ticket_key_id),
        ticket_id: Map.get(ticket, :ticket_id),
        repo: repo(worker, ticket),
        harness: run.requested.harness,
        model: run.requested.model,
        profile: run.requested.profile,
        effort: run.requested.effort,
        mode: Map.get(ticket, :mode, :ticket),
        domain: Map.get(ticket, :domain),
        notify_starter: Map.get(ticket, :notify, false) and caller.session_id != nil,
        queued_at: nil,
        started_by_agent_id: caller.agent_id,
        started_by_session_id: caller.session_id,
        started_by_remote:
          caller.actor
          |> remote()
          |> Team.with_names(caller[:team])
          |> says(caller)
          |> in_conversation(caller),
        policy_peer: asking_peer(caller.actor),
        stopped_by_remote: nil,
        session_id: nil,
        stopped_at: nil,
        stopped_by_agent_id: nil,
        error: nil,
        setup_log: nil,
        from_branch: Map.get(ticket, :from)
      }
      |> Map.merge(start_ids(worker, ticket))
      |> Map.merge(clean_track(worker, ticket))
      |> Map.merge(starter_fields(caller, brief_domain(ticket.project, ticket.domain)))
      |> Map.merge(asks(caller))
      |> Map.merge(attrs)

    worker
    |> Ecto.Changeset.change(changes)
    |> Repo.insert_or_update!()
    |> tap(fn row ->
      if row.status in [:queued, :starting], do: mark_pending_starts()

      if row.status == :queued,
        do: Ontic.Ontology.Impact.bind(:queue, row.id, row.project_id, run)
    end)
    |> tap(&Ontic.ThreadGroups.inherit(caller, &1.ticket_ref))
  end

  # A retry goes on in the repo that has its worktree.
  defp repo(%Worker{repo: "" <> repo, board: board}, %{again: true, board: board}), do: repo
  defp repo(_worker, ticket), do: ticket.repo

  # Saved before the start, so the worker asks whatever its template says, also when it waits.
  defp asks(caller), do: if(AskFirst.caller?(caller), do: %{permission: :ask}, else: %{})

  # Whether the session on the linked machine runs free, as that machine says.
  defp says(%{} = starter, %{run_free: true}), do: Map.put(starter, "run_free", true)
  defp says(starter, _caller), do: starter

  # The conversation there that started it, which outlives the session.
  defp in_conversation(%{} = starter, %{conversation: key}) when is_binary(key),
    do: Map.put(starter, "conversation", key)

  defp in_conversation(starter, _caller), do: starter

  # A new start on a ticket whose PR merged is new work. An open PR stays its own.
  defp clean_track(worker, ticket) do
    if worker.stage == :merged and ticket[:again] != true,
      do: %{stage: nil, merged_at: nil, pr_number: nil, branch_deleted_at: nil},
      else: %{}
  end

  # A retry goes on with the same start, so whoever sent it still hears its end.
  defp start_ids(_worker, %{again: true}), do: %{}

  defp start_ids(worker, ticket) do
    %{
      start_ids: List.wrap(ticket[:start_id]),
      past_start_ids: Enum.uniq(worker.past_start_ids ++ worker.start_ids)
    }
  end

  @pending_hint_table :ontic_workers_pending_hint

  @doc false
  @spec init_pending_hint() :: :ok
  def init_pending_hint do
    if :ets.whereis(@pending_hint_table) == :undefined do
      :ets.new(@pending_hint_table, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  @spec pending_starts_hint?() :: boolean()
  def pending_starts_hint? do
    case :ets.whereis(@pending_hint_table) do
      :undefined ->
        true

      _ ->
        case :ets.lookup(@pending_hint_table, pending_hint_scope()) do
          [{_, flag}] -> flag
          [] -> pending_hint_scope() == :global
        end
    end
  end

  @doc false
  @spec note_no_pending_starts() :: :ok
  def note_no_pending_starts do
    if :ets.whereis(@pending_hint_table) != :undefined do
      :ets.insert(@pending_hint_table, {pending_hint_scope(), false})
    end

    :ok
  end

  defp mark_pending_starts do
    if :ets.whereis(@pending_hint_table) != :undefined do
      :ets.insert(@pending_hint_table, {pending_hint_scope(), true})
    end

    :ok
  end

  defp pending_hint_scope, do: Ontic.Env.async_owner() || :global

  @doc """
  Who a `:remote_agent` actor is, as `started_by_remote` and
  `stopped_by_remote` keep it (ontic.workers.remote_callers); nil for any
  local actor.
  """
  @spec remote(Ledger.actor()) :: map() | nil
  def remote({:remote_agent, peer, agent, session_id, domain}),
    do: %{"peer" => peer, "agent" => agent, "session_id" => session_id, "domain" => "#{domain}"}

  def remote(_actor), do: nil

  @doc """
  Whether the machine `peer` may hear what became of the start `id` by having made
  it: no worker here has it, or its agent started that worker's present run. Another
  machine can have started the ticket again since.
  """
  @spec own_start?(String.t(), String.t()) :: boolean()
  def own_start?(id, peer) do
    with {:ok, id} <- Ontic.UUID.cast_text(id),
         %Worker{} = worker <- started_by_id(id) do
      own_run?(worker, peer)
    else
      _no_worker_has_it -> true
    end
  end

  defp own_run?(%Worker{started_by_remote: %{"peer" => peer}}, peer), do: true
  defp own_run?(_worker, _peer), do: false

  @doc "Whether an agent on the machine `peer` started the worker of `ticket_ref`."
  @spec started_from?(String.t() | nil, String.t()) :: boolean()
  def started_from?(ticket_ref, peer),
    do: is_binary(ticket_ref) and own_run?(get(ticket_ref), peer)

  defp starter_fields(caller, domain) do
    case starter_mark(caller, domain) do
      %{shape: _, hue: _} = pick -> Icon.to_fields(pick)
      _ -> %{icon_shape: nil, icon_hue: nil}
    end
  end

  defp starter_mark(%{actor: {:remote_agent, peer, slug, _session, domain}}, domain)
       when domain in [:work, :personal] do
    peer
    |> Ontic.Fleet.Store.get()
    |> List.wrap()
    |> Ontic.Fleet.Remote.agents()
    |> Enum.find_value(fn agent ->
      if agent.slug == slug and agent.domain == domain, do: agent.mark
    end)
  end

  defp starter_mark(%{actor: {:remote_agent, _, _, _, _}}, _domain), do: nil

  defp starter_mark(%{agent_id: id}, domain)
       when is_binary(id) and domain in [:work, :personal] do
    Repo.one(
      from a in Agent,
        join: p in Project,
        on: p.id == a.project_id,
        where: a.id == ^id and p.domain == ^domain
    )
    |> Icon.mark_for()
  end

  defp starter_mark(_caller, _domain), do: nil

  @doc """
  The workers rows on `refs`, by ticket ref, for a page that reads worker
  sessions without their rows: a worker goes by its ticket's title and
  wears its stored pick (`Ontic.Agents.Icon.mark_for/1`, the template tile
  for a row stored before picks). A ref with no row is left out.
  """
  @spec by_ref([String.t()]) :: %{String.t() => Worker.t()}
  def by_ref([]), do: %{}

  def by_ref(refs),
    do: Map.new(Repo.all(from w in Worker, where: w.ticket_ref in ^refs), &{&1.ticket_ref, &1})

  # The session, through the one launch path, on the Worker template's
  # current version with the call's harness, model or profile in its place.
  defp launch(worker, direct?, template, project, pick, kickoff_ctx) do
    case Repo.reload(worker) do
      %Worker{status: :starting} = worker ->
        do_launch(worker, direct?, template, project, pick, kickoff_ctx)

      _cancelled_or_gone ->
        {:error, "#{worker.ticket_ref} was stopped before its session started."}
    end
  end

  defp do_launch(
         worker,
         direct?,
         template,
         project,
         %{harness: harness, profile: profile, model: model, effort: effort},
         kickoff_ctx
       ) do
    opts = [
      kind: :worker,
      ticket_ref: worker.ticket_ref,
      worktree: worker.worktree,
      project: project,
      domain: worker.domain,
      parent_session_id: worker.started_by_session_id,
      harness: harness,
      profile: profile,
      model: model,
      effort: effort
    ]

    opts =
      if worker.pm_instruction_id do
        Keyword.merge(opts,
          pm_instruction_id: worker.pm_instruction_id,
          pm_kickoff: kickoff(worker, kickoff_ctx)
        )
      else
        opts
      end

    case Runtime.start_session(template, opts) do
      {:error, :pm_defer} ->
        defer(worker)

      {:ok, id} ->
        now = DateTime.utc_now()

        worker =
          write!(@system, "#{worker.ticket_ref} started", worker, fn w ->
            %{
              status: :started,
              session_id: id,
              session_ids: Enum.uniq(w.session_ids ++ [id]),
              started_at: now,
              stage: w.stage || :started
            }
          end)

        # Naming can finish while launch links the session to the worker.
        if worker.mode == :prompt do
          Repo.update_all(
            from(s in Session,
              join: w in Worker,
              on: w.session_id == s.id,
              where: s.id == ^id and is_nil(s.title),
              update: [set: [title: fragment("substr(?, 1, 120)", w.title)]]
            ),
            []
          )
        end

        kickoff_result =
          if worker.pm_instruction_id,
            do: :ok,
            else: kickoff!(id, worker, kickoff_ctx)

        case kickoff_result do
          :ok ->
            session = Repo.get(Session, id)

            {:ok,
             %{
               ticket: worker.ticket_ref,
               status: state_word(session),
               harness: Harness.label(session.harness),
               model: session.model,
               profile: session.profile,
               effort: worker.effort,
               project: project && project.slug,
               worktree: worker.worktree,
               session_id: id,
               stage: worker.stage,
               message:
                 String.trim_trailing(
                   "Started a worker on #{worker.ticket_ref}: #{Harness.label(session.harness)}, " <>
                     "#{session.model} on #{Ontic.Logins.label({session.harness, session.profile})}, in #{worker.worktree}. " <>
                     setup_problem(worker)
                 )
             }
             |> Map.reject(fn {_k, v} -> v in [nil, false] end)}

          {:error, reason} ->
            _ = Runtime.end_session(id)

            message =
              "The worker started, but did not take its instructions. " <>
                Ontic.Reason.words(reason, "A worker's first message") <> " Try again."

            failed =
              write!(@system, "#{worker.ticket_ref} did not start", worker, fn _ ->
                %{status: :failed, error: message}
              end)

            unless direct?,
              do: notify_async(worker.ticket_ref, {:failed, message, failed_stamp(failed)})

            {:error, message}
        end

      {:error, reason} ->
        if match?({:refused, _}, reason) and Runtime.updating?(reason) do
          defer_current(worker)
        else
          message = launch_error(reason, harness, profile, worker)

          failed =
            write!(@system, "#{worker.ticket_ref} did not start", worker, fn _ ->
              %{status: :failed, error: message}
            end)

          unless direct?,
            do: notify_async(worker.ticket_ref, {:failed, message, failed_stamp(failed)})

          {:error, message}
        end
    end
  end

  defp launch_error({:refused, message}, _harness, _profile, _worker), do: message

  defp launch_error(:live, _harness, _profile, _worker),
    do: "The ticket still has a live session."

  defp launch_error({:launch_failed, inner}, harness, profile, worker),
    do: launch_error(inner, harness, profile, worker)

  defp launch_error(:worktree_busy, _harness, _profile, worker) do
    case conflicting_worktree_session(worker && worker.worktree, worker && worker.ticket_ref) do
      nil ->
        "Another live session is already running in #{(worker && worker.worktree) || "this worktree"}. End it, then try again."

      who ->
        "Another live session (#{who}) is already running in #{worker.worktree}. End or stop it before starting #{worker.ticket_ref}."
    end
  end

  defp launch_error(:worktree_gone, _harness, _profile, _worker),
    do: "The worktree is gone and could not be brought back. The log says why."

  defp launch_error(:no_worktree, _harness, _profile, _worker),
    do: "No worktree path was ready for this worker. Retry to recreate the worktree."

  defp launch_error(:deploy_verifying, _harness, _profile, _worker),
    do: "An Ontic deploy is currently verifying. Wait for verification to finish, then try again."

  defp launch_error({:not_executable, path}, harness, _profile, _worker),
    do:
      "The #{Harness.label(harness)} executable at #{path} is not executable. Check permissions or pick another harness."

  defp launch_error({:enoent, path}, harness, _profile, _worker),
    do:
      "The #{Harness.label(harness)} executable at #{path} was not found. Install it or pick another harness."

  defp launch_error({tag, _harness}, harness, _profile, _worker)
       when tag in [:no_executable, :native_unavailable],
       do:
         "#{Harness.label(harness)} does not run on #{Ontic.Instances.name()}. " <>
           "Install it there and sign in, or pick another harness."

  defp launch_error({:exec, exec_reason}, harness, profile, _worker) do
    "#{Harness.label(harness)} did not start on #{profile}. " <>
      Ontic.Reason.words(exec_reason, "The launch of #{harness}/#{profile}")
  end

  defp launch_error({:unknown_profile, _h, prof}, harness, _profile, _worker),
    do: "Unknown #{Harness.label(harness)} profile #{prof}. Pick an installed profile."

  defp launch_error({:builtin_tools_on, _h}, harness, _profile, _worker),
    do: "#{Harness.label(harness)} cannot run with built-in tools disabled."

  defp launch_error({:no_harness_module, _mod}, harness, _profile, _worker),
    do: "Harness #{Harness.label(harness)} is not available in this build."

  # The card shows words; the raw reason goes to the log, which Diagnose reads.
  defp launch_error(reason, harness, profile, _worker) do
    "The session did not start on #{Harness.label(harness)}, #{profile}. " <>
      Ontic.Reason.words(reason, "The start of a worker") <>
      " Try again, or pick another harness."
  end

  defp conflicting_worktree_session(nil, _ticket_ref), do: nil

  defp conflicting_worktree_session(path, ticket_ref) do
    query =
      from s in Session,
        where: s.status != :ended and (s.cwd == ^path or s.worktree == ^path),
        order_by: [desc: s.inserted_at],
        limit: 1

    query =
      if is_binary(ticket_ref),
        do: from(s in query, where: s.kind != :worker or s.ticket_ref != ^ticket_ref),
        else: query

    case Repo.one(query) do
      %Session{kind: :worker, ticket_ref: ref} when is_binary(ref) ->
        "worker #{ref}"

      %Session{kind: :chat, thread_id: tid} when is_binary(tid) ->
        "thread #{tid}"

      %Session{id: id, kind: kind} ->
        "#{kind} session #{id}"

      nil ->
        nil
    end
  end

  # The brief goes into the kickoff, and its file goes once the kickoff is
  # in the session's inbox.
  defp kickoff!(id, %Worker{mode: :prompt, ticket_ref: ref} = worker, _ctx) do
    case Runtime.send_system(id, kickoff_brief(worker, read_brief(ref)), "kickoff") do
      {:error, reason} ->
        {:error, reason}

      _delivered ->
        drop_brief(ref)
        :ok
    end
  end

  defp kickoff!(id, worker, ctx) do
    case Runtime.send_system(id, kickoff(worker, ctx), "kickoff") do
      {:error, reason} -> {:error, reason}
      _delivered -> :ok
    end
  end

  defp kickoff(worker, ctx) do
    ticket_id = worker.ticket_id || worker.ticket_ref

    title_part =
      if is_binary(worker.title) and worker.title != "", do: " (#{worker.title})", else: ""

    excerpt =
      case ticket_description(worker, ctx) do
        desc when is_binary(desc) ->
          trimmed = String.trim(desc)

          cond do
            trimmed == "" ->
              ""

            String.length(trimmed) > 1_500 ->
              "\n\nTicket summary:\n" <> String.slice(trimmed, 0, 1_497) <> "..."

            true ->
              "\n\nTicket summary:\n" <> trimmed
          end

        _ ->
          ""
      end

    "Your bw ticket is #{ticket_id}#{title_part}, on the board #{worker.board}. " <>
      where(worker) <> Team.intro(worker) <> "Start on it now." <> excerpt
  end

  defp ticket_description(_worker, %{description: desc}) when is_binary(desc) and desc != "",
    do: desc

  defp ticket_description(%Worker{board: board} = worker, _ctx) when is_binary(board) do
    case Bw.Store.get_detail(board, worker.ticket_id || worker.ticket_ref) do
      %{"description" => desc} when is_binary(desc) -> desc
      _ -> nil
    end
  end

  defp ticket_description(_worker, _ctx), do: nil

  # copy: agent
  defp kickoff_brief(worker, brief) do
    head = "You have an ad-hoc brief, with no bw ticket. " <> where(worker) <> Team.intro(worker)

    case brief do
      {:ok, text} -> head <> "Start on it now. The brief:\n\n" <> text
      :none -> head <> "Your brief came in your earlier session. Pick it up where it left off."
    end
  end

  # copy: agent
  defp where(worker),
    do:
      "Your worktree is #{worker.worktree}, #{checked_out(worker)}. " <>
        begins_at(worker) <> setup_problem(worker)

  # A branch that was here before can be older than what another machine pushed.
  # copy: agent
  defp begins_at(%Worker{from_branch: from} = worker) do
    began = if from, do: "The start asked for the branch #{from} as its base. ", else: ""

    case Worktrees.Status.work_in(worker.worktree) do
      %{behind: 1} -> began <> "This branch is 1 commit behind origin. "
      %{behind: n} when n > 1 -> began <> "This branch is #{n} commits behind origin. "
      _even_or_unknown -> began
    end
  end

  # copy: agent
  defp checked_out(%Worker{worktree: path} = worker) do
    case Enum.find(Worktrees.Inventory.list(worker.repo), &(&1.path == path)) do
      %{branch: nil, sha: sha} -> "on commit #{sha} with no branch"
      %{branch: branch} -> "on branch #{branch}"
      nil -> "on branch #{worker.ticket_ref}"
    end
  end

  # copy: agent
  defp setup_problem(%Worker{setup_log: "" <> problem}) when problem != "",
    do: "Setting it up reported a problem: #{String.trim_trailing(problem, ".")}. "

  defp setup_problem(_worker), do: ""

  @doc """
  The owner's Start now anyway (ontic.workers.cap_queues_extra): a queued
  worker, or one that could not start, gets its worktree and starts through
  `Ontic.Runtime.start_session/2` at once, above the cap. The other
  queued workers keep their order.
  """
  @spec start_now(Ledger.actor(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def start_now(actor, ticket_ref) do
    with :ok <- not_quiet(), do: start_above_cap(actor, ticket_ref)
  end

  defp start_above_cap(actor, ticket_ref) do
    taken =
      locked(actor, "Started #{ticket_ref} now, above the cap", fn ->
        case get(ticket_ref) do
          %Worker{status: status, stopped_at: nil} = worker when status in [:queued, :failed] ->
            worker =
              set!(worker, %{
                status: :starting,
                queued_at: nil,
                error: nil,
                session_id: nil,
                pm_instruction_id: usable_instruction(actor, worker),
                policy_peer: queue_peer(worker) || asking_peer(actor)
              })

            approve_start!(actor, worker)
            worker

          _other ->
            {:error, "#{ticket_ref} is not waiting to start."}
        end
      end)

    case taken do
      %Worker{} = worker ->
        start_taken(worker)

      {:error, _message} = error ->
        error
    end
  end

  # An approval that no longer lets its worker begin gives way to the owner's tap.
  defp usable_instruction(actor, %Worker{pm_instruction_id: id} = worker) do
    if Commitment.owner?(actor) and not Ontic.Ops.Quiet.draining?() and
         Commitment.check(worker) != :ok,
       do: nil,
       else: id
  end

  @doc """
  Starts queued workers, oldest first, while fewer than the cap run
  (ontic.workers.cap_queues_extra). `Ontic.Workers.Server` calls it when a
  worker session ends, and the ReliabilitySweep every two minutes. While Ontic
  waits to restart for an update, the queue waits too.
  """
  @spec promote() :: :ok
  def promote do
    if not_quiet() == :ok and not Ontic.Ops.Quiet.draining?() do
      promote_next()
      # The queue goes first, then the ended workers a message waits for.
      Mail.hand_over_all()
    else
      :ok
    end
  end

  defp promote_next do
    taken =
      locked(@system, "A slot freed for the queue", fn ->
        with true <- active_count() < cap(),
             %Worker{} = worker <- next_queued() do
          set!(worker, %{status: :starting, queued_at: nil, policy_peer: queue_peer(worker)})
        else
          _ -> {:error, :none}
        end
      end)

    case taken do
      {:error, :none} ->
        :ok

      worker ->
        try do
          start_taken(worker)
        rescue
          error ->
            Logger.warning(
              "promoting queued worker #{worker.ticket_ref} raised: #{Exception.message(error)}"
            )

            message =
              "The worker did not start. " <> Ontic.Reason.words(error, "The start of a worker")

            failed =
              write!(@system, "#{worker.ticket_ref} did not start", worker, fn _ ->
                %{status: :failed, error: message}
              end)

            notify_async(worker.ticket_ref, {:failed, message, failed_stamp(failed)})
        catch
          kind, reason ->
            Logger.warning(
              "promoting queued worker #{worker.ticket_ref} exited (#{kind}): #{inspect(reason)}"
            )

            message = "Worker failed to start."

            failed =
              write!(@system, "#{worker.ticket_ref} did not start", worker, fn _ ->
                %{status: :failed, error: message}
              end)

            notify_async(worker.ticket_ref, {:failed, message, failed_stamp(failed)})
        end

        promote()
    end
  end

  @doc false
  def promote_async do
    if Process.whereis(Ontic.Workers.Tasks) do
      Task.Supervisor.start_child(Ontic.Workers.Tasks, &promote/0)
    end

    :ok
  end

  # Older agents stored the sender on the worker. Older operator starts
  # recorded it only on the ledger change that enqueued this attempt.
  defp queue_peer(%{policy_peer: peer}) when is_binary(peer), do: peer
  defp queue_peer(%{started_by_remote: %{"peer" => peer}}), do: peer
  defp queue_peer(%{queued_at: nil}), do: nil

  defp queue_peer(worker) do
    query =
      from r in "change_rows",
        join: c in Ontic.Ledger.Change,
        on: c.id == r.change_id,
        where:
          r.table_name == "workers" and r.row_id == ^worker.id and
            r.at >= type(^worker.queued_at, :utc_datetime_usec),
        order_by: [asc: r.at],
        limit: 1,
        select: {c.actor_kind, c.actor_id}

    case Repo.one(query) do
      {:owner, "peer:" <> name} -> name
      _ -> nil
    end
  end

  defp enqueue!(target, run, caller) do
    {:queued, upsert!(target, run, caller, %{status: :queued, queued_at: DateTime.utc_now()})}
  end

  defp queue_required? do
    active_count() >= cap() or Repo.exists?(from w in Worker, where: w.status == :queued)
  end

  defp next_queued do
    Repo.all(
      from w in Worker,
        where: w.status == :queued,
        order_by: [asc_nulls_last: w.queued_at, asc: w.inserted_at]
    )
    |> Enum.find(&(Commitment.check(&1) != :defer))
  end

  # Back in line, unless somebody stopped it meanwhile.
  defp defer_current(worker) do
    case Repo.reload(worker) do
      %Worker{status: :starting} = current ->
        defer(current)

      _cancelled ->
        {:error, "#{worker.ticket_ref} was stopped before its session started."}
    end
  end

  defp defer(worker) do
    write!(@system, "#{worker.ticket_ref} waits for admission", worker, fn _ ->
      %{status: :queued, queued_at: DateTime.utc_now()}
    end)

    {:ok,
     %{
       ticket: worker.ticket_ref,
       status: "queued",
       message: "Waiting for the board or host to be ready."
     }}
  end

  # A worker taken from the queue or reserved directly: its worktree,
  # then its session. A setup that fails leaves it
  # failed with the setup's error and bounded setup_log.
  # Messages that came meanwhile follow the first one (ontic.workers.mail).
  defp start_taken(worker, direct? \\ false, kickoff_ctx \\ %{}) do
    result = set_up(worker, direct?, kickoff_ctx)
    Mail.hand_over(worker.ticket_ref)
    result
  end

  defp set_up(worker, direct?, kickoff_ctx) do
    with_starter_registration(worker.ticket_ref, fn ->
      template = template()
      pick = worker_pick(worker, Agents.current_version(template))
      project = worker.project_id && Repo.get(Project, worker.project_id)

      if cancelled_start?() do
        {:error, "#{worker.ticket_ref} was stopped before its session started."}
      else
        result =
          with :ok <- Commitment.check(worker),
               :ok <- domain(owner(), project || worker.domain, pick),
               :ok <- link_login(worker, pick),
               {:ok, _effort} <- effort_fits(pick, pick.effort),
               do: checked_workspace(worker)

        case result do
          :defer ->
            defer_current(worker)

          {:ok, path, meta} ->
            if cancelled_start?() do
              {:error, "#{worker.ticket_ref} was stopped before its session started."}
            else
              case Repo.reload(worker) do
                %Worker{status: :starting} = current ->
                  current
                  |> then(
                    &write!(@system, "#{&1.ticket_ref} has its worktree", &1, fn _ ->
                      %{worktree: path, worktree_removed_at: nil, setup_log: meta[:setup_log]}
                    end)
                  )
                  |> launch(direct?, template, project, pick, kickoff_ctx)

                _cancelled ->
                  {:error, "#{worker.ticket_ref} was stopped before its session started."}
              end
            end

          {:error, message} ->
            record_start_failure(worker, message, nil, direct?)

          {:error, message, meta} ->
            record_start_failure(worker, message, meta[:setup_log], direct?)
        end
      end
    end)
  end

  defp record_start_failure(worker, message, setup_log, direct?) do
    case Repo.reload(worker) do
      %Worker{status: :starting} = current ->
        failed =
          write!(@system, "#{current.ticket_ref} did not start", current, fn _ ->
            %{status: :failed, error: message, setup_log: setup_log}
          end)

        unless direct?,
          do: notify_async(current.ticket_ref, {:failed, message, failed_stamp(failed)})

      _cancelled ->
        :ok
    end

    {:error, message}
  end

  defp worker_pick(worker, version) do
    harness = worker.harness || version.harness

    %{
      harness: harness,
      profile: worker.profile || version.profile,
      model: worker.model || model_for(harness, version),
      effort: worker.effort
    }
  end

  defp checked_workspace(%Worker{mode: :prompt, board: nil, ticket_key_id: nil} = worker),
    do: workspace(worker)

  defp checked_workspace(worker) do
    if Bw.TicketKey.current?(worker) do
      workspace(worker)
    else
      {:error, "The configured board no longer matches this queued ticket.", %{}}
    end
  end

  # The worktree this worker had comes back as it was, since its agent can have
  # switched branches there. Only then does its branch name one.
  defp workspace(worker) do
    %{repo: repo, root: root} = locate(worker)

    with "/" <> _ = path <- worker.worktree,
         # A worker that went on without its worktree can have left an empty folder there.
         _ = File.rmdir(path),
         {:ok, meta} <- Worktrees.locked(path, fn -> Worktrees.undo(path, repo) end) do
      {:ok, path, meta}
    else
      _none -> new_workspace(worker, repo, root)
    end
  end

  # At most two are built at once on this machine (ontic.workers.admission).
  defp new_workspace(%{ticket_ref: ref, from_branch: from}, repo, root) do
    build = fn -> Worktrees.ensure_detailed(repo, ref, root: root, from: from) end

    with nil <- Worktrees.registered(repo, ref),
         :cancelled <- Admission.in_turn(build, &cancelled_start?/0) do
      {:error, "#{ref} was stopped before its session started.", %{}}
    else
      path when is_binary(path) -> build.()
      built -> built
    end
  end

  # A brief's worktree sits beside its repo's checkout; a ticket's where its
  # board says.
  defp locate(%Worker{mode: :prompt, repo: repo}), do: %{repo: repo, root: Path.dirname(repo)}
  defp locate(worker), do: Tickets.locate(worker.board, worker.repo)

  ## Ad-hoc briefs

  @doc """
  Starts a worker on an ad-hoc brief, `prompt`, instead of a bw ticket
  (ontic.workers.prompt_workers). Options: `:repo` (a listed repo's key or
  checkout path), `:project` (a project's slug, for its repo; with a repo
  too, the repo must be the project's own), `:title` (by default the
  opening words of the brief), `:name` (the words its ref takes, by
  default the title's given or the repo's),
  `:harness`, `:model`, `:profile` and `:effort`. With
  neither a repo nor a project, the caller's project's repo serves. A brief that
  names no repo Ontic lists answers an
  error, as does one outside the caller's domain or on a login it may not pick,
  before anything is written. Answers as `start/3` does, with the new ref
  as its ticket.
  """
  @spec start_brief(caller(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def start_brief(caller, prompt, opts \\ []) do
    caller
    |> once(opts[:start_id], fn ->
      with :ok <- Admission.allowed(caller.actor, opts[:place]),
           do: new_brief(caller, prompt, opts)
    end)
    |> Admission.answer(opts[:place])
  end

  defp new_brief(caller, prompt, opts) do
    with :ok <- not_quiet(),
         {:ok, prompt} <- brief_text(prompt),
         :ok <- valid_from(opts[:from]),
         {:ok, run} <- run_on(opts),
         {:ok, target} <- brief_target(caller, opts),
         run =
           place(
             run,
             login_domain(caller, brief_domain(target.project, target.domain)),
             opts[:account]
           ),
         :ok <- domain(caller, target.project || target.domain, run),
         {:ok, run} <- with_effort(run, opts),
         :ok <- Admission.login(run, opts[:place]),
         {:ok, prompt, note} <- screen_brief(prompt),
         :ok <- authorize_brief(caller, target) do
      title = blank(opts[:title])
      words = blank(opts[:name]) || title || Path.basename(target.repo)

      target
      |> Map.merge(%{
        ref: nil,
        slug: slug(words),
        title: title || brief_title(prompt),
        auto_title: is_nil(title),
        prompt: prompt,
        notify: opts[:notify] == true,
        start_id: opts[:start_id],
        from: opts[:from],
        place: opts[:place],
        work: opts[:work]
      })
      |> then(&claim(caller, &1, run))
      |> screened(note)
    end
  end

  defp authorize_brief(%{actor: {:agent, _, sid, _}}, target) do
    session = Repo.get!(Session, sid)
    source = Ontic.Messages.personal_project(session)
    destination = target.project && target.project.id
    sender_domain = if source != nil, do: :personal, else: Ontic.Messages.session_domain(session)

    cond do
      source != nil and source == destination ->
        :ok

      sender_domain == target.domain ->
        :ok

      true ->
        name = if target.project, do: target.project.name, else: Path.basename(target.repo)
        what = "#{name} is #{target.domain}"
        Domains.Crossing.check(session, target.domain, what, sender_domain)
    end
  end

  defp authorize_brief(_caller, _target), do: :ok

  @doc """
  Starts `ticket_ref`'s worker again the way it first ran: a ticket's
  through `start/3`, a brief's on its repo, project and brief file
  (ontic.workers.prompt_workers), with the call's harness, model or profile
  in place of its own and at the effort its start named (ontic.workers.effort). /workers' Retry on a turn that ended early calls it.

  `:stuck`, which every Retry button passes, is the id of the session the
  button was drawn for, or `true` when the page does not know it. The worker
  must then still be stuck on that session, or have failed to start: one that
  was dismissed, merged, or runs or waits again answers an error and nothing
  starts. It is read again under the workers lock, which a dismiss takes too.
  """
  @spec retry(caller(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def retry(caller, ticket_ref, opts \\ []) do
    with :ok <- not_quiet() do
      if refused = moved_on(ticket_ref, opts[:stuck]),
        do: {:error, refused},
        else: run_again(caller, ticket_ref, opts)
    end
  end

  # Why a Retry drawn for `stuck` has nothing left to retry, or nil.
  defp moved_on(_ref, nil), do: nil

  defp moved_on(ref, stuck) do
    worker = get(ref)

    session =
      Repo.one(
        from s in Session,
          where: s.kind == :worker and s.ticket_ref == ^ref,
          order_by: [desc: s.inserted_at],
          limit: 1
      )

    drawn_for? = stuck == true or (session != nil and session.id == stuck)
    failed? = match?(%Worker{status: :failed, stopped_at: nil}, worker)

    unless active(ref) == nil and drawn_for? and
             (failed? or Presence.of_worker(session, worker) == :stuck),
           do: "#{ref} is not stuck any more, so nothing ran again."
  end

  defp run_again(caller, ticket_ref, opts) do
    worker = get(ticket_ref)
    opts = Keyword.put(opts, :own_effort, worker && worker.effort)

    case worker do
      %Worker{mode: :prompt} ->
        project = worker.project_id && Repo.get(Project, worker.project_id)

        with {:ok, run} <- run_on(opts),
             run = for_domain(run, brief_domain(project, worker.domain)),
             :ok <- domain(caller, project || worker.domain, run),
             {:ok, run} <- with_effort(run, opts) do
          claim(
            caller,
            %{
              ref: ticket_ref,
              title: worker.title,
              project: project,
              board: nil,
              repo: worker.repo,
              domain: worker.domain,
              mode: :prompt,
              prompt: nil,
              notify: opts[:notify] == true,
              from: worker.from_branch,
              again: true,
              stuck: opts[:stuck]
            },
            run
          )
        end

      %Worker{} ->
        opts = Keyword.merge(opts, board: worker.board, again: true, from: worker.from_branch)

        if Bw.TicketKey.current?(worker) do
          start(caller, worker.ticket_id || worker.ticket_ref, opts)
        else
          {:error, "The configured board no longer matches this ticket."}
        end

      nil ->
        start(caller, ticket_ref, opts)
    end
  end

  defp brief_domain(%Project{domain: domain}, _domain), do: domain
  defp brief_domain(nil, domain), do: domain

  @doc """
  Where a brief runs (ontic.workers.prompt_workers): `{:ok, target}` with
  the repo's checkout path, the project that owns it (or nil) and its
  domain, or `{:error, message}`. A repo comes from the listed repos
  (`Ontic.Repos.Catalog`) and a project by its slug, each as the caller
  may see it, so a work session finds no personal repo or project. Before
  the first scan after a boot, it waits for one (`Catalog.ensure_loaded/1`).
  """
  @spec brief_target(caller(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def brief_target(caller, opts) do
    with {:missing, why} <- find_brief(caller, opts), do: {:error, why}
  end

  @doc "As `brief_target/2`, with `{:missing, message}` for a repo or project this machine does not have."
  @spec find_brief(caller(), keyword()) :: {:ok, map()} | {:missing | :error, String.t()}
  def find_brief(caller, opts) do
    named = blank(opts[:project]) || blank(opts[:repo]) || "This"
    in_reach(caller, "#{named} is personal", &brief_target(caller, opts, &1))
  end

  defp brief_target(caller, opts, scope) do
    {slug, repo} = {blank(opts[:project]), blank(opts[:repo])}
    fallback = if slug == nil and repo == nil, do: caller.project

    with {:ok, project} <- brief_project(slug, scope, fallback),
         :ok <- visible_target(scope, project),
         {:ok, path, entry} <- brief_repo(repo, project, scope) do
      project = project || Tickets.board_project(path)
      domain = (project && project.domain) || (entry && entry.domain)

      if (scope == {:agent, :work} and domain != :work) or visible_target(scope, project) != :ok do
        {:error, Domains.rule()}
      else
        {:ok, %{project: project, board: nil, repo: path, domain: domain, mode: :prompt}}
      end
    end
  end

  defp brief_project(nil, _scope, fallback), do: {:ok, fallback}

  defp brief_project(slug, scope, _fallback) do
    case Projects.get_by_slug(slug, as: scope) do
      nil -> {:missing, "Ontic has no project #{slug}."}
      project -> {:ok, project}
    end
  end

  defp brief_repo(nil, nil, _scope), do: {:error, "Name a repo or a project for the brief."}

  defp brief_repo(nil, %Project{} = project, scope) do
    entry = project.repo_key && listed_repo(project.repo_key, scope)

    cond do
      entry -> {:ok, entry.path, entry}
      checkout?(project.workdir) -> {:ok, Path.expand(project.workdir), nil}
      true -> {:missing, "#{project.name} has no repo. Name a repo for the brief."}
    end
  end

  # A repo named beside a project must be that project's own, so the domain
  # rule asks about the project that owns the checkout.
  defp brief_repo(repo, %Project{} = project, scope) do
    with {:ok, path, entry} <- brief_repo(repo, nil, scope) do
      if own_repo?(project, entry),
        do: {:ok, path, entry},
        else: {:error, "#{repo} is not #{project.name}'s repo. Name the repo or the project."}
    end
  end

  defp brief_repo(repo, nil, scope) do
    case listed_repo(repo, scope) do
      nil -> {:missing, "Ontic found no repo #{repo}. Name one from your repo list."}
      entry -> {:ok, entry.path, entry}
    end
  end

  defp own_repo?(project, entry) do
    (project.repo_key != nil and project.repo_key == entry.repo_key) or
      (is_binary(project.workdir) and Path.expand(project.workdir) == entry.path)
  end

  # A listed repo by key or by checkout path, as `scope` may see it. Right
  # after a boot the catalog may not have scanned yet.
  defp listed_repo(repo, scope) do
    find = fn -> Catalog.by_key(repo) || Catalog.by_path(repo) end

    entry =
      find.() ||
        case Catalog.ensure_loaded() do
          :ok -> find.()
          {:error, :timeout} -> nil
        end

    case scope do
      {:agent, :work, id} ->
        if entry && (entry.domain == :work or own_repo?(Repo.get!(Project, id), entry)), do: entry

      {:agent, :work} ->
        if entry && entry.domain == :work, do: entry

      _ ->
        entry
    end
  end

  defp checkout?(path) when is_binary(path), do: File.exists?(Path.join(path, ".git"))
  defp checkout?(_path), do: false

  defp brief_text(prompt) when is_binary(prompt) do
    case String.trim(prompt) do
      "" -> {:error, "The brief is empty."}
      text -> {:ok, text}
    end
  end

  defp brief_text(_prompt), do: {:error, "The brief is empty."}

  # The brief is screened before it touches disk, whoever starts the worker.
  defp screen_brief(prompt) do
    case Secrets.screen(prompt) do
      :clean ->
        {:ok, prompt, nil}

      {:found, findings} ->
        {:ok, Secrets.redact(prompt, findings), :redacted}

      {:error, reason} ->
        Logger.warning("worker brief not screened: #{inspect(reason)}")
        {:error, "Ontic could not check the brief for secrets, so nothing started. Try again."}
    end
  end

  defp screened({:ok, answer}, :redacted),
    do:
      {:ok,
       Map.update(
         answer,
         :message,
         "",
         &(&1 <> " The brief held a secret, so the worker reads [redacted] in its place.")
       )}

  defp screened(result, _note), do: result

  # The first words that fit in 20 characters, so the ref stays short on a
  # card, a branch and a thread's URL.
  defp slug(words) do
    words
    |> String.downcase()
    |> String.split(~r/[^a-z0-9]+/, trim: true)
    |> fit(@slug_max, "-")
    |> case do
      "" -> "brief"
      slug -> slug
    end
  end

  # With no title, a brief's worker is named by the opening words of its
  # brief's first line, already screened, so its card never leads with a ref.
  defp brief_title(prompt) do
    words =
      prompt
      |> String.split("\n", parts: 2)
      |> hd()
      |> String.replace(~r/[*#`]/, "")
      |> String.split()

    words = if words == [], do: ["Ad-hoc", "worker"], else: words
    title = fit(words, @title_max, " ")
    if title == Enum.join(words, " "), do: title, else: title <> "…"
  end

  defp fit([], _max, _joiner), do: ""

  defp fit([first | rest], max, joiner) do
    Enum.reduce_while(rest, String.slice(first, 0, max), fn word, acc ->
      next = acc <> joiner <> word
      if String.length(next) <= max, do: {:cont, next}, else: {:halt, acc}
    end)
  end

  # A fresh ref no worker row or session has held, so an ended brief's row
  # and its session's conversation stay its own. Callers hold the lock.
  defp adhoc_ref(slug) do
    ref = "adhoc-#{slug}-#{Base.encode16(:crypto.strong_rand_bytes(2), case: :lower)}"

    taken? =
      Repo.exists?(from w in Worker, where: w.ticket_ref == ^ref) or
        Repo.exists?(from s in Session, where: s.ticket_ref == ^ref)

    if taken?, do: adhoc_ref(slug), else: ref
  end

  # Under the workers lock: the brief's ref (new, or the worker's on a
  # retry), its file, then a queue row or a slot. An agent's title is
  # screened with the change. A worker that takes a slot gets its worktree
  # and session after the lock, as one taken from the queue does.
  defp claim(caller, target, run) do
    texts =
      if target.prompt && target.title,
        do: [texts: %{title: {Worker, :title, target.title}}],
        else: []

    reason = "Started a worker on a brief in #{Path.basename(target.repo)}"

    result =
      locked(
        caller.actor,
        reason,
        fn change ->
          ref = target.ref || adhoc_ref(target.slug)
          target = %{target | ref: ref, title: Map.get(change.texts, :title, target.title)}

          case moved_on(ref, target[:stuck]) || started_by_id(target[:start_id]) || active(ref) do
            refused when is_binary(refused) ->
              {:error, refused}

            %Worker{} = worker ->
              {:error, {:existing, worker}}

            nil ->
              queue? = queue_required?()

              with nil <- Admission.busy(target, queue?),
                   :ok <- put_brief(ref, target.prompt) do
                if queue?,
                  do: enqueue!(target, run, caller),
                  else: {:go, upsert!(target, run, caller, %{status: :starting})}
              else
                busy when is_binary(busy) -> {:error, {:busy, busy}}
                error -> error
              end
          end
        end,
        texts
      )

    with true <- target[:auto_title], {_, %Worker{} = worker} <- result do
      Ontic.House.queue_title(worker.id, worker.domain, worker.title, target.prompt)
    end

    case result do
      {:error, {:existing, worker}} -> existing_answer(caller, worker, target[:start_id])
      {:error, {:busy, why}} -> {:ok, %{admission: "busy", message: why}}
      {:error, message} -> {:error, message}
      {:queued, worker} -> queued(worker)
      {:go, worker} -> begin(worker, caller, target[:place])
    end
  end

  defp start_taken_bounded(worker, caller, kickoff_ctx, wait_ms \\ sync_start_wait_ms()) do
    if wait_ms == :infinity or
         (wait_ms > 0 and Worktrees.registered(worker.repo, worker.ticket_ref) != nil) do
      start_taken(worker, true, kickoff_ctx)
    else
      parent = self()
      tag = make_ref()
      test_callers = Ontic.Env.test_callers()

      worker_fun = fn ->
        Ontic.Env.adopt_callers(test_callers)
        parent_mon = Process.monitor(parent)

        res =
          try do
            start_taken(worker, true, kickoff_ctx)
          rescue
            error ->
              Logger.warning(
                "worker provisioning for #{worker.ticket_ref} crashed: #{Exception.message(error)}"
              )

              msg =
                "Ontic could not make the worktree. " <>
                  Ontic.Reason.words(error, "Making a worktree")

              record_start_failure(worker, msg, nil, true)
          end

        send(parent, {:worker_start_result, tag, self(), res})

        receive do
          {:worker_start_ack, ^tag, :sync} ->
            Process.demonitor(parent_mon, [:flush])
            :ok

          {:worker_start_ack, ^tag, :async} ->
            Process.demonitor(parent_mon, [:flush])

            case res do
              {:ok, %{session_id: sid}} ->
                notify_async(worker.ticket_ref, {:started, sid})

              {:error, message} ->
                fresh = get(worker.ticket_ref) || worker
                notify_async(worker.ticket_ref, {:failed, message, failed_stamp(fresh)})

              _ ->
                :ok
            end

          {:DOWN, ^parent_mon, :process, ^parent, _reason} ->
            :ok
        end
      end

      {:ok, worker_pid} = start_worker_task(worker_fun)
      worker_mon = Process.monitor(worker_pid)

      receive do
        {:worker_start_result, ^tag, ^worker_pid, res} ->
          send(worker_pid, {:worker_start_ack, tag, :sync})
          Process.demonitor(worker_mon, [:flush])
          res

        {:DOWN, ^worker_mon, :process, ^worker_pid, reason} ->
          reclaim_stranded_start(worker.ticket_ref, reason)

          {:error,
           "The worker's setup stopped. " <> Ontic.Reason.words(reason, "A worker's setup")}
      after
        wait_ms ->
          Process.demonitor(worker_mon, [:flush])

          # A swarm shows its members' starts on its board.
          if caller.session_id != nil and not worker.notify_starter and
               is_nil(worker.pm_instruction_id) and not Ontic.Swarms.member?(worker) do
            _ =
              write!(
                @system,
                "Enable async start notice for #{worker.ticket_ref}",
                worker,
                fn _ ->
                  %{notify_starter: true}
                end
              )
          end

          send(worker_pid, {:worker_start_ack, tag, :async})

          {:ok,
           %{
             ticket: worker.ticket_ref,
             status: "starting",
             worktree_provisioning: true,
             message:
               "Setting up the worktree for #{worker.ticket_ref} in the background. Ontic will notify you when it starts or fails."
           }}
      end
    end
  end

  @doc "Apply a House title only while this brief still has its original fallback."
  def name_brief(worker, title) do
    query =
      from w in Worker,
        where: w.id == ^worker.id and w.mode == :prompt and w.title == ^worker.title,
        select: w.session_id

    Ledger.transact({:system, :house}, "Named a worker on a brief", fn _ ->
      case Repo.update_all(query, set: [title: title]) do
        {1, [nil]} ->
          {:ok, nil}

        {1, [id]} ->
          session =
            from s in Session,
              where: s.id == ^id and (is_nil(s.title) or s.title == ^worker.title),
              select: s

          case Repo.update_all(session, set: [title: title]) do
            {1, [row]} -> {:ok, row}
            _ -> {:error, :renamed}
          end

        _ ->
          {:error, :renamed}
      end
    end)
    |> case do
      {:ok, {_, session}} ->
        if session, do: Presence.announce(session)
        {:ok, session}

      {:error, :renamed} ->
        {:ok, nil}

      {:error, _} ->
        {:error, "The worker title did not save."}
    end
  end

  # The brief's file, 0600 in a 0700 folder, written only after its mode is
  # set. A retry keeps the file it has.
  defp put_brief(_ref, nil), do: :ok

  defp put_brief(ref, text) do
    path = Paths.worker_brief(ref)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.chmod(Path.dirname(path), 0o700),
         :ok <- File.write(path, ""),
         :ok <- File.chmod(path, 0o600),
         :ok <- File.write(path, text) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("worker brief not written: #{inspect(reason)}")
        {:error, "Ontic could not save the brief, so nothing started. Try again."}
    end
  end

  defp read_brief(ref) do
    case File.read(Paths.worker_brief(ref)) do
      {:ok, text} -> {:ok, text}
      {:error, _reason} -> :none
    end
  end

  defp drop_brief(ref) do
    _ = File.rm(Paths.worker_brief(ref))
    :ok
  end

  @doc "Whether `ticket_ref`'s brief still waits in its file."
  @spec brief?(String.t()) :: boolean()
  def brief?(ticket_ref), do: File.regular?(Paths.worker_brief(ticket_ref))

  ## Completion notices

  @type notice_event ::
          {:started, String.t()}
          | {:idle, String.t()}
          | {:idle, String.t(), pos_integer()}
          | {:waiting, String.t(), pos_integer()}
          | {:ended, String.t(), atom() | nil}
          | {:failed, String.t()}
          | {:failed, String.t(), String.t()}

  @doc """
  Tells the starter when a turn leaves the worker idle, the session ends
  or a queued launch fails (ontic.workers.notify_starter). A rescan can
  recover the last idle turn without seeing the original event.
  """
  @spec notify_starter(String.t(), notice_event()) :: :ok | :skipped | {:error, term()}
  def notify_starter(ticket_ref, event) do
    case get(ticket_ref) do
      %Worker{notify_starter: true, started_by_session_id: starter} = worker
      when is_binary(starter) ->
        if self_stopped?(worker, event), do: :skipped, else: send_notice(worker, event)

      _other ->
        :skipped
    end
  end

  defp self_stopped?(_worker, {:started, _id}), do: false
  defp self_stopped?(_worker, {:failed, _message}), do: false
  defp self_stopped?(_worker, {:failed, _message, _stamp}), do: false

  defp self_stopped?(%Worker{stopped_at: %DateTime{}} = w, _event),
    do: w.stopped_by_agent_id != nil and w.stopped_by_agent_id == w.started_by_agent_id

  defp self_stopped?(_worker, _event), do: false

  defp send_notice(worker, {:idle, id}) do
    case Runtime.info(id) do
      %{idle_worker_turn: seq} when is_integer(seq) ->
        send_notice(worker, {:idle, id, seq})

      {:error, :not_live} ->
        # Recovery leaves idle rows without a session process.
        with %Session{status: :idle} <- Repo.get(Session, id),
             %{seq: seq, ended_at: %DateTime{}} <- Records.last_turn(id),
             nil <- Records.open_turn(id),
             [] <- Inbox.waiting(id) do
          send_notice(worker, {:idle, id, seq})
        else
          _ -> :skipped
        end

      _ ->
        :skipped
    end
  end

  defp send_notice(worker, {:idle, id, seq} = event) do
    open = still_open(worker, id)

    cond do
      stale_idle_notice?(worker, id, seq) ->
        :skipped

      # It only asked others so far. `notify_waiting/0` looks again.
      open != [] ->
        :skipped

      pending_blocking_hold?(id) ->
        :skipped

      true ->
        holds = pending_non_blocking_holds(id)
        deliver_notice(worker, if(holds == [], do: event, else: {:idle_held, id, seq, holds}))
    end
  end

  # Its last turn ended long ago and something still holds it.
  defp send_notice(worker, {:waiting, id, seq}) do
    with %Session{status: :idle} <- Repo.get(Session, id),
         %{seq: ^seq} <- Records.last_turn(id),
         nil <- Records.open_turn(id),
         [] <- Inbox.waiting(id),
         false <- pending_blocking_hold?(id),
         [_ | _] = open <- still_open(worker, id) do
      deliver_notice(worker, {:idle_open, id, seq, open})
    else
      _ -> :skipped
    end
  end

  defp send_notice(worker, event), do: deliver_notice(worker, event)

  @doc """
  Whether an idle worker has more to do: something it started is still open
  (`Ontic.Helpers.Open`), or a message waits for it.
  """
  @spec still_working?(Worker.t() | String.t()) :: boolean()
  def still_working?(%Worker{session_id: id} = worker) when is_binary(id),
    do: Inbox.waiting(id) != [] or still_open(worker, id) != []

  def still_working?(ref) when is_binary(ref), do: ref |> get() |> still_working?()
  def still_working?(_worker), do: false

  @doc """
  The tickets of those of `workers` that are `still_working?/1`. It asks for all of them at
  once and halves the list only where something is open, so idle workers cost one look.
  """
  @spec still_working([Worker.t()]) :: MapSet.t(String.t())
  def still_working(workers) do
    workers |> Enum.filter(&is_binary(&1.session_id)) |> working() |> MapSet.new(& &1.ticket_ref)
  end

  defp working([]), do: []
  defp working([worker]), do: if(still_working?(worker), do: [worker], else: [])

  defp working(workers) do
    ids = Enum.map(workers, & &1.session_id)
    line = Enum.uniq(ids ++ Enum.flat_map(workers, & &1.session_ids))

    if Inbox.waiting?(ids) or Ontic.Helpers.Open.list(line) != [] do
      {left, right} = Enum.split(workers, div(length(workers), 2))
      working(left) ++ working(right)
    else
      []
    end
  end

  defp still_open(worker, id), do: Ontic.Helpers.Open.list(Enum.uniq([id | worker.session_ids]))

  # Drop stale idle notices when the worker has already stopped, been replaced,
  # started a newer turn, or has queued messages waiting to run (F8c).
  defp stale_idle_notice?(worker, id, seq) do
    cond do
      worker.stopped_at != nil or worker.status != :started ->
        true

      is_binary(worker.session_id) and worker.session_id != id ->
        true

      true ->
        case Repo.get(Session, id) do
          %Session{status: :idle} ->
            live_stale? =
              case Runtime.info(id) do
                %{turn: nil, idle_worker_turn: ^seq} -> false
                {:error, :not_live} -> false
                _ -> true
              end

            turn_stale? =
              case Records.last_turn(id) do
                %{seq: last_seq} when last_seq > seq -> true
                _ -> false
              end

            live_stale? or turn_stale? or Records.open_turn(id) != nil or Inbox.waiting(id) != []

          _ended_or_busy ->
            true
        end
    end
  end

  @doc """
  Looks again at each idle worker whose last turn its starter has not heard
  of, such as one that waits for an agent it started.
  """
  @spec notify_waiting() :: :ok
  def notify_waiting do
    since = DateTime.add(DateTime.utc_now(), -1, :day)

    Repo.all(
      from w in Worker,
        join: s in Session,
        on: s.id == w.session_id,
        join: t in Turn,
        on: t.session_id == s.id and t.ended_at > ^since,
        where: w.notify_starter and s.status == :idle and is_nil(w.stopped_at),
        group_by: [w.ticket_ref, s.id],
        select: {w.ticket_ref, s.id, max(t.seq), max(t.ended_at)}
    )
    |> Enum.reject(fn {_ref, id, seq, _at} ->
      Repo.exists?(from r in Inbox.Row, where: r.message_id == ^idle_id(id, seq))
    end)
    |> Enum.each(fn {ref, id, seq, at} ->
      late? = Ontic.Helpers.Open.late_since?(at)

      unless late? and notify_starter(ref, {:waiting, id, seq}) == :ok,
        do: notify_async(ref, {:idle, id})
    end)

    :ok
  end

  defp pending_blocking_hold?(session_id) do
    Repo.exists?(
      from h in Hold,
        where: h.session_id == ^session_id and h.status == :pending and h.kind in [:ask, :tool]
    )
  end

  defp pending_non_blocking_holds(session_id) do
    Repo.all(
      from h in Hold,
        where:
          h.session_id == ^session_id and h.status == :pending and
            h.kind not in [:ask, :tool],
        order_by: [asc: h.inserted_at],
        select: h.ref
    )
  end

  defp deliver_notice(worker, event) do
    case asker(worker.started_by_session_id) do
      nil ->
        {:error, :gone}

      starter ->
        target = resolve_notice_target(worker, starter)
        {text, id, sender} = notice(worker, event, target)
        from = %{session_id: sender, via: "workers.notify"}
        # Inbox uniqueness is per recipient session. Check before waking a
        # resumed starter too, since that would select a different recipient.
        if Repo.exists?(
             from r in Inbox.Row,
               where:
                 r.sender_session_id == ^sender and r.message_id == ^id and
                   r.via == "workers.notify"
           ) do
          :ok
        else
          case target do
            {:session, sid} ->
              Ontic.Watches.Deliver.to_session(sid, text, from, id)

            logical ->
              Ontic.Watches.Deliver.to_target(logical, text, from, id)
          end
        end
    end
  end

  @doc """
  The session that hears of `worker` as its starter does, or nil when no agent here started it.
  """
  @spec starter_session(Worker.t() | nil) :: String.t() | nil
  def starter_session(%Worker{started_by_session_id: "" <> id} = worker) do
    with %Session{} = starter <- asker(id) do
      case resolve_notice_target(worker, starter) do
        {:session, id} -> id
        target -> (Ontic.Watches.Deliver.newest(target) || starter).id
      end
    end
  end

  def starter_session(_worker), do: nil

  # The session that started the worker. When that is a helper that ended, the
  # agent that asked it hears the notice.
  defp asker(id) do
    case Repo.get(Session, id) do
      %Session{kind: :helper, status: :ended, parent_session_id: above} when is_binary(above) ->
        asker(above)

      session ->
        session
    end
  end

  # Route to the logical starter target, and if the spawning thread was retired
  # or superseded after a PM handoff (F8b), route to the active takeover session
  # or the project's lead PM instead of waking a dead retired thread.
  defp resolve_notice_target(worker, starter) do
    retired? = retired_starter?(starter)
    ended_no_live? = starter.status == :ended and not target_live?(starter)
    takeover = if retired? or ended_no_live?, do: takeover_target(worker, starter), else: nil
    lead = if retired? and is_nil(takeover), do: project_lead_target(worker.project_id), else: nil

    cond do
      takeover != nil ->
        takeover

      lead != nil ->
        lead

      true ->
        case Ontic.Watches.target(starter) do
          {:ok, logical} -> logical
          {:error, _task_session} -> {:session, starter.id}
        end
    end
  end

  defp retired_starter?(%Session{kind: :chat, thread_id: tid, status: status})
       when is_binary(tid) do
    case Threads.get(tid) do
      nil -> true
      %Thread{archived_at: %DateTime{}} -> true
      %Thread{settled_at: %DateTime{}} when status == :ended -> true
      _active -> false
    end
  end

  defp retired_starter?(_starter), do: false

  defp target_live?(%Session{kind: :chat, thread_id: tid}) when is_binary(tid),
    do: Runtime.lookup({:thread, tid}) != nil

  defp target_live?(%Session{kind: :chat, agent_id: aid}),
    do: Runtime.lookup({:chat, aid}) != nil

  defp target_live?(%Session{id: id}), do: Runtime.whereis(id) != nil

  defp takeover_target(%Worker{session_id: wsid, project_id: project_id}, starter)
       when is_binary(wsid) do
    # Most recent live chat session in the same project (or lead PM) that
    # actively messaged this worker from a different logical target.
    senders =
      Repo.all(
        from r in Inbox.Row,
          join: s in Session,
          on: s.id == r.sender_session_id,
          where:
            r.session_id == ^wsid and r.by == :peer and
              r.via in ["workers.message", "messages.send"] and
              s.kind == :chat and s.status != :ended and s.id != ^starter.id,
          order_by: [desc: r.inserted_at],
          limit: 5,
          select: s
      )

    lead_id =
      project_id &&
        Repo.one(from p in Project, where: p.id == ^project_id, select: p.lead_agent_id)

    Enum.find_value(senders, fn candidate ->
      same_scope? =
        (is_binary(project_id) and candidate.project_id == project_id) or
          (is_binary(lead_id) and candidate.agent_id == lead_id)

      if same_scope? and not same_logical_target?(starter, candidate) and
           not retired_starter?(candidate) do
        case Ontic.Watches.target(candidate) do
          {:ok, logical} -> logical
          _ -> nil
        end
      end
    end)
  end

  defp takeover_target(_worker, _starter), do: nil

  defp same_logical_target?(%Session{thread_id: tid}, %Session{thread_id: tid})
       when is_binary(tid),
       do: true

  defp same_logical_target?(
         %Session{thread_id: nil, agent_id: aid},
         %Session{thread_id: nil, agent_id: aid}
       ),
       do: true

  defp same_logical_target?(_, _), do: false

  defp project_lead_target(nil), do: nil

  defp project_lead_target(project_id) do
    case Repo.one(from p in Project, where: p.id == ^project_id, select: p.lead_agent_id) do
      nil ->
        nil

      lead_id ->
        cond do
          Runtime.lookup({:chat, lead_id}) != nil ->
            {:agent, lead_id}

          live_thread_id = active_lead_thread(project_id, lead_id) ->
            {:thread, live_thread_id}

          true ->
            {:agent, lead_id}
        end
    end
  end

  defp active_lead_thread(project_id, lead_id) do
    Repo.one(
      from s in Session,
        join: t in Thread,
        on: t.id == s.thread_id,
        where:
          s.kind == :chat and s.status != :ended and s.agent_id == ^lead_id and
            t.project_id == ^project_id and is_nil(t.archived_at) and is_nil(t.settled_at),
        order_by: [desc: s.inserted_at],
        limit: 1,
        select: t.id
    )
  end

  # copy: agent
  defp notice(worker, {:started, id}, target) do
    {"Worker notice: #{subject(worker.ticket_ref)} finished setting up its worktree and started (session #{id}). " <>
       setup_problem(worker) <> others(worker, target),
     "worker-#{worker.ticket_ref}-#{id}-started", id}
  end

  # copy: agent
  defp notice(worker, {:idle, id, seq}, target) do
    {"Worker notice: #{subject(worker.ticket_ref)} #{turn_over(worker, id, "is idle")}. " <>
       work_words(worker) <> others(worker, target), idle_id(id, seq), id}
  end

  # copy: agent
  defp notice(worker, {:idle_held, id, seq, refs}, target) do
    label = if length(refs) == 1, do: "pending hold", else: "pending holds"

    now =
      "is idle, with #{length(refs)} #{label} (#{Enum.join(refs, ", ")}) waiting on #{Ontic.Identity.display_name()}"

    {"Worker notice: #{subject(worker.ticket_ref)} #{turn_over(worker, id, now)}. " <>
       work_words(worker) <> others(worker, target), idle_id(id, seq), id}
  end

  # copy: agent
  defp notice(worker, {:idle_open, id, seq, open}, target) do
    now = "waits. Still open: #{Enum.join(open, ", ")}"

    {"Worker notice: #{subject(worker.ticket_ref)} #{turn_over(worker, id, now)}. " <>
       work_words(worker) <> others(worker, target), idle_id(id, seq), id}
  end

  # copy: agent
  defp notice(worker, {:ended, id, reason}, target) when reason in @crashes do
    {"Worker notice: #{subject(worker.ticket_ref)} crashed. #{last_words(id)}" <>
       work_words(worker) <> others(worker, target), end_id(worker, id, reason), id}
  end

  # copy: agent
  defp notice(worker, {:ended, id, reason}, target) do
    {"Worker notice: #{subject(worker.ticket_ref)} ended#{ended_why(reason)}. " <>
       work_words(worker) <> others(worker, target), end_id(worker, id, reason), id}
  end

  # copy: agent
  defp notice(worker, {:failed, message}, target) do
    notice(worker, {:failed, message, failed_stamp(worker)}, target)
  end

  # copy: agent
  defp notice(worker, {:failed, message, stamp}, target) do
    {"Worker notice: #{subject(worker.ticket_ref)} did not start. #{message} " <>
       others(worker, target),
     "worker-#{worker.ticket_ref}-failed-#{length(worker.session_ids)}-#{stamp}",
     worker.session_id || worker.started_by_session_id}
  end

  defp failed_stamp(%Worker{updated_at: %DateTime{} = at}),
    do: Integer.to_string(DateTime.to_unix(at, :microsecond))

  defp failed_stamp(_worker), do: Integer.to_string(System.os_time(:microsecond))

  defp idle_id(id, seq), do: "worker-#{id}-idle-#{seq}"

  # copy: agent
  defp turn_over(worker, id, now) do
    case unanswered([id])[id] do
      "hung" ->
        action =
          case Server.last_actions([worker.ticket_ref])[worker.ticket_ref] do
            nil -> ""
            {verb, object} -> " Last action: #{String.slice("#{verb} #{object}", 0, 200)}."
          end

        "stopped answering, so Ontic stopped its turn.#{action} It #{now}"

      "no_text" ->
        "ended its turn without an answer, and Ontic does not know why. It #{now}"

      nil ->
        "finished its turn and #{now}"
    end
  end

  # The sessions whose last turn gave no answer, each with its stop reason:
  # "hung" when Ontic stopped it because the program sent nothing for too
  # long, "no_text" when the program ended it with no text and no call.
  defp unanswered([]), do: %{}

  defp unanswered(ids) do
    Repo.all(
      from t in Turn,
        as: :turn,
        where: t.session_id in ^ids and t.stop_reason in ["hung", "no_text"],
        where:
          not exists(
            from later in Turn,
              where: later.session_id == parent_as(:turn).session_id,
              where: later.seq > parent_as(:turn).seq
          ),
        select: {t.session_id, t.stop_reason}
    )
    |> Map.new()
  end

  # Share the last turn's delivery key even if the timeout races the notice.
  defp end_id(worker, id, reason) do
    case reason == :idle && Records.last_turn(id) do
      %{seq: seq, ended_at: %DateTime{}} -> idle_id(id, seq)
      _ -> "worker-#{worker.ticket_ref}-#{id}-ended"
    end
  end

  defp last_words(id) do
    case last_error(Repo.get(Session, id)) do
      nil -> ""
      line -> "Its last error: #{line} "
    end
  end

  @doc "The last line a crashed session wrote to stderr, or nil when it did not crash or wrote none."
  @spec last_error(Session.t() | nil) :: String.t() | nil
  def last_error(%Session{end_reason: reason, stderr_tail: "" <> tail}) when reason in @crashes do
    case tail |> String.split("\n", trim: true) |> List.last() do
      nil -> nil
      line -> line |> String.trim() |> String.slice(0, 200)
    end
  end

  def last_error(_session), do: nil

  @doc "Which of the sessions `ids` crashed, each with its last error (`last_error/1`)."
  @spec crashes([String.t()]) :: %{String.t() => String.t() | nil}
  def crashes([]), do: %{}

  def crashes(ids) do
    Repo.all(
      from s in Session,
        where: s.id in ^ids and s.status == :ended and s.end_reason in ^@crashes,
        select: struct(s, [:id, :end_reason, :stderr_tail])
    )
    |> Map.new(&{&1.id, last_error(&1)})
  end

  defp ended_why(nil), do: ""
  defp ended_why(:finished), do: ", its work finished"

  defp ended_why(:ended_by_owner),
    do: " because it was stopped"

  defp ended_why(reason), do: " (#{reason |> Atom.to_string() |> String.replace("_", " ")})"

  # What another worker can take over, and what it cannot see (ontic.workers.pushed_work).
  # copy: agent
  defp work_words(%Worker{worktree: path}) do
    case Worktrees.Status.work_in(path) do
      %{commit: commit, files: files} = work ->
        on = if work.branch, do: "on branch #{work.branch}", else: "on no branch"
        pushed = if work.pushed, do: "pushed", else: "not pushed"

        "Its work is #{on} at commit #{String.slice(commit, 0, 10)}, #{pushed}#{uncommitted(length(files))}. "

      :unknown ->
        ""
    end
  end

  defp uncommitted(0), do: ""
  defp uncommitted(1), do: ", with 1 file not committed"
  defp uncommitted(n), do: ", with #{n} files not committed"

  # copy: agent
  defp others(%Worker{ticket_ref: ref, started_by_session_id: starter}, target) do
    {idle, active} =
      target
      |> logical_starter_session_ids(starter)
      |> Team.of(ref, ["idle"])
      |> Enum.split_with(&(&1.idle? and not still_working?(&1.name)))

    who_works(active) <> who_is_idle(idle)
  end

  defp who_works([]), do: "No other worker you started is still working."

  defp who_works(mates) do
    names = Enum.map_join(mates, ", ", &if(&1.queued?, do: "#{&1.name} (queued)", else: &1.name))
    "Still working from you: #{names}."
  end

  defp who_is_idle([]), do: ""
  defp who_is_idle(mates), do: " Idle: #{Enum.map_join(mates, ", ", & &1.name)}."

  defp logical_starter_session_ids(target, starter) do
    target_ids =
      case target do
        {:thread, tid} ->
          Repo.all(from s in Session, where: s.thread_id == ^tid, select: s.id)

        {:agent, aid} ->
          Repo.all(
            from s in Session,
              where: s.kind == :chat and s.agent_id == ^aid and is_nil(s.thread_id),
              select: s.id
          )

        {:worker, ref} ->
          Repo.all(
            from s in Session, where: s.kind == :worker and s.ticket_ref == ^ref, select: s.id
          )

        {:session, sid} ->
          [sid]
      end

    Enum.uniq([starter | target_ids]) |> Enum.reject(&is_nil/1)
  end

  # Never in the caller's process: a delivery may wake or resume a session.
  # Uses durable Oban delivery when Oban is active, with immediate supervised
  # task delivery (and Oban fallback on transient error) in manual test mode.
  @doc false
  def notify_async(ref, {:started, _id} = event) do
    run_notify_task(ref, event, false)
    :ok
  end

  def notify_async(ref, event) do
    case notify_mode() do
      :oban ->
        case Ontic.Jobs.WorkerNotify.enqueue(ref, event) do
          {:ok, _job} ->
            :ok

          {:error, reason} ->
            Logger.warning("could not enqueue worker notice for #{ref}: #{inspect(reason)}")
            run_notify_task(ref, event, true)
        end

      :task ->
        run_notify_task(ref, event, true)
    end

    :ok
  end

  defp notify_mode do
    case Keyword.get(config(), :notify_mode) do
      mode when mode in [:oban, :task] -> mode
      _ -> if oban_live?(), do: :oban, else: :task
    end
  end

  defp oban_live? do
    case Oban.config() do
      %{testing: :disabled} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp run_notify_task(ref, event, oban_fallback?) do
    fun = fn ->
      case notify_starter(ref, event) do
        {:error, reason} ->
          if oban_fallback? do
            _ = Ontic.Jobs.WorkerNotify.enqueue(ref, event)
          else
            Logger.warning("could not deliver worker notice for #{ref}: #{inspect(reason)}")
          end

          :ok

        _ ->
          :ok
      end
    end

    if Process.whereis(Ontic.Workers.Tasks),
      do: Task.Supervisor.start_child(Ontic.Workers.Tasks, fun),
      else: Task.start(fun)
  end

  @doc "Shows the owner under Needs you a notice of `ref`'s worker that nobody could take."
  @spec undelivered(String.t(), notice_event()) :: :ok
  def undelivered(ref, event) do
    {did, session_id} =
      case event do
        {:failed, _message} -> {"did not start", nil}
        {:failed, _message, _stamp} -> {"did not start", nil}
        {:ended, id, _reason} -> {"ended", id}
        {:idle, id} -> {idle_words(id), id}
        {:idle, id, _seq} -> {idle_words(id), id}
      end

    Pending.undelivered(
      "worker-#{session_id || ref}",
      "#{subject(ref)} #{did}. The agent that started it could not be told.",
      session_id
    )
  end

  defp idle_words(id) do
    case unanswered([id])[id] do
      "hung" -> "stopped answering"
      "no_text" -> "ended its turn without an answer"
      nil -> "finished its turn"
    end
  end

  ## Stop and message

  @doc """
  Stops `ticket_ref`'s worker (ontic.workers.stop): a live one's stop is
  a change by the caller, then its active watches end as worker_stopped
  and its session ends; its worktree and branch stay. A queued or starting
  one leaves the queue/cancels startup and nothing starts. One whose session
  already ended, cleanly or not, is dismissed (`dismiss/2`). Stopping it
  again changes nothing.

  `:permit`, a function of the worker, adds a caller's own rule. A worker
  it refuses, or one the caller may not see, answers
  `{:error, :not_permitted}` and changes nothing.

  `:quiet` keeps the stop from the starter, whose own turn was stopped too
  (`Ontic.Family.stop/2`).

  `:session` is the session the caller named the worker by. When the ticket was started again
  since, that is another run, and the answer says so and stops nothing.

  Each path reads the worker again under the workers lock and starts over
  when it moved on, so a stop always ends the session or queue entry the
  worker has now.
  """
  @spec stop(caller(), String.t(), keyword()) ::
          {:ok, map()} | {:error, String.t() | :not_permitted}
  def stop(caller, ticket_ref, opts \\ []) do
    with {:ok, worker} <- reach(caller, ticket_ref, opts) do
      result =
        cond do
          worker.status in [:queued, :starting] -> stop_pending(caller, ticket_ref, opts)
          live_session(ticket_ref) != nil -> stop_live(caller, ticket_ref, opts)
          true -> stop_ended(caller, ticket_ref, opts)
        end

      # Whoever wrote to it before the stop hears that nobody read it.
      if match?({:ok, _}, result), do: Mail.hand_over(ticket_ref)
      if match?({:ok, _}, result), do: Allowances.forget({:worker, worker.id})
      if match?({:ok, _}, result), do: Terminals.end_all("worker:" <> ticket_ref)

      case result do
        {:error, :moved} -> stop(caller, ticket_ref, opts)
        {:error, :not_permitted} -> result
        {:error, reason} when not is_binary(reason) -> {:error, Render.error(reason)}
        _answer -> result
      end
    end
  end

  @doc """
  The permission a session of `ticket_ref`'s worker starts with, or nil for the Worker
  template's: what its row keeps, else Run free while the session that started it runs free
  (ontic.workers.follows_run_free). The row keeps the owner's pick on its switch, and Ask for
  one that has to ask as its starter does (ontic.workers.keeps_ask). Run free is never saved
  for the starter's sake, so what a worker took over ends with its reason.
  """
  @spec permission(String.t()) :: :run_free | :ask | nil
  def permission(ticket_ref) do
    case get(ticket_ref) do
      nil -> nil
      %Worker{permission: nil} = worker -> passed_on(worker)
      %Worker{permission: pick} -> pick
    end
  end

  defp passed_on(%Worker{started_by_session_id: id}) when is_binary(id) do
    case Ontic.Helpers.permission(Repo.get!(Session, id)) do
      :run_free -> :run_free
      :ask -> if not AskFirst.starts_free?(), do: :ask
    end
  end

  # Its mode there is not known later, so what its start said counts.
  defp passed_on(%Worker{started_by_remote: %{"run_free" => true}}),
    do: if(AskFirst.starts_free?(), do: :run_free)

  defp passed_on(_worker), do: nil

  @doc """
  The owner's pick on `ticket_ref`'s Run free switch. The worker keeps it for
  every later session, and its newest session takes it as a helper's does
  (`Ontic.Helpers.set_permission/2`). Answers the mode that session runs in.
  """
  @spec set_permission(Ledger.actor(), String.t(), :run_free | :ask) ::
          {:ok, atom()} | {:error, term()}
  def set_permission(actor, ticket_ref, permission) when permission in [:run_free, :ask] do
    if worker = get(ticket_ref) do
      write!(actor, "#{ticket_ref}'s permission changed", worker, fn _worker ->
        %{permission: permission}
      end)
    end

    newest =
      from s in Session,
        where: s.kind == :worker and s.ticket_ref == ^ticket_ref,
        order_by: [desc: s.inserted_at],
        limit: 1,
        select: s.id

    case Repo.one(newest) do
      nil -> {:error, :not_found}
      id -> Ontic.Helpers.set_permission(id, permission)
    end
  end

  @doc """
  Marks `ticket_ref`'s worker stopped once its session ended, cleanly or
  not, or when it could not start, and ends its watches, so it leaves the rail and Activity while
  /workers keeps its row. Unlike `stop/3` it never ends a live session or
  takes a worker out of the queue: a Dismiss clicked on an old page, after a
  Retry or a message ran the worker again, answers an error and changes
  nothing.
  """
  @spec dismiss(caller(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def dismiss(caller, ticket_ref) do
    case stop_ended(caller, ticket_ref, never_started: true) do
      {:error, :moved} ->
        {:error, "#{ticket_ref} is running or queued again, so nothing was dismissed."}

      {:error, reason} when not is_binary(reason) ->
        {:error, Render.error(reason)}

      answer ->
        answer
    end
  end

  @doc """
  Undoes `dismiss/2` on `ticket_ref`: clears `stopped_at` when no live or
  queued session runs for it, the worker is not cleanly merged (allowing
  workers that became stuck after merging), and dismissal did not cancel
  active watches, PR monitoring, or event subscriptions.
  """
  @spec undismiss(caller(), String.t()) :: {:ok, Worker.t()} | {:error, term()}
  def undismiss(caller, ticket_ref) do
    result =
      locked(caller.actor, "Brought back the worker on #{ticket_ref}", fn ->
        with {:ok, %Worker{} = worker} <- reach(caller, ticket_ref, []) do
          latest = latest_session(ticket_ref)

          cond do
            worker.stopped_at == nil ->
              {:error, :not_stopped}

            worker.status in [:queued, :starting] or live_session(ticket_ref) != nil ->
              {:error, :moved}

            worker.stage == :merged and not (latest != nil and broke_since?(worker, latest)) ->
              {:error, :moved}

            cancelled_monitoring?(worker) ->
              {:error, :irreversible}

            true ->
              set!(worker, %{
                stopped_at: nil,
                stopped_by_agent_id: nil,
                stopped_by_remote: nil
              })
          end
        end
      end)

    case result do
      %Worker{} = worker ->
        Presence.announce(%{kind: :worker, ticket_ref: ticket_ref, parent_session_id: nil})
        {:ok, worker}

      {:error, _reason} = error ->
        error
    end
  end

  defp latest_session(ref) do
    from(s in Session,
      where: s.kind == :worker and s.ticket_ref == ^ref,
      order_by: [desc: s.inserted_at, desc: s.updated_at],
      limit: 1
    )
    |> Repo.one()
  end

  defp has_monitoring?(%Worker{id: id, ticket_ref: ref}) do
    Repo.exists?(
      from w in Ontic.Watches.Watch,
        where: w.status in [:active, :paused] and w.target_type == :worker and w.target_id == ^ref
    ) or
      Repo.exists?(
        from w in Ontic.PrWatcher.Watch,
          where: w.status == :active and w.target_kind == :worker and w.target_ref == ^ref
      ) or
      Repo.exists?(
        from s in Ontic.Events.Subscription,
          where:
            s.status in [:starting, :active, :paused] and s.target_type == :worker and
              s.target_id == ^ref
      ) or
      Allowances.allowed({:worker, id}) != []
  end

  defp cancelled_monitoring?(%Worker{ticket_ref: ref, stopped_at: at}) do
    Repo.exists?(
      from w in Ontic.Watches.Watch,
        where:
          w.target_type == :worker and w.target_id == ^ref and w.status == :cancelled and
            w.end_reason == :worker_stopped and w.ended_at >= ^at
    ) or
      Repo.exists?(
        from w in Ontic.PrWatcher.Watch,
          where:
            w.target_kind == :worker and w.target_ref == ^ref and w.status == :stopped and
              w.state_changed_at >= ^at
      ) or
      Repo.exists?(
        from s in Ontic.Events.Subscription,
          where:
            s.target_type == :worker and s.target_id == ^ref and s.status == :ended and
              s.end_reason == "worker_stopped" and s.ended_at >= ^at
      )
  end

  # The worker as it is now, when the caller may act on it.
  defp reach(caller, ref, opts) do
    worker = get(ref)
    permit = opts[:permit]
    visible? = worker != nil and visible_worker(caller, worker) != nil

    cond do
      visible? and (permit == nil or permit.(worker)) ->
        with :ok <- same_run(worker, opts[:session]), do: {:ok, worker}

      permit != nil ->
        {:error, :not_permitted}

      true ->
        {:error, refusal(caller, worker, ref)}
    end
  end

  # Taken under the lock, so a session that started before it never reads as
  # one that ran after the stop (`resumed/1`).
  defp stopped(caller, opts) do
    quiet = if opts[:quiet], do: %{notify_starter: false}, else: %{}

    Map.merge(quiet, %{
      stopped_at: DateTime.utc_now(),
      stopped_by_agent_id: caller.agent_id,
      stopped_by_remote: remote(caller.actor)
    })
  end

  defp stop_pending(caller, ref, opts) do
    result =
      locked(caller.actor, "Took #{ref} out of the queue", fn ->
        with {:ok, %Worker{status: status} = worker} <- reach(caller, ref, opts) do
          if status in [:queued, :starting] do
            stopped = stopped(caller, opts)
            Commitment.cancel!(worker, stopped.stopped_at)
            {status, set!(worker, Map.merge(stopped, %{status: :dequeued, queued_at: nil}))}
          else
            {:error, :moved}
          end
        end
      end)

    case result do
      {:queued, worker} ->
        if worker.mode == :prompt, do: drop_brief(ref)

        {:ok,
         %{ticket: ref, status: "stopped", message: "#{ref} left the queue. Nothing started."}}

      {:starting, worker} ->
        stop_starter_process(ref)
        if worker.mode == :prompt, do: drop_brief(ref)
        promote_async()
        {:ok, %{ticket: ref, status: "stopped", message: "#{ref} stopped while starting."}}

      {:error, _reason} = error ->
        error
    end
  end

  defp stop_live(caller, ref, opts) do
    result =
      locked(caller.actor, "Stopped the worker on #{ref}", fn ->
        with {:ok, %Worker{status: status} = worker} <- reach(caller, ref, opts) do
          session = live_session(ref)

          if session == nil or status in [:queued, :starting],
            do: {:error, :moved},
            else: {set!(worker, stopped(caller, opts)), session}
        end
      end)

    with {%Worker{} = worker, session} <- result do
      _ = Ontic.Watches.cancel_for_target({:worker, ref}, :worker_stopped, worker.stopped_at)
      end_session(session, worker.stopped_at)

      {:ok, %{ticket: ref, status: "ended", message: "Stopped #{ref}. #{what_stays(worker)}"}}
    end
  end

  defp stop_ended(caller, ref, opts) do
    result =
      locked(caller.actor, "Dismissed the worker on #{ref}", fn ->
        with {:ok, %Worker{status: status} = worker} <- reach(caller, ref, opts) do
          cond do
            status in [:queued, :starting] or live_session(ref) != nil ->
              {:error, :moved}

            worker.stopped_at != nil ->
              {:error, :stopped}

            status == :failed and opts[:never_started] == true ->
              set!(worker, stopped(caller, opts))

            status != :started ->
              {:error, "#{ref} is not running."}

            true ->
              set!(worker, stopped(caller, opts))
          end
        end
      end)

    case result do
      %Worker{} = worker ->
        had_monitoring? = has_monitoring?(worker)
        _ = Ontic.Watches.cancel_for_target({:worker, ref}, :worker_stopped, worker.stopped_at)
        :ok = Allowances.forget({:worker, worker.id})
        :ok = Terminals.end_all("worker:" <> ref)
        Presence.announce(%{kind: :worker, ticket_ref: ref, parent_session_id: nil})

        why =
          if worker.status == :failed,
            do: "It never started.",
            else: "Its session had already ended. #{what_stays(worker)}"

        {:ok,
         ref
         |> dismissed(why)
         |> Map.put(:never_started, worker.status == :failed)
         |> Map.put(:reversible, not had_monitoring?)}

      {:error, :stopped} ->
        {:ok, dismissed(ref, "It was already stopped.")}

      {:error, _reason} = error ->
        error
    end
  end

  defp dismissed(ref, why),
    do: %{ticket: ref, status: "dismissed", message: "#{ref} is marked stopped. #{why}"}

  @doc """
  Pins `ticket_ref`'s row in the sidebar for the owner, also after its session ended
  (ontic.web.shell.req.thread_pins). One already pinned keeps its first time and writes
  nothing. `at` is the time an unpin took away, so an Undo gives the row its old place back.
  """
  @spec pin(String.t(), DateTime.t() | nil) :: {:ok, Worker.t()} | {:error, term()}
  def pin(ticket_ref, at \\ nil),
    do: put_pin(ticket_ref, "Pinned", &(&1 || at || DateTime.utc_now()))

  @doc "Unpins `ticket_ref`'s row."
  @spec unpin(String.t()) :: {:ok, Worker.t()} | {:error, term()}
  def unpin(ticket_ref), do: put_pin(ticket_ref, "Unpinned", fn _at -> nil end)

  defp put_pin(ref, verb, next) do
    result =
      locked(:owner, "#{verb} the worker on #{ref}", fn ->
        case get(ref) do
          nil ->
            {:error, "No worker is called #{ref} here."}

          %Worker{pinned_at: was} = worker ->
            at = next.(was)
            if at == was, do: {:error, {:same, worker}}, else: set!(worker, %{pinned_at: at})
        end
      end)

    case result do
      %Worker{} = worker ->
        Presence.announce(%{kind: :worker, ticket_ref: ref, parent_session_id: nil})
        {:ok, worker}

      {:error, {:same, worker}} ->
        {:ok, worker}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Clears the stop on a worker once `session` runs it again, as when a
  message resumes one the owner dismissed, so a later crash shows.
  `Ontic.Runtime` calls it for every worker session it starts. A stop made
  after that session began stands: it stopped this very session.
  """
  @spec resumed(Session.t()) :: :ok
  def resumed(%Session{ticket_ref: ref} = session) do
    if stopped_before?(get(ref), session) do
      locked(@system, "#{ref} runs again", fn ->
        worker = get(ref)

        if stopped_before?(worker, session),
          do: set!(worker, %{stopped_at: nil, stopped_by_agent_id: nil, stopped_by_remote: nil}),
          else: {:error, :stopped_since}
      end)
    end

    :ok
  end

  defp stopped_before?(%Worker{status: :started, stopped_at: %DateTime{} = at}, session),
    do: DateTime.before?(at, session.inserted_at)

  defp stopped_before?(_worker, _session), do: false

  defp what_stays(worker),
    do: "Its worktree #{worker.worktree} and branch #{worker.ticket_ref} stay as they were."

  # A row Recovery left idle has no process to end it or to say so: the
  # row ends here with full token/ask/reaper cleanup, its end goes out on
  # its topic as the session's own would, and the slot it held goes to the queue.
  defp end_session(session, now) do
    case Runtime.end_session(session.id) do
      :ok ->
        :ok

      {:error, :not_live} ->
        Tokens.revoke(session.id)
        Asks.settle([session.id])
        Asks.withdraw_messages(session.id)
        Launch.delete_mcp_config(session)
        Reaper.reap(session.id, session.cwd)
        Records.end_row!(session, :ended_by_owner, now)
        Presence.announce(session)

        Phoenix.PubSub.broadcast(
          Ontic.PubSub,
          Runtime.topic(session.id),
          {:session, session.id, {:status, :ended}}
        )

        promote_async()
    end
  end

  @via "workers.message"

  @doc """
  Puts `text` in `ticket_ref`'s live worker session inbox
  (ontic.workers.message): delivered when no turn runs, so it starts the
  next turn at once, or queued until the running turn ends. Wakes a
  Recovery-idle worker session automatically instead of rejecting it as
  not running. A queued or ended worker answers "<ticket_ref> is not running."
  An agent's message reaches a worker in either domain at once. `:session` is as in `stop/3`.
  """
  @spec message(caller(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def message(caller, ticket_ref, text, opts \\ []) do
    with {:ok, text} <- text(text),
         :ok <- same_run(opts[:session] && get(ticket_ref), opts[:session]),
         false <- keep_message(caller, ticket_ref, text),
         %Session{} = session <- live_session(ticket_ref),
         :ok <- key_reaches(caller, session, ticket_ref),
         {:ok, id} <- ensure_live_worker_session(session),
         %{turn: turn} <- Runtime.info(id),
         :ok <- deliver(caller, id, text) do
      {:ok, %{ticket: ticket_ref, delivery: if(turn, do: "queued", else: "delivered")}}
    else
      :kept ->
        {:ok,
         %{
           ticket: ticket_ref,
           delivery: "waits",
           message:
             "#{ticket_ref} is not ready yet and gets it after what waits for it, its brief first."
         }}

      {:error, :not_live} ->
        {:error, "#{ticket_ref} is not running."}

      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, reason} ->
        {:error,
         "#{ticket_ref} could not wake. " <> Ontic.Reason.words(reason, "Waking #{ticket_ref}")}

      _not_running ->
        {:error, "#{ticket_ref} is not running."}
    end
  end

  defp keep_message(caller, ref, text) do
    from = message_from(caller)

    if from.session_id != nil and (Mail.starting?(ref) or Mail.waiting?(ref)) do
      :ok = Mail.keep(ref, text, from, message_id(caller))
      :kept
    else
      false
    end
  end

  # An agent on another machine writes under its session there, so the worker can
  # answer it (ontic.tools.remote_messages).
  defp message_from(%{actor: {:remote_agent, peer, agent, sid, _domain}}) do
    id = with {:ok, id} <- Ecto.UUID.cast(sid), do: id, else: (_none -> nil)
    %{session_id: id, via: @via, instance: peer, name: agent, work_sender_name: agent}
  end

  defp message_from(caller), do: %{session_id: caller.session_id, via: @via}

  # A linked machine that sends a message again sends its id again.
  defp message_id(%{actor: {:remote_agent, peer, _, _, _}, project_approval: id}),
    do: "remote-worker:#{peer}:#{id}"

  defp message_id(_caller), do: "msg-" <> Ecto.UUID.generate(version: 7)

  defp ensure_live_worker_session(%Session{id: id, status: status} = session) do
    cond do
      Runtime.whereis(id) != nil ->
        {:ok, id}

      status in [:idle, :starting] ->
        case Runtime.wake_for_message(session) do
          :unchanged ->
            if Runtime.whereis(id) != nil, do: {:ok, id}, else: {:error, :not_live}

          {:ok, woken_id} ->
            {:ok, woken_id}

          {:error, reason} ->
            {:error, reason}
        end

      true ->
        {:error, :not_live}
    end
  end

  defp deliver(%{actor: {:remote_agent, peer, agent, _sid, _domain}} = caller, id, text) do
    case message_from(caller) do
      # A caller that names no session still gets its message through.
      %{session_id: nil} ->
        via =
          "#{agent} on #{peer}, sent this with #{@via}. Not from #{Ontic.Identity.display_name()}."

        Runtime.send_system(id, text, via, message_id(caller))

      from ->
        Runtime.send_peer(id, text, from, message_id: message_id(caller))
    end
  end

  defp deliver(caller, id, text),
    do: Runtime.send_peer(id, text, %{session_id: caller.session_id, via: @via})

  # The owner opened the worker's project to the link (Ontic.Messages.OneDomain).
  defp key_reaches(%{opened?: true}, _session, _ref), do: :ok

  # An agent on another machine reaches the workers of its peer key's domain
  # (OnticWeb.Peer.AgentController).
  defp key_reaches(%{actor: {:remote_agent, _, _, _, domain}}, session, ref) do
    personal? = Ontic.Messages.personal_sender?(session) or match?(%{domain: :personal}, get(ref))

    cond do
      personal? and domain == :personal -> :ok
      personal? -> {:error, "The worker is in the personal domain."}
      domain == :work -> :ok
      true -> {:error, "The worker is in the work domain."}
    end
  end

  defp key_reaches(_caller, _session, _ref), do: :ok

  defp text(text) when is_binary(text) do
    if String.trim(text) == "", do: {:error, "text is required."}, else: {:ok, text}
  end

  defp text(_text), do: {:error, "text is required."}

  ## Reads

  @doc """
  The answer of `workers.status` (ontic.workers.status_from_records): every
  worker up to `:limit` (default 50, maximum 500), or `ticket_ref`'s, at `now`. It reads records and the
  session's in-memory state only, so equal state and `now` give equal
  answers, and it starts, runs and writes nothing. With `work_only: true`,
  a work session's call, it leaves out every worker outside a work project
  (ontic.domains.req.scoped_reads); a worker with no project counts by its
  board's or repo's domain, which its row keeps. `personal_only: true`, for a
  link that serves personal alone, leaves out all but the personal ones.
  """
  @spec status(String.t() | nil, DateTime.t(), keyword()) :: [map()]
  def status(ticket_ref \\ nil, now \\ DateTime.utc_now(), opts \\ []) do
    limit =
      case opts[:limit] do
        n when is_integer(n) -> n |> max(1) |> min(500)
        _ -> @status_cap
      end

    query =
      if ticket_ref,
        do: from(w in Worker, where: w.ticket_ref == ^ticket_ref),
        else:
          from(w in Worker, order_by: [desc: w.inserted_at, desc: w.ticket_ref], limit: ^limit)

    query
    |> seen_by(opts)
    |> Repo.all()
    |> views(now)
    |> Enum.map(&if(opts[:git] == false, do: answer(&1), else: answer(&1, opts)))
    |> with_work(opts[:git] != false && ticket_ref)
  end

  @newest_ended 10

  @doc """
  What `workers.status` answers when nobody names a worker or a number of them: every worker
  that has not ended in full, newest first, and of the others their number and one line for
  each of the newest ten. `opts` choose what the caller sees, as in `status/3`.
  """
  @spec overview(DateTime.t(), keyword()) :: map()
  def overview(now, opts \\ []) do
    sessions =
      from s in Session,
        where: s.kind == :worker and s.status != :ended and not is_nil(s.ticket_ref),
        select: s.ticket_ref

    live = dynamic([w], w.status in [:queued, :starting] or w.ticket_ref in subquery(sessions))
    newest = from w in Worker, order_by: [desc: w.inserted_at, desc: w.ticket_ref]
    workers = from(w in newest, where: ^live) |> seen_by(opts) |> Repo.all() |> views(now)

    ended = from(w in newest, where: ^dynamic(not (^live))) |> seen_by(opts)

    lines =
      from(w in ended, limit: @newest_ended)
      |> Repo.all()
      |> views(now)
      |> Enum.map(&line(answer(&1)))

    %{
      workers: Enum.map(workers, &answer(&1, opts)),
      ended: %{count: Repo.aggregate(ended, :count), newest: lines},
      more:
        "workers holds every worker that has not ended. Pass ticket_ref for all about one that ended, or limit for the newest ones in full."
    }
  end

  defp line(answer) do
    ended = answer[:end_reason]
    state = if ended, do: "#{answer.state}, #{ended}", else: answer.state
    pr = if answer[:pr], do: ", PR #{answer.pr}"
    "#{answer.ticket}: #{answer[:title] || "no title"} (#{state}#{pr})"
  end

  defp seen_by(query, opts) do
    query
    |> work_only(opts[:work_only], List.wrap(opts[:shared_project_id]))
    |> personal_only(opts[:personal_only])
  end

  @doc """
  The workers that a machine whose link serves `only` sees of the other domain, since the
  owner opened their projects to it: newest first, or `ticket_ref`'s alone. Each says what it
  works on and its state, and nothing of how it runs, but with `whole?`, for a link that gets all of
  these projects. One that waits only for what that link may
  not see does not read as waiting (`OnticWeb.Peer.Scope.unseen/1`).
  """
  @spec opened(String.t() | nil, :work | :personal | nil, DateTime.t(), boolean()) :: [map()]
  def opened(ticket_ref, only, now, whole? \\ false) do
    shared = Shared.with_link(only)
    newest = [desc: dynamic([w], w.inserted_at), desc: dynamic([w], w.ticket_ref)]
    one = if ticket_ref, do: dynamic([w], w.ticket_ref == ^ticket_ref), else: true

    workers =
      Repo.all(
        from w in Worker,
          where: w.project_id in ^Map.keys(shared.projects),
          where: ^one,
          order_by: ^newest,
          limit: @status_cap
      )

    open = Shared.open(shared, :worker, Enum.map(workers, & &1.ticket_ref))
    unseen = if Enum.empty?(open), do: open, else: OnticWeb.Peer.Scope.unseen(only)

    workers
    |> Enum.filter(&(&1.ticket_ref in open))
    |> views(now)
    |> Enum.map(&if({:worker, &1.id} in unseen, do: unasked(&1), else: &1))
    |> Enum.map(&answer/1)
    |> Enum.map(&if(whole?, do: &1, else: Map.take(&1, [:ticket, :title, :project, :state])))
  end

  # A worker as it stands without what waits for the owner.
  defp unasked(%{session: %Session{status: :waiting} = session} = view),
    do: unasked(%{view | session: %{session | status: :running}})

  defp unasked(view), do: %{view | state: state(view.worker, view.session, [])}

  # One worker's answer says what of it another machine can get (ontic.workers.pushed_work).
  defp with_work([%{worktree: path} = answer], ref) when is_binary(ref) do
    case Worktrees.Status.work_in(path) do
      %{} = work ->
        {files, more} = Enum.split(work.files, @work_files)

        answer
        |> Map.merge(%{branch: work.branch, commit: work.commit, pushed: work.pushed})
        |> Map.merge(%{uncommitted: files, more_uncommitted: length(more)})
        |> Map.reject(fn {_key, value} -> value in [nil, [], 0] end)
        |> List.wrap()

      :unknown ->
        [answer]
    end
  end

  defp with_work(answers, _ref), do: answers

  # A worker with no project reads as its repo's domain.
  defp work_only(query, true, shared),
    do:
      from(w in query,
        left_join: p in Project,
        on: p.id == w.project_id,
        where:
          p.domain == :work or p.id in ^shared or
            (is_nil(w.project_id) and w.domain == :work)
      )

  defp work_only(query, _all, _), do: query

  defp personal_only(query, true),
    do:
      from(w in query,
        left_join: p in Project,
        on: p.id == w.project_id,
        where: p.domain == :personal or (is_nil(w.project_id) and w.domain == :personal)
      )

  defp personal_only(query, _all), do: query

  @doc """
  The workers /workers shows, with `project_id` (or all), each as a view:
  the worker, its current session, its state, starter, holds, Last action,
  queue position and project.
  """
  @spec list(String.t() | nil, DateTime.t()) :: [map()]
  def list(project_id \\ nil, now \\ DateTime.utc_now()) do
    query =
      if project_id,
        do: from(w in Worker, where: w.project_id == ^project_id),
        else: Worker

    query
    |> Repo.all()
    |> views(now)
  end

  @index_finished ~w(merged stopped ended)
  @index_states %{
    running: ~w(running starting),
    idle: ~w(idle),
    waiting: ~w(waiting),
    broken: ~w(failed ended_early crashed),
    over: ~w(merged stopped ended)
  }

  @doc "The status button for a local index state or peer snapshot state."
  def index_status(state) do
    Enum.find_value(@index_states, fn {status, states} -> state in states && status end)
  end

  @index_max_limit 200
  @index_session_fields [
    :id,
    :agent_id,
    :kind,
    :project_id,
    :ticket_ref,
    :status,
    :harness,
    :model,
    :profile,
    :domain,
    :started_at,
    :ended_at,
    :end_reason,
    :reset_at,
    :harness_session_id,
    :inserted_at,
    :updated_at
  ]

  @doc """
  Worker cards for the index. Active and stuck workers and the first finished page
  load together; later pages use the last finished timestamp and ticket.
  A refresh includes the finished range that is already visible.
  """
  def index(project_id, cursor, limit, mode, domain, status) do
    bounded_limit =
      if is_integer(limit) and limit > 0, do: min(limit, @index_max_limit), else: 25

    classified = index_rows(project_id)

    classified =
      if domain == :all,
        do: classified,
        else: from(r in classified, where: is_nil(r.domain) or r.domain == ^to_string(domain))

    classified =
      if status,
        do: from(r in classified, where: r.state in ^Map.fetch!(@index_states, status)),
        else: classified

    finished =
      from row in classified,
        where: row.state in @index_finished and not row.report

    selected =
      case mode do
        :initial ->
          active =
            from row in classified,
              where: row.state not in @index_finished or row.report

          page = finished_page(finished, nil, bounded_limit)
          union_all(active, ^from(row in subquery(page), select: row))

        :next ->
          finished_page(finished, cursor, bounded_limit)

        :refresh ->
          active =
            from row in classified,
              where: row.state not in @index_finished or row.report

          finished =
            case cursor do
              nil ->
                from(row in subquery(finished_page(finished, nil, bounded_limit)), select: row)

              _ ->
                from(row in finished, where: ^finished_through(cursor))
            end

          union_all(active, ^finished)
      end

    entries =
      from(row in subquery(selected),
        join: w in Worker,
        on: w.id == row.id,
        left_join: s in Session,
        on: s.id == row.session_id,
        select: {w, struct(s, ^@index_session_fields), row.report}
      )
      |> with_cte("latest_worker_sessions", as: ^latest_sessions())
      |> Repo.all()

    views(entries, DateTime.utc_now(), :index)
  end

  @doc "Group by domain so the page can count hidden workers separately."
  def index_counts(project_id) do
    classified = index_rows(project_id)

    Repo.all(
      from(r in subquery(classified),
        group_by: [r.domain, r.state, r.report],
        select: {r.domain, r.state, r.report, count()}
      )
      |> with_cte("latest_worker_sessions", as: ^latest_sessions())
    )
  end

  defp latest_sessions do
    newest =
      from(s in Session, where: s.kind == :worker and not is_nil(s.ticket_ref))
      |> Repo.newest([:ticket_ref])

    from s in Session,
      where: s.id in subquery(newest),
      select: %{
        id: s.id,
        ticket_ref: s.ticket_ref,
        domain: s.domain,
        status: s.status,
        ended_at: s.ended_at,
        end_reason: s.end_reason
      }
  end

  defp index_rows(project_id) do
    now = DateTime.utc_now()

    query =
      from w in Worker,
        left_join: p in Project,
        on: p.id == w.project_id,
        left_join: s in "latest_worker_sessions",
        on: s.ticket_ref == w.ticket_ref,
        select: %{
          id: w.id,
          ticket_ref: w.ticket_ref,
          session_id: s.id,
          domain: type(fragment("COALESCE(?, ?, ?)", p.domain, s.domain, w.domain), :string),
          finished_at:
            type(
              fragment(
                "COALESCE(?, ?, ?, ?)",
                w.merged_at,
                w.stopped_at,
                s.ended_at,
                w.updated_at
              ),
              :utc_datetime_usec
            ),
          report:
            type(
              fragment(
                """
                EXISTS (SELECT 1 FROM pending_items i
                        WHERE i.kind = 'report' AND i.status = 'open' AND i.refs->>'session_id' = ?)
                """,
                type(s.id, :string)
              ),
              :boolean
            ),
          state:
            type(
              fragment(
                """
                CASE
                  WHEN ? = 'failed' AND ? IS NOT NULL THEN 'stopped'
                  WHEN ? IN ('queued', 'starting', 'failed') THEN ?
                  WHEN ? = 'dequeued' THEN 'stopped'
                  WHEN ? IS NULL THEN 'ended'
                  WHEN ? <> 'ended' AND EXISTS (
                    SELECT 1 FROM holds h
                    WHERE h.session_id = ? AND h.status = 'pending' AND h.kind IN ('ask', 'tool')
                      AND (h.snoozed_until IS NULL OR h.snoozed_until <= ?)
                  ) THEN 'waiting'
                  WHEN ? = 'waiting' AND EXISTS (
                    SELECT 1 FROM holds h WHERE h.session_id = ? AND h.status = 'pending'
                  ) AND NOT EXISTS (
                    SELECT 1 FROM holds h
                    WHERE h.session_id = ? AND h.status = 'pending'
                      AND (h.snoozed_until IS NULL OR h.snoozed_until <= ?)
                  ) THEN 'running'
                  WHEN ? <> 'ended' THEN ?
                  WHEN ? = 'merged' AND NOT COALESCE(?, FALSE) THEN 'merged'
                  WHEN ? IS NOT NULL THEN 'stopped'
                  WHEN ? IN ('quota', 'login_expired') THEN 'ended_early'
                  WHEN ? THEN 'crashed'
                  ELSE 'ended'
                END
                """,
                w.status,
                w.stopped_at,
                w.status,
                w.status,
                w.status,
                s.id,
                s.status,
                s.id,
                type(^now, :utc_datetime_usec),
                s.status,
                s.id,
                s.id,
                type(^now, :utc_datetime_usec),
                s.status,
                s.status,
                w.stage,
                s.end_reason in ^Enum.map(Presence.stuck_ends(), &to_string/1) and
                  s.ended_at > w.merged_at and
                  s.ended_at > type(^Worker.goes_on_since(), :utc_datetime_usec),
                w.stopped_at,
                s.end_reason,
                s.end_reason in ^Enum.map(Presence.stuck_ends(), &to_string/1)
              ),
              :string
            )
        }

    query = if project_id, do: from(w in query, where: w.project_id == ^project_id), else: query
    from row in subquery(query), select: row
  end

  defp finished_page(query, cursor, limit) do
    query =
      case cursor do
        nil ->
          query

        {at, ref} ->
          from row in query,
            where: row.finished_at < ^at or (row.finished_at == ^at and row.ticket_ref > ^ref)
      end

    from row in query, order_by: [desc: row.finished_at, asc: row.ticket_ref], limit: ^limit
  end

  defp finished_through({at, ref}),
    do:
      dynamic([row], row.finished_at > ^at or (row.finished_at == ^at and row.ticket_ref <= ^ref))

  @doc """
  Reads live in-memory recent events, recent tool calls (with summarized args
  and output snippets), prose tail, stderr tail, and worktree setup log for
  `ticket_ref`. Works before the first transcript flush, while running/idle,
  and after crash or failed worktree setup. A work caller reading a
  personal session gets its lifecycle fields and none of its output.
  """
  @spec read(caller(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def read(caller, ticket_ref, opts \\ []) do
    lines =
      case opts[:lines] do
        n when is_integer(n) -> n |> max(1) |> min(200)
        _ -> 40
      end

    worker = get(ticket_ref)

    case worker && visible_worker(caller, worker) do
      nil ->
        {:error, refusal(caller, worker, ticket_ref)}

      %Worker{} = worker ->
        [view] = views([worker], opts[:now] || DateTime.utc_now())
        session = view.session
        live_info = session && Runtime.info(session.id)
        live? = is_map(live_info)
        output? = output_visible?(caller, session)
        shown? = live? and output?

        ring_source =
          if shown? do
            case live_info[:recent_events] do
              list when is_list(list) and list != [] -> list
              _ -> live_info.ring || []
            end
          else
            []
          end

        {events, prose_tail} =
          if shown?, do: summarize_ring(ring_source, lines), else: {[], nil}

        tool_calls =
          if shown? do
            (live_info[:recent_calls] || [])
            |> Enum.take(-lines)
            |> Enum.map(&format_recent_call/1)
          else
            []
          end

        stderr_tail =
          cond do
            not output? ->
              nil

            live? and is_binary(live_info[:stderr]) and String.trim(live_info[:stderr]) != "" ->
              screen_live_stderr(String.trim(live_info[:stderr]))

            is_struct(session, Session) and is_binary(session.stderr_tail) and
                session.stderr_tail != "" ->
              session.stderr_tail

            true ->
              nil
          end

        transcript_tail =
          if output? and not live? and session != nil and is_map(session.pointer) do
            work_only? = opts[:work_only] == true

            case Ontic.Tools.Conversations.read_session(
                   session.id,
                   work_only?,
                   opts[:shared_project_id]
                 ) do
              {:ok, %{messages: msgs}} when is_list(msgs) and msgs != [] ->
                Enum.take(msgs, -min(lines, 10))

              _ ->
                nil
            end
          else
            nil
          end

        base = %{
          ticket: worker.ticket_ref,
          title: worker.title,
          state: answer_state(view.state, session),
          live: live?,
          events: events,
          tool_calls: tool_calls
        }

        optional =
          %{
            session_id: (session && session.id) || worker.session_id,
            end_reason: session && session.status == :ended && session.end_reason,
            turn: live? && live_info[:turn],
            turn_seq: live? && live_info[:turn_seq],
            stage: worker.stage,
            worktree: worker.worktree,
            last_action: output? && view.last && Enum.join(Tuple.to_list(view.last), " "),
            error: worker.error,
            setup_log: worker.setup_log,
            stderr_tail: stderr_tail,
            prose_tail: prose_tail,
            transcript_tail: transcript_tail
          }
          |> Map.reject(fn {_k, v} -> v in [nil, false, "", []] end)

        {:ok, Map.merge(base, optional)}
    end
  end

  defp screen_live_stderr(text) do
    case Secrets.screen(text) do
      :clean -> text
      {:found, findings} -> Secrets.redact(text, findings)
      {:error, _} -> "[stderr withheld: secret screen unavailable]"
    end
  end

  defp summarize_ring(ring, limit) do
    {rev_entries, prose_chunks} =
      Enum.reduce(ring, {[], []}, fn stamped, {entries, prose} ->
        case ring_entry(stamped) do
          {:text, chunk} ->
            {append_text_entry(entries, chunk, stamped[:seq]), [chunk | prose]}

          {:entry, entry} ->
            {[entry | entries], prose}

          :skip ->
            {entries, prose}
        end
      end)

    events = rev_entries |> Enum.reverse() |> Enum.take(-limit)

    prose_tail =
      case prose_chunks |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim() do
        "" ->
          nil

        text when byte_size(text) > 2_000 ->
          "…" <> String.slice(text, -1_999, 1_999)

        text ->
          text
      end

    {events, prose_tail}
  end

  defp append_text_entry([%{kind: "text", text: prev} = head | rest], chunk, seq) do
    combined = prev <> chunk

    clipped =
      if String.length(combined) > 1_000,
        do: String.slice(combined, -1_000, 1_000),
        else: combined

    [%{head | text: clipped, seq: seq} | rest]
  end

  defp append_text_entry(entries, chunk, seq) do
    [%{kind: "text", seq: seq, text: chunk} | entries]
  end

  defp ring_entry(%{event: {:text_delta, %{text: text}}}) when is_binary(text) and text != "",
    do: {:text, text}

  defp ring_entry(%{seq: seq, event: {:tool_started, info}}) do
    call = info[:call] || %{}

    {:entry,
     %{
       kind: "tool_started",
       seq: seq,
       call_id: info[:call_id],
       name: info[:name],
       summary: info[:summary] || call[:target] || call[:running]
     }
     |> Map.reject(fn {_k, v} -> is_nil(v) end)}
  end

  defp ring_entry(%{seq: seq, event: {:tool_updated, info}}) do
    result = info[:result] || %{}

    {:entry,
     %{
       kind: "tool_updated",
       seq: seq,
       call_id: info[:call_id],
       status: info[:status],
       summary: info[:summary] || result[:error] || result[:hint]
     }
     |> Map.reject(fn {_k, v} -> is_nil(v) end)}
  end

  defp ring_entry(%{seq: seq, event: {:approval_requested, info}}) do
    {:entry,
     %{
       kind: "approval_requested",
       seq: seq,
       tool: info[:tool],
       summary: info[:summary]
     }
     |> Map.reject(fn {_k, v} -> is_nil(v) end)}
  end

  defp ring_entry(%{seq: seq, event: {:notice, %{text: text}}}) when is_binary(text) do
    {:entry, %{kind: "notice", seq: seq, text: text}}
  end

  defp ring_entry(%{seq: seq, event: {tag, info}})
       when tag in [:turn_started, :turn_done, :turn_failed, :session_ended] do
    detail = info[:stop] || info[:reason] || info[:message]

    {:entry,
     %{kind: Atom.to_string(tag), seq: seq, detail: detail}
     |> Map.reject(fn {_k, v} -> is_nil(v) end)}
  end

  defp ring_entry(_stamped), do: :skip

  defp format_recent_call(call) do
    %{
      call_id: call[:call_id],
      name: call[:name],
      status: call[:status],
      turn: call[:turn],
      args: call[:args],
      output: call[:output],
      truncated: call[:truncated?] == true
    }
    |> Map.reject(fn {_k, v} -> v in [nil, false] end)
  end

  @doc "The number of worker sessions live now, the Workers place's count."
  @spec live_count() :: non_neg_integer()
  def live_count do
    Repo.one(
      from s in Session, where: s.kind == :worker and s.status != :ended, select: count(s.id)
    )
  end

  # Busy worker sessions (:starting, :running) plus workers holding a slot while
  # provisioning (:starting). An idle worker and one that waits for the owner
  # take none, and stay wakeable via workers.message.
  @doc """
  How many worker slots are actively taken: worker sessions in `:starting` or
  `:running` plus workers still `:starting`. Workers that are `:idle` or wait
  for the owner do not count against `cap/0`. `Ontic.Jobs.WatchTick` reads it against
  `cap/0` before a watch resumes an ended worker.
  """
  @spec active_count() :: non_neg_integer()
  def active_count do
    busy_sessions =
      Repo.one(
        from s in Session,
          where: s.kind == :worker and s.status in [:starting, :running],
          select: count(s.id)
      )

    starting_workers =
      Repo.one(from w in Worker, where: w.status == :starting, select: count(w.id))

    busy_sessions + starting_workers
  end

  @doc "Whether the ticket's worker waits, starts or has a live session here."
  @spec active?(String.t()) :: boolean()
  def active?(ref), do: active(ref) != nil

  # The ticket's worker when it is queued, starting or has a live session.
  defp active(ref) do
    case get(ref) do
      %Worker{status: status} = worker when status in [:queued, :starting] ->
        worker

      worker ->
        if Runtime.live?({:worker, ref}), do: worker || %Worker{ticket_ref: ref}, else: nil
    end
  end

  @doc "Whether a peer ticket already has a queued or live worker here."
  def local_ticket_active?(ref, board_key) do
    Repo.all(
      from w in Worker,
        left_join: s in Session,
        on: s.kind == :worker and s.ticket_ref == w.ticket_ref and s.status != :ended,
        where:
          (w.ticket_ref == ^ref or w.ticket_id == ^ref) and
            (w.status in [:queued, :starting] or not is_nil(s.id)),
        left_join: k in Bw.TicketKey,
        on: w.ticket_key_id == k.id,
        left_join: b in Bw.Identity,
        on: k.board_uuid == b.id,
        select: {w.board, b}
    )
    |> Enum.any?(fn {board, identity} ->
      is_nil(board_key) or Bw.Identity.peer_key(identity || board) == board_key
    end)
  end

  @doc "The ticket's newest worker session that has not ended, or nil."
  @spec live_session(String.t()) :: Session.t() | nil
  def live_session(ticket_ref) do
    Repo.one(
      from s in Session,
        where: s.kind == :worker and s.ticket_ref == ^ticket_ref and s.status != :ended,
        order_by: [desc: s.inserted_at],
        limit: 1
    )
  end

  defp position(%Worker{status: :queued} = worker) do
    Repo.one(
      from w in Worker,
        where:
          w.status == :queued and
            (w.queued_at < ^worker.queued_at or
               (w.queued_at == ^worker.queued_at and w.inserted_at <= ^worker.inserted_at)),
        select: count(w.id)
    )
  end

  defp position(_worker), do: nil

  # A work session never learns of a personal worker: a ticket's by its
  # board and project, a brief's by its project or else its repo's domain.
  defp existing_answer(caller, worker, start_id) do
    if visible_worker(caller, worker) do
      join!(caller, worker, start_id)
      {:ok, existing(worker)}
    else
      {:error, hidden(worker)}
    end
  end

  # The run also answers for the start that found it, so a repeat of that start
  # does not run the ticket again once this run is over.
  defp join!(_caller, %Worker{id: id}, start_id) when is_nil(id) or is_nil(start_id), do: :ok

  defp join!(caller, worker, start_id) do
    locked(caller.actor, "Another start found the worker on #{worker.ticket_ref}", fn ->
      if started_by_id(start_id) do
        {:error, :known}
      else
        worker = Repo.reload!(worker)
        set!(worker, %{start_ids: worker.start_ids ++ [start_id]})
      end
    end)

    :ok
  end

  # The one exception is the personal project the work session runs in: all
  # its workers show, as workers.status
  # lists them, its briefs included (ontic.domains.req.scoped_reads). A
  # board still answers to its own rule.
  defp visible_worker(caller, worker) do
    case worker_scope(caller) do
      {:agent, :work, id} = scope when worker.project_id == id ->
        if is_nil(worker.board) or Bw.allow_path(worker.board, scope) == :ok, do: worker

      scope
      when scope == {:agent, :work} or (tuple_size(scope) == 3 and elem(scope, 1) == :work) ->
        project = worker.project_id && Repo.get(Project, worker.project_id)

        if work_visible?(worker, project, scope), do: worker

      _scope ->
        worker
    end
  end

  defp work_visible?(%Worker{board: nil} = worker, project, _scope),
    do: ((project && project.domain) || worker.domain) == :work

  defp work_visible?(%Worker{board: board} = worker, project, scope) do
    worker.domain != :personal and Bw.allow_path(board, scope) == :ok and
      Bw.Boards.domain(board) == :work and not match?(%Project{domain: :personal}, project)
  end

  # A hidden worker reads as no worker at all, except to the session that
  # started it: it already knows the worker, so it hears the domain rule.
  defp refusal(%{session_id: id}, %Worker{started_by_session_id: id}, _ref) when is_binary(id),
    do: Domains.rule()

  defp refusal(_caller, _worker, ref), do: "#{ref} has no worker."

  # A work session reads a personal session's lifecycle but none of its
  # output, live or ended, as conversations.read refuses its transcript.
  defp output_visible?(caller, %Session{domain: :personal}),
    do: not work_scope?(worker_scope(caller))

  defp output_visible?(_caller, _session), do: true

  defp work_scope?({:agent, :work}), do: true
  defp work_scope?({:agent, :work, _id}), do: true
  defp work_scope?(_scope), do: false

  defp hidden(%Worker{board: nil, ticket_ref: ref}), do: "#{ref} has no worker."

  defp hidden(%Worker{ticket_ref: ref}),
    do: "Ontic found no bw board for #{ref}. Check the ticket id."

  defp existing(%Worker{id: nil, ticket_ref: ref}),
    do: %{
      ticket: ref,
      status: "running",
      message: "#{ref} already has a live session. Nothing new started."
    }

  defp existing(worker) do
    [view] = views([worker], DateTime.utc_now())

    said =
      if active(worker.ticket_ref),
        do: "already has a worker",
        else: "already ran, and its worker is not running now"

    view
    |> answer()
    |> Map.put(:message, "#{worker.ticket_ref} #{said}. Nothing new started.")
  end

  # Each worker with what its state reads from: its newest session, its open
  # holds and reports, its starter and stopper, its project and Last action.
  @doc "The same status as the workers page, scoped to one thread."
  def for_thread(ref) do
    from(w in Worker,
      left_join: s in Session,
      on: s.kind == :worker and s.ticket_ref == w.ticket_ref,
      where: w.ticket_ref == ^ref,
      order_by: [desc: s.inserted_at],
      limit: 1,
      select: {w, s, false}
    )
    |> Repo.all()
    |> views(DateTime.utc_now(), :thread)
    |> List.first()
  end

  defp views([], _now), do: []

  defp views(workers, now) do
    refs = Enum.map(workers, & &1.ticket_ref)

    newest =
      from(s in Session, where: s.kind == :worker and s.ticket_ref in ^refs)
      |> Repo.newest([:ticket_ref])

    sessions =
      Repo.all(from s in Session, where: s.id in subquery(newest))
      |> Map.new(&{&1.ticket_ref, &1})

    entries = Enum.map(workers, &{&1, sessions[&1.ticket_ref], false})
    views(entries, now, :all)
  end

  defp views([], _now, _mode), do: []

  defp views(entries, now, mode) do
    session_ids = for {_w, s, _report?} <- entries, s, do: s.id
    live_session_ids = for {_w, s, _report?} <- entries, s && s.status != :ended, do: s.id
    running_ids = for {_w, s, _report?} <- entries, s && s.status == :running, do: s.id
    idle_ids = for {_w, s, _report?} <- entries, s && s.status == :idle, do: s.id

    # Only a linked machine that started the worker asks for these two.
    linked_ids =
      for {%{start_ids: [_ | _]}, s, _report?} <- entries, s && s.status != :running, do: s.id

    workers = Enum.map(entries, &elem(&1, 0))
    agent_ids = Enum.flat_map(workers, &[&1.started_by_agent_id, &1.stopped_by_agent_id])
    project_ids = for w <- workers, w.project_id, uniq: true, do: w.project_id
    any_queued? = Enum.any?(workers, &(&1.status == :queued))

    {holds, reports, agents, projects, queue, turns, last_turns, silent, protected} =
      Repo.read_many([
        fn -> open_holds(live_session_ids) end,
        fn -> if mode == :all, do: open_reports(session_ids), else: MapSet.new() end,
        fn -> Agents.by_ids(agent_ids) end,
        fn ->
          case project_ids do
            [] -> %{}
            _ -> Map.new(Repo.all(from p in Project, where: p.id in ^project_ids), &{&1.id, &1})
          end
        end,
        fn -> if any_queued?, do: queue_positions(), else: %{} end,
        fn -> turn_starts(running_ids) end,
        fn -> last_turns(linked_ids) end,
        fn -> unanswered(idle_ids) end,
        fn -> changed_protected(linked_ids) end
      ])

    last = Server.last_actions(Enum.map(workers, & &1.ticket_ref))

    for {worker, session, report?} <- entries do
      open = (session && holds[session.id]) || []

      %{
        id: worker.ticket_ref,
        worker: worker,
        session: session,
        project: projects[worker.project_id],
        state: state(worker, session, open),
        holds:
          Enum.map(
            open,
            &%{ref: &1.ref, at: &1.inserted_at, minutes: minutes(&1.inserted_at, now)}
          ),
        pending_holds: Enum.map(open, &Hold.current/1),
        report?: report? or (session != nil and MapSet.member?(reports, session.id)),
        starter: name(worker.started_by_agent_id, agents),
        stopper: worker.stopped_at && name(worker.stopped_by_agent_id, agents),
        position: queue[worker.ticket_ref],
        last: live_last(last[worker.ticket_ref], session),
        turn_start: session && turns[session.id],
        last_turn: session && last_turns[session.id],
        stopped_answering?: session != nil and silent[session.id] == "hung",
        no_answer?: session != nil and silent[session.id] == "no_text",
        changed_protected?: session != nil and session.id in protected,
        now: now
      }
    end
  end

  # The sessions with a patch in files that a project rule protects. The rule only warned.
  defp changed_protected([]), do: []

  defp changed_protected(session_ids) do
    for {id, [_ | _]} <-
          Repo.all(
            from c in Ontic.Workers.TruthCheck,
              where: c.session_id in ^session_ids and not is_nil(c.published_at),
              select: {c.session_id, c.refs}
          ),
        uniq: true,
        do: id
  end

  @doc """
  When each of `session_ids`' open turn started, by session id, so a
  running worker reads how long its current turn has run rather than how
  long ago its session began. A session with no open turn has no entry.
  """
  @spec turn_starts([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => DateTime.t()}
  def turn_starts([]), do: %{}

  def turn_starts(session_ids) do
    Repo.all(
      from t in Turn,
        where: t.session_id in ^session_ids and is_nil(t.ended_at),
        group_by: t.session_id,
        select: {t.session_id, max(t.started_at)}
    )
    |> Map.new()
  end

  # The number of the newest turn each session ended.
  defp last_turns([]), do: %{}

  defp last_turns(session_ids) do
    Repo.all(
      from t in Turn,
        where: t.session_id in ^session_ids and not is_nil(t.ended_at),
        group_by: t.session_id,
        select: {t.session_id, max(t.seq)}
    )
    |> Map.new()
  end

  defp open_holds([]), do: %{}

  defp open_holds(session_ids) do
    Repo.all(
      from h in Hold,
        where: ^Hold.asking(),
        where: h.session_id in ^session_ids and h.kind in [:ask, :tool],
        order_by: [asc: h.inserted_at]
    )
    |> Enum.group_by(& &1.session_id)
  end

  defp open_reports([]), do: MapSet.new()

  defp open_reports(session_ids) do
    Repo.all(
      from i in Item,
        where:
          i.kind == :report and i.status == :open and
            fragment("?->>'session_id'", i.refs) in ^session_ids,
        select: fragment("?->>'session_id'", i.refs)
    )
    |> MapSet.new()
  end

  defp queue_positions do
    Repo.all(
      from w in Worker,
        where: w.status == :queued,
        order_by: [asc_nulls_last: w.queued_at, asc: w.inserted_at],
        select: w.ticket_ref
    )
    |> Enum.with_index(1)
    |> Map.new()
  end

  # A live worker's Last action, from its session's in-memory state.
  defp live_last(last, %Session{status: status}) when status != :ended, do: last
  defp live_last(_last, _session), do: nil

  defp name(nil, _agents), do: "you"

  defp name(id, agents) do
    case agents[id] do
      %Agent{name: name} -> name
      nil -> "an agent"
    end
  end

  defp minutes(at, now), do: max(div(DateTime.diff(now, at, :second), 60), 0)

  @doc """
  Why the worker on `ref` is over, or nil while it can still run: somebody
  stopped or dismissed it (`stopped_at`), or the owner ended its newest session.
  Everything that refuses a watch, a wake or a message asks this
  (ontic.workers.over_by_owner). Its pull requests, its stage and its worktree say
  nothing here, so this never reads `stage`, `merged_at` or `worktree_removed_at`.
  """
  @spec over(String.t()) :: :worker_stopped | :ended_by_owner | nil
  def over(ref) do
    newest =
      from s in Session,
        where: s.kind == :worker and s.ticket_ref == ^ref,
        order_by: [desc: s.inserted_at, desc: s.updated_at],
        limit: 1,
        select: s.end_reason

    cond do
      Repo.exists?(from w in Worker, where: w.ticket_ref == ^ref and not is_nil(w.stopped_at)) ->
        :worker_stopped

      Repo.one(newest) == :ended_by_owner ->
        :ended_by_owner

      true ->
        nil
    end
  end

  @doc """
  A worker's state: `:queued`, `:starting`, `:running`, `:waiting` (an
  open hold or an approval), `:idle`, `:merged`, `:stopped`,
  `:ended_early` (quota or an expired login), `:failed` or `:ended`.
  """
  @spec state(Worker.t(), Session.t() | nil, list()) :: atom()
  def state(%Worker{status: :queued}, _session, _holds), do: :queued
  def state(%Worker{status: :starting}, _session, _holds), do: :starting
  def state(%Worker{status: :failed, stopped_at: nil}, _session, _holds), do: :failed
  def state(%Worker{status: :failed}, _session, _holds), do: :stopped
  def state(%Worker{status: :dequeued}, _session, _holds), do: :stopped

  def state(worker, session, holds) do
    cond do
      session == nil -> :ended
      session.status != :ended and holds != [] -> :waiting
      session.status == :waiting and Presence.all_snoozed?(session.id) -> :running
      session.status == :waiting -> :waiting
      session.status == :starting -> :starting
      session.status == :running -> :running
      session.status == :idle -> :idle
      worker.stage == :merged and not broke_since?(worker, session) -> :merged
      worker.stopped_at != nil -> :stopped
      session.end_reason in [:quota, :login_expired] -> :ended_early
      true -> :ended
    end
  end

  # The CASE in `index_rows/1` says the same.
  defp broke_since?(worker, session),
    do: session.end_reason in Presence.stuck_ends() and Worker.worked_on?(worker, session)

  defp state_word(%Session{status: :starting}), do: "starting"
  defp state_word(_session), do: "running"

  # A live worker also says what it shows of itself.
  defp answer(view, opts) do
    turn = view.turn_start && minutes(view.turn_start, view.now)

    view
    |> answer()
    |> Map.merge(Signs.of(view.session, view.now, opts[:work_only] == true))
    |> Map.merge(if turn, do: %{turn_minutes: turn}, else: %{})
  end

  # What workers.status says of one worker.
  defp answer(view) do
    %{worker: w, session: s} = view
    version = s == nil && Agents.current_version(template())

    %{
      ticket: w.ticket_ref,
      title: w.title,
      project: view.project && view.project.slug,
      session_id: (s && s.id) || w.session_id,
      state: answer_state(view.state, s),
      turn: view.last_turn,
      stopped_answering: view.stopped_answering?,
      no_answer: view.no_answer?,
      changed_protected: view.changed_protected?,
      end_reason: s && s.status == :ended && s.end_reason,
      harness: Harness.label((s && s.harness) || w.harness || version.harness),
      model: (s && s.model) || w.model || (version && version.model),
      profile: (s && s.profile) || w.profile || (version && version.profile),
      effort: w.effort,
      stage: w.stage,
      last_action: view.last && Enum.join(Tuple.to_list(view.last), " "),
      holds: Enum.map(view.holds, &Map.take(&1, [:ref, :minutes])),
      pr: w.pr_number,
      position: view.position,
      worktree: w.worktree,
      setup_log: w.setup_log && status_tail(w.setup_log, 1024),
      stderr_tail: s && s.stderr_tail,
      brief: w.mode == :prompt && "ad-hoc, no bw ticket",
      cleanup: cleanup(w),
      stopped_at: w.stopped_at,
      stopped_by: view.stopper,
      error: w.error
    }
    |> Map.reject(fn {_k, v} -> v in [nil, false] end)
  end

  defp status_tail(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp status_tail(text, max_bytes) do
    skip = byte_size(text) - max_bytes
    text |> binary_part(skip, max_bytes) |> drop_utf8_cont() |> String.replace_invalid()
  end

  defp drop_utf8_cont(<<byte, rest::binary>>) when byte >= 0x80 and byte <= 0xBF,
    do: drop_utf8_cont(rest)

  defp drop_utf8_cont(bin), do: bin

  defp cleanup(w) do
    %{worktree_removed_at: w.worktree_removed_at, branch_deleted_at: w.branch_deleted_at}
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp answer_state(:waiting, _s), do: "waiting on you"
  defp answer_state(:running, _s), do: "running"
  defp answer_state(:idle, _s), do: "idle"
  defp answer_state(:starting, _s), do: "starting"
  defp answer_state(:queued, _s), do: "queued"
  defp answer_state(:failed, _s), do: "failed to start"
  defp answer_state(:stopped, %Session{status: status}) when status != :ended, do: "running"
  defp answer_state(:ended_early, _s), do: "ended_early"

  defp answer_state(:ended, %Session{status: :ended, end_reason: reason})
       when reason in @crashes,
       do: "crashed"

  defp answer_state(_ended, _s), do: "ended"

  ## The track

  @doc """
  Writes the moves `Ontic.Workers.Track` read from one of the worker's own
  events at `at`: the stage only forward, save that the next PR after a merged
  one starts at PR open, the PR number, when it merged,
  and the own cleanup times (each kept from its first time). A PR it
  opened, with its repo, gets a PR watch (`Ontic.PrWatcher.watch_worker/4`,
  ontic.workers.pr_watch) when a GitHub account reads the repo's domain,
  and a Scribe review for a confirmed repository.
  """
  @spec apply_moves(String.t(), [Ontic.Workers.Track.move()], DateTime.t()) :: :ok
  def apply_moves(_ticket_ref, [], _at), do: :ok

  def apply_moves(ticket_ref, moves, at) do
    with %Worker{} = worker <- get(ticket_ref) do
      own = own_moves(worker, moves)
      {before, changes} = next_pr(worker, own)

      changes =
        Enum.reduce(own, changes, fn move, acc ->
          Map.merge(acc, change(move, before, acc, at))
        end)

      if changes != %{} do
        write!(@system, track_reason(ticket_ref, changes), worker, fn _ -> changes end)
      end

      if is_map_key(changes, :worktree_removed_at), do: Terminals.end_all("worker:" <> ticket_ref)

      watch_pr(worker, moves, at)
    end

    :ok
  end

  # A PR it opened in another repo gets its watch, but is not the one its row is about.
  defp own_moves(worker, moves) do
    with {:pr_repo, slug} <- List.keyfind(moves, :pr_repo, 0),
         true <- Ontic.PrWatcher.elsewhere?(worker, slug) do
      Enum.reject(moves, &(&1 == {:stage, :pr_open} or (is_tuple(&1) and elem(&1, 0) == :pr)))
    else
      _own_or_unsure -> moves
    end
  end

  # The next PR of a worker whose last one merged takes the track back to PR open.
  defp next_pr(%{stage: :merged} = worker, moves) do
    created = List.keymember?(moves, :pr_repo, 0) && List.keyfind(moves, :pr, 0)

    case created do
      {:pr, n} when n != worker.pr_number ->
        {%{worker | stage: :working, merged_at: nil}, %{merged_at: nil}}

      _none_or_same ->
        {worker, %{}}
    end
  end

  defp next_pr(worker, _moves), do: {worker, %{}}

  defp watch_pr(worker, moves, at) do
    with {:pr_repo, slug} <- List.keyfind(moves, :pr_repo, 0),
         {:pr, n} <- List.keyfind(moves, :pr, 0) do
      Ontic.Jobs.Scribe.schedule(worker.project_id, slug, n)

      with {:error, reason} <- Ontic.PrWatcher.watch_worker(worker.ticket_ref, slug, n, at) do
        Logger.info("no PR watch for #{worker.ticket_ref}: #{reason}")
      end
    end
  end

  defp change({:stage, stage}, worker, acc, _at) do
    if Worker.after?(stage, Map.get(acc, :stage, worker.stage)), do: %{stage: stage}, else: %{}
  end

  defp change({:pr, n}, _worker, _acc, _at), do: %{pr_number: n}

  # A merge is a milestone of the worker's own PR. Merging any other moves nothing.
  defp change({:merged_pr, repo, n}, worker, acc, at) do
    own = Map.get(acc, :pr_number, worker.pr_number)

    if n == own and
         (repo == nil or repo in Ontic.PrWatcher.worker_own_repos(worker)),
       do:
         Map.merge(change({:stage, :merged}, worker, acc, at), change(:merged, worker, acc, at)),
       else: %{}
  end

  defp change(:merged, %{merged_at: nil}, _acc, at), do: %{merged_at: at}

  defp change(:worktree_removed, %{worktree_removed_at: nil}, _acc, at),
    do: %{worktree_removed_at: at}

  defp change(:branch_deleted, %{branch_deleted_at: nil}, _acc, at), do: %{branch_deleted_at: at}
  defp change(_move, _worker, _acc, _at), do: %{}

  defp track_reason(ref, %{stage: stage}), do: "#{ref} reached #{stage_label(stage)}"
  defp track_reason(ref, _changes), do: "#{ref} cleaned up after itself"

  @doc "How a track stop reads: Started, Working, Checks, PR open or Merged."
  @spec stage_label(atom() | nil) :: String.t()
  def stage_label(:started), do: "Started"
  def stage_label(:working), do: "Working"
  def stage_label(:checks), do: "Checks"
  def stage_label(:pr_open), do: "PR open"
  def stage_label(:merged), do: "Merged"
  def stage_label(nil), do: "Not started"

  ## Writes

  # One change under the workers lock. A fun that answers {:error, reason}
  # rolls the change back, so a call that wrote nothing leaves no change. A
  # screen cut short twice writes nothing and answers the sentence an agent
  # reads.
  defp locked(actor, reason, fun, opts \\ []) do
    Ledger.transact(
      actor,
      reason,
      fn change ->
        Repo.advisory_lock!("ontic_workers")

        result = if is_function(fun, 1), do: fun.(change), else: fun.()

        case result do
          {:error, _reason} = error -> error
          result -> {:ok, result}
        end
      end,
      opts
    )
    |> case do
      {:ok, {_change, result}} -> result
      {:error, {:screen_unfinished, _, _} = reason} -> {:error, Render.error(reason)}
      {:error, _reason} = error -> error
    end
  end

  defp set!(worker, attrs), do: worker |> Ecto.Changeset.change(attrs) |> Repo.update!()

  defp write!(actor, reason, worker, fun) do
    {:ok, {_change, worker}} =
      Ledger.transact(actor, reason, fn _change ->
        worker = Repo.reload!(worker)
        {:ok, set!(worker, fun.(worker))}
      end)

    worker
  end

  defp valid_ref(ref) when is_binary(ref) do
    if Regex.match?(@ref, ref), do: :ok, else: {:error, "#{inspect(ref)} is not a ticket id."}
  end

  defp valid_ref(_ref), do: {:error, "ticket_ref is required."}

  defp template, do: Agents.get("worker")

  defp config, do: Ontic.Env.get(__MODULE__, [])
end
