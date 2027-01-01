defmodule Ontic.PrWatcher do
  @moduledoc """
  The PR watcher (ontic.decision.pr_watcher, ontic.workers.pr_watch,
  ontic.tools.pr): Ontic, not each agent, follows an open pull request on
  GitHub and wakes its target only when something needs it.

    * A watch names a PR (`repo_slug` and `pr_number`) and a target, a
      worker, project thread or chat agent, the place `Ontic.Watches.target/1`
      gives a session. A worker's `gh pr create` registers one by itself
      (`watch_worker/4`), and so does one of a chat, a thread or a helper
      (`Ontic.PrWatcher.Opened`); `pr.watch` and the Watch PR button on /workers
      register one by hand.
    * The repo's domain comes from its owner, as `Ontic.Repos.Domain` reads
      it (`repo_domain/1`), and picks the GitHub account from
      `config :ontic, :github_accounts, %{work: ..., personal: ...}`. A repo
      whose domain has no account is refused; sessions may watch any PR on a
      repo in their same domain.
    * `Ontic.Jobs.PrWatchPoll` polls each account's active watches with one
      deduplicated GraphQL request per tick (`Ontic.PrWatcher.Poller`). A
      watch wakes its target only on news (`Ontic.PrWatcher.News`) its
      `wake_on` names (failing checks, passing checks, changes requested, an
      approval, a merge conflict by default), through `Ontic.Watches.Deliver.to_session/4` with a message
      id from the transition's hash, so a retried poll starts no second turn.
    * A merged PR moves its worker's track to Merged when its repo matches
      the worker's own repo, and ends the watch, waking nobody. A closed PR
      ends it too. Every change broadcasts `{:pr_watch, target}` on `topic/0`.
    * `Ontic.Watches.cancel_for_target/2` stops a target's PR watches with
      its other watches; a watch also stops after 30 days.

  Wake text and `pr.status` expose enums, safe counts, PR state, sanitized
  failing check names with validated `https://github.com/` run URLs, and
  validated GitHub reviewer logins, never PR titles, head branches, PR
  bodies, review bodies, or comments.
  """
  import Ecto.Query, only: [dynamic: 2, from: 2, limit: 2, order_by: 3, select: 3]
  import Ontic.Repo.Dialect, only: [greatest: 2]

  alias Ontic.{Agents, Domains, Repo, Spaces, Threads, Watches, Workers}
  alias Ontic.Agents.Agent
  alias Ontic.Jobs.PrWatchPoll
  alias Ontic.PrWatcher.{GitHub, Token, Watch}
  alias Ontic.Projects.Project
  alias Ontic.Repos.GitMeta
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @ttl 30 * 86_400
  @lock "ontic_pr_watches"
  @sched_lock_prefix "ontic_pr_watch_sched:"
  @topic "pr_watches"
  @slug ~r/^[a-z0-9_.-]+\/[a-z0-9_.-]+$/
  @url ~r{github\.com[/:]([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?(?:/pull/(\d+))?/?$}
  @github_login ~r/\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})(?:\[bot\])?\z/
  @safe_pr_states ~w(open merged closed)
  @max_wake_checks 10
  @max_wake_reviewers 5
  @max_check_name_len 80

  @safe_detail_keys [
    {:pr_state, "pr_state", :pr_state},
    {:required_passed, "required_passed", :int},
    {:required_failed, "required_failed", :int},
    {:required_pending, "required_pending", :int},
    {:advisory_failed, "advisory_failed", :int},
    {:checks_total, "checks_total", :int},
    {:checks_truncated, "checks_truncated", :bool},
    {:checks_capped, "checks_capped", :bool},
    {:check_basis, "check_basis", :check_basis},
    {:is_draft, "is_draft", :bool},
    {:merge_state, "merge_state", :merge_state},
    {:unresolved_threads, "unresolved_threads", :int},
    {:review_threads_truncated, "review_threads_truncated", :bool},
    {:auto_merge, "auto_merge", :bool}
  ]
  @safe_merge_states ~w(clean behind blocked unstable dirty draft has_hooks)
  @safe_check_bases ~w(required relevant rollup)

  @type target :: Watches.target()

  @doc "The pubsub topic `{:pr_watch, target}` goes out on."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc "Tells pages, and later readers of PR state, that `target`'s PR watches changed."
  @spec broadcast(target()) :: :ok
  def broadcast(target) do
    case target do
      {:worker, _} ->
        Phoenix.PubSub.broadcast(
          Ontic.PubSub,
          Ontic.Agents.Presence.topic(),
          {:rail_checks, target}
        )

      _other ->
        Phoenix.PubSub.broadcast(
          Ontic.PubSub,
          Ontic.Agents.Presence.topic(),
          {:rail_guard, target}
        )
    end

    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:pr_watch, target})
  end

  ## Accounts and domains

  @doc "The GitHub account that reads `domain`'s repos, or nil when none is configured."
  @spec account(:work | :personal) :: String.t() | nil
  def account(domain), do: Ontic.GithubAccounts.get(domain)

  @doc """
  A repo's domain from its owner, by the owner rule `Ontic.Repos.Domain`
  applies: an owner in `work_owners` counts as work. Other owners count as personal.
  """
  @spec repo_domain(String.t()) :: :work | :personal
  def repo_domain(slug) do
    [owner | _] = String.split(slug, "/", parts: 2)

    work =
      Keyword.get(Ontic.Repos.config(), :work_owners, Ontic.Instances.Config.host().work_owners())

    if owner in Enum.map(work, &String.downcase/1), do: :work, else: :personal
  end

  @doc """
  `owner/name` from a slug or a GitHub URL, lowercased as repo keys are,
  with the PR number when the URL names one.
  """
  @spec parse_repo(String.t() | nil) :: {:ok, String.t(), pos_integer() | nil} | :error
  def parse_repo(text) when is_binary(text) do
    text = String.trim(text)

    cond do
      Regex.match?(@slug, String.downcase(text)) ->
        {:ok, String.downcase(text), nil}

      match = Regex.run(@url, text) ->
        [_all, owner, name | rest] = match
        number = with [n] <- rest, {n, ""} <- Integer.parse(n), do: n, else: (_ -> nil)
        {:ok, String.downcase(owner <> "/" <> name), number}

      true ->
        :error
    end
  end

  def parse_repo(_text), do: :error

  @doc """
  GitHub repositories tracked by Ontic projects, sorted by project name:
  each entry carries the lowercased `owner/name` slug and project metadata.
  """
  @spec tracked_repos() :: [
          %{
            slug: String.t(),
            project_id: String.t(),
            project_slug: String.t(),
            project_name: String.t(),
            domain: :work | :personal
          }
        ]
  def tracked_repos do
    Repo.all(
      from p in Project,
        where: not is_nil(p.repo_key) and p.repo_key != "",
        order_by: [asc: p.name, asc: p.slug],
        select: %{
          repo_key: p.repo_key,
          project_id: p.id,
          project_slug: p.slug,
          project_name: p.name,
          domain: p.domain
        }
    )
    |> Enum.flat_map(fn row ->
      slug = row.repo_key |> String.trim() |> String.downcase()

      if Regex.match?(@slug, slug) do
        [
          %{
            slug: slug,
            project_id: row.project_id,
            project_slug: row.project_slug,
            project_name: row.project_name,
            domain: row.domain
          }
        ]
      else
        []
      end
    end)
  end

  ## Register

  @doc """
  Watches PR `number` of `slug` for `session`'s own target, from `pr.watch`.
  Any session may watch its own project/worktree repo or any repo in its same
  domain with a GitHub account configured for it.
  """
  @spec watch(Session.t(), String.t() | nil, pos_integer(), [String.t()] | nil, DateTime.t()) ::
          {:ok, Watch.t()} | {:error, String.t()}
  def watch(%Session{} = session, repo, number, wake_on \\ nil, now \\ DateTime.utc_now()) do
    with {:ok, {kind, ref}} <- Watches.target(session),
         own = session_repos(session, kind, ref),
         {:ok, slug} <- own_repo(own, repo),
         :ok <-
           if(slug in own,
             do: :ok,
             else: same_domain(Ontic.Messages.session_domain(session), slug)
           ),
         {:ok, wake_on} <- wake_on(wake_on) do
      start(
        %{repo_slug: slug, pr_number: number, target_kind: kind, target_ref: ref},
        wake_on,
        now,
        session
      )
    end
  end

  @doc """
  The owner's Watch PR from the UI: starts or renews a PR watch on `target`
  (`{:worker, ref}`, `{:thread, id}` or `{:agent, id}`) for a tracked project
  repo or the worker's own repo, and bumps that account's poll job to `now`.
  """
  @spec watch_for_target(
          target(),
          String.t(),
          pos_integer() | String.t() | nil,
          [String.t()] | nil,
          DateTime.t()
        ) :: {:ok, Watch.t()} | {:error, String.t()}
  def watch_for_target(target, repo, number \\ nil, wake_on \\ nil, now \\ DateTime.utc_now()) do
    with {:ok, {kind, ref}, target_domain, worker} <- resolve_ui_target(target),
         {:ok, slug, url_number} <- parse_repo_or_error(repo),
         {:ok, pr_number} <- resolve_pr_number(number, url_number),
         :ok <- allowed_ui_repo(slug, worker),
         :ok <- ui_target_domain_ok(target_domain, slug),
         {:ok, wake_on} <- wake_on(wake_on) do
      start(
        %{repo_slug: slug, pr_number: pr_number, target_kind: kind, target_ref: ref},
        wake_on,
        now,
        nil,
        due_now: true
      )
    end
  end

  @doc """
  Watches PR `number` of `slug`, which a session of `target` just opened
  (`Ontic.PrWatcher.Opened`). A PR the target has or had a watch on stays as it is, so
  a `wake_on` the agent picked is kept and a watch it stopped does not come back.
  """
  @spec watch_opened(target(), String.t(), pos_integer(), DateTime.t()) ::
          {:ok, Watch.t()} | {:error, String.t()}
  def watch_opened(target, slug, number, now \\ DateTime.utc_now()) do
    with {:ok, {kind, ref}, domain, _worker} <- resolve_ui_target(target),
         :ok <- ui_target_domain_ok(domain, slug) do
      start(
        %{repo_slug: slug, pr_number: number, target_kind: kind, target_ref: ref},
        Watch.default_wake_on(),
        now,
        nil,
        once: true
      )
    end
  end

  @doc """
  Watches the one open PR of `branch` in `slug` (`open_number/3`), for a session of
  `target` whose `gh pr create` ran but whose output does not name it (`watch_opened/4`).
  """
  @spec watch_branch(target(), String.t(), String.t(), DateTime.t()) ::
          {:ok, Watch.t()} | {:error, String.t()}
  def watch_branch(target, slug, branch, now \\ DateTime.utc_now()) do
    with {:ok, number} <- open_number(target, slug, branch),
         do: watch_opened(target, slug, number, now)
  end

  @doc """
  The number of the one open PR of `branch` in `slug`, for `target`. It asks GitHub once
  and never again, with the account that reads the repo's domain.
  """
  @spec open_number(target(), String.t(), String.t()) ::
          {:ok, pos_integer()} | {:error, String.t()}
  def open_number(target, slug, branch) do
    domain = repo_domain(slug)

    with {:ok, _target, target_domain, _worker} <- resolve_ui_target(target),
         :ok <- ui_target_domain_ok(target_domain, slug),
         {:account, account} when is_binary(account) <- {:account, account(domain)},
         {:ok, token} <- Token.fetch(account),
         {:ok, [number]} <- GitHub.open_on(slug, branch, token) do
      {:ok, number}
    else
      {:account, nil} -> {:error, "no GitHub account is set for #{domain} repos"}
      {:ok, []} -> {:error, "GitHub has no open pull request of its branch in #{slug}"}
      {:ok, _several} -> {:error, "its branch has several open pull requests in #{slug}"}
      {:error, why} when is_binary(why) -> {:error, why}
      {:error, _reason} -> {:error, "GitHub did not say which pull request it is in #{slug}"}
    end
  end

  @doc """
  Updates `wake_on` on active PR watch `watch_id` and broadcasts the change.
  Returns `{:error, :not_active}` when the watch is missing or no longer active.
  """
  @spec update_wake_on(String.t(), [String.t()], DateTime.t()) ::
          {:ok, Watch.t()} | {:error, String.t() | :not_active}
  def update_wake_on(watch_id, wake_on, now \\ DateTime.utc_now()) do
    with {:ok, list} <- validate_wake_on_update(wake_on),
         {:ok, uuid} <- cast_watch_id(watch_id) do
      {:ok, updated} =
        Repo.transaction(fn ->
          case Repo.one(
                 from w in Watch,
                   where: w.id == ^uuid and w.status == :active,
                   lock: "FOR UPDATE"
               ) do
            nil ->
              nil

            current ->
              current
              |> Ecto.Changeset.change(wake_on: list, updated_at: now)
              |> Repo.update!()
          end
        end)

      case updated do
        nil ->
          {:error, :not_active}

        watch ->
          broadcast(target(watch))
          {:ok, watch}
      end
    end
  end

  @doc """
  Triggers an immediate GitHub poll for active PR watch `watch_id` by moving
  its account's waiting `Ontic.Jobs.PrWatchPoll` job to `now` (or inserting
  one when none waits). Never runs `Poller.run/2` directly.
  """
  @spec check_now_watch(String.t(), DateTime.t()) ::
          :ok | {:error, :not_active | :no_account | term()}
  def check_now_watch(watch_id, now \\ DateTime.utc_now()) do
    with {:ok, uuid} <- cast_watch_id(watch_id),
         %Watch{} = watch <-
           Repo.one(from w in Watch, where: w.id == ^uuid and w.status == :active) ||
             {:error, :not_active} do
      case account(watch.domain) do
        nil ->
          {:error, :no_account}

        acct ->
          case ensure_poll_scheduled(acct, now, due_now: true) do
            {:ok, %Oban.Job{id: id}} when not is_nil(id) -> :ok
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  @doc """
  Triggers an immediate GitHub poll for every configured account that has an
  active PR watch under `focus` (`:all`, `:work`, `:personal`, or `{:space, slug}`)
  by moving waiting `Ontic.Jobs.PrWatchPoll` jobs to `now` (or inserting one
  when none waits). Returns the number of accounts actually confirmed queued.
  """
  @spec check_now_all(:all | :work | :personal | {:space, String.t()}, DateTime.t()) ::
          non_neg_integer()
  def check_now_all(focus \\ :all, now \\ DateTime.utc_now()) do
    domains = focus_domains(focus)

    Repo.all(
      from w in Watch,
        where: w.status == :active and w.domain in ^domains,
        distinct: true,
        select: w.domain
    )
    |> Enum.map(&account/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.count(fn acct ->
      match?(
        {:ok, %Oban.Job{id: id}} when not is_nil(id),
        ensure_poll_scheduled(acct, now, due_now: true)
      )
    end)
  end

  @doc """
  Watches worker `ref`'s PR `number` of `slug`: its own `gh pr create`
  completed, or the owner tapped Watch PR. Refused when the worker owns a
  different repository, or when no GitHub account reads the repo's domain.
  """
  @spec watch_worker(String.t(), String.t(), pos_integer(), DateTime.t()) ::
          {:ok, Watch.t()} | {:error, String.t()}
  def watch_worker(ref, slug, number, now \\ DateTime.utc_now()) do
    with {:ok, normalized, _} <- parse_repo_or_error(slug),
         :ok <- verify_worker_repo(ref, normalized) do
      start(
        %{repo_slug: normalized, pr_number: number, target_kind: :worker, target_ref: ref},
        Watch.default_wake_on(),
        now,
        nil
      )
    end
  end

  defp verify_worker_repo(ref, slug) do
    case Repo.get_by(Worker, ticket_ref: ref) do
      %Worker{} = worker ->
        case worker_domain(worker) do
          domain when domain in [:work, :personal] -> same_domain(domain, slug)
          _none -> :ok
        end

      nil ->
        :ok
    end
  end

  @doc """
  The owner's Watch PR on worker `ref`: its PR number, on the repo it owns
  (preferring its last watched repo when it still owns it).
  """
  @spec watch_worker(String.t(), DateTime.t()) :: {:ok, Watch.t()} | {:error, String.t()}
  def watch_worker(ref, now \\ DateTime.utc_now()) when is_binary(ref) do
    case Repo.get_by(Worker, ticket_ref: ref) do
      %Worker{pr_number: n} = worker when is_integer(n) ->
        case worker_repos(worker) do
          [slug | _] -> watch_worker(ref, slug, n, now)
          [] -> {:error, "Ontic can't tell which GitHub repo #{ref}'s PR is on."}
        end

      _none ->
        {:error, "#{ref} has no PR to watch yet."}
    end
  end

  defp start(attrs, wake_on, now, session, opts \\ []) do
    domain = repo_domain(attrs.repo_slug)

    case account(domain) do
      nil ->
        {:error,
         "No GitHub account is set for #{domain} repos, so Ontic can't watch #{attrs.repo_slug}. The owner adds one in Settings, Instances, under GitHub."}

      account ->
        attrs =
          Map.merge(attrs, %{
            domain: domain,
            wake_on: wake_on,
            status: :active,
            expires_at: DateTime.add(now, @ttl, :second),
            next_check_at: now,
            error: nil
          })

        result =
          Repo.transaction(fn ->
            if session, do: Watches.lock_target!(session, {attrs.target_kind, attrs.target_ref})
            (opts[:once] && watched_before(attrs)) || upsert(attrs, account, now, opts)
          end)

        case result do
          {:ok, watch} ->
            broadcast(target(watch))
            {:ok, watch}

          {:error, reason} when is_binary(reason) ->
            {:error, reason}

          {:error, reason} ->
            {:error,
             "Ontic could not plan the check of that pull request. " <>
               Ontic.Reason.words(reason, "Planning a PR check")}
        end
    end
  end

  # The newest watch the target has or had on the PR, whatever became of it.
  defp watched_before(attrs) do
    Repo.advisory_lock!(@lock)

    Repo.one(
      from w in Watch,
        where:
          w.repo_slug == ^attrs.repo_slug and w.pr_number == ^attrs.pr_number and
            w.target_kind == ^attrs.target_kind and w.target_ref == ^attrs.target_ref,
        order_by: [desc: w.inserted_at],
        limit: 1
    )
  end

  # The PR's active watch for the target is renewed, else a new one starts.
  defp upsert(attrs, account, now, opts) do
    Repo.advisory_lock!(@lock)

    existing =
      Repo.one(
        from w in Watch,
          where:
            w.status == :active and w.repo_slug == ^attrs.repo_slug and
              w.pr_number == ^attrs.pr_number and w.target_kind == ^attrs.target_kind and
              w.target_ref == ^attrs.target_ref,
          lock: "FOR UPDATE"
      )

    watch =
      case existing do
        nil ->
          Repo.insert!(struct(Watch, attrs))

        watch ->
          watch
          |> Ecto.Changeset.change(Map.take(attrs, [:wake_on, :expires_at]))
          |> Repo.update!()
      end

    case ensure_poll_scheduled(account, now, due_now: Keyword.get(opts, :due_now, false)) do
      {:ok, %Oban.Job{id: id}} when not is_nil(id) ->
        watch

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  @doc "Ensures `account` has a waiting poll job at `at` (serialized per account)."
  @spec schedule(String.t(), DateTime.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(account, at), do: ensure_poll_scheduled(account, at, due_now: false)

  @doc false
  def schedule_confirmed(account, at, attempts \\ 2) do
    ensure_poll_scheduled(account, at, due_now: false, attempts: attempts)
  end

  @doc """
  Serializes per-account `PrWatchPoll` scheduling under
  `ontic_pr_watch_sched:<account>`. When `due_now: true`, moves any existing
  waiting job (including one inserted concurrently) to `at`; otherwise keeps an
  existing waiting job and inserts a confirmed job at `at` when none waits.
  """
  @spec ensure_poll_scheduled(String.t(), DateTime.t(), keyword()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def ensure_poll_scheduled(account, at, opts \\ []) when is_binary(account) do
    due_now? = Keyword.get(opts, :due_now, false)
    attempts = Keyword.get(opts, :attempts, 2)

    case Repo.transaction(fn ->
           Repo.advisory_lock!(@sched_lock_prefix <> account)
           schedule_locked(account, at, due_now?, attempts)
         end) do
      {:ok, {:ok, job}} -> {:ok, job}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp schedule_locked(account, at, due_now?, attempts) do
    case waiting_poll_job(account) do
      %Oban.Job{} = existing ->
        maybe_advance_job(existing, at, due_now?)

      nil ->
        insert_poll_locked(account, at, due_now?, attempts)
    end
  end

  defp waiting_poll_job(account) do
    worker = inspect(PrWatchPoll)

    Repo.one(
      from j in Oban.Job,
        where:
          j.worker == ^worker and j.state in ["available", "scheduled", "retryable"] and
            fragment("?->>'account' = ?", j.args, ^account),
        order_by: [asc: j.scheduled_at, asc: j.inserted_at],
        limit: 1
    )
  end

  defp maybe_advance_job(%Oban.Job{id: id} = job, at, true) do
    Repo.update_all(
      from(j in Oban.Job, where: j.id == ^id),
      set: [scheduled_at: at]
    )

    {:ok, %{job | scheduled_at: at}}
  end

  defp maybe_advance_job(%Oban.Job{} = job, _at, false), do: {:ok, job}

  defp insert_poll_locked(account, at, due_now?, attempts) do
    case insert_poll_job(account, at) do
      {:ok, %Oban.Job{id: id} = job} when not is_nil(id) ->
        if due_now? and DateTime.compare(job.scheduled_at, at) == :gt do
          maybe_advance_job(job, at, true)
        else
          {:ok, job}
        end

      {:ok, %Oban.Job{id: nil}} ->
        case waiting_poll_job(account) do
          %Oban.Job{} = existing ->
            maybe_advance_job(existing, at, due_now?)

          nil when attempts > 1 ->
            insert_poll_locked(account, at, due_now?, attempts - 1)

          nil ->
            {:error, :conflict_locked}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_poll_job(account, at) do
    case Ontic.Env.get(__MODULE__, []) |> Keyword.get(:insert_poll_job) do
      fun when is_function(fun, 2) -> fun.(account, at)
      _ -> Oban.insert(PrWatchPoll.new(%{"account" => account}, scheduled_at: at))
    end
  end

  @doc "Puts a poll back on a job for each account with an active watch. Workers' boot calls it."
  @spec resume(DateTime.t()) :: [String.t()]
  def resume(now \\ DateTime.utc_now()) do
    Repo.all(from w in Watch, where: w.status == :active, distinct: true, select: w.domain)
    |> Enum.map(&account/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.filter(fn account ->
      match?({:ok, %Oban.Job{id: id}} when not is_nil(id), schedule_confirmed(account, now))
    end)
  end

  @doc """
  Reconciles PR watch polls and unfinished merge side effects at boot: requeues
  any `Ontic.Jobs.PrWatchPoll` job left executing by the stopped VM before
  `:before`, processes any `merge_reconcile_pending` merged watches idempotently,
  and ensures every GitHub account with an active PR watch has a waiting poll job.
  """
  @spec reconcile_boot(keyword()) :: %{
          requeued: [integer()],
          resumed: [String.t()],
          merged: [String.t()]
        }
  def reconcile_boot(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    before = Keyword.get_lazy(opts, :before, &vm_started_at/0)

    {_n, requeued} =
      Repo.update_all(
        from(j in Oban.Job,
          where:
            j.worker == ^inspect(PrWatchPoll) and j.state == "executing" and
              j.attempted_at < ^before,
          select: j.id,
          update: [
            set: [
              state: "available",
              scheduled_at: ^now,
              attempt: greatest(j.attempt - 1, 0)
            ]
          ]
        ),
        []
      )

    %{
      requeued: requeued,
      resumed: resume(now),
      merged: reconcile_pending_merges(now)
    }
  end

  @doc """
  Idempotently finishes worker/thread merge side effects for `watch` and clears
  `merge_reconcile_pending`.
  """
  @spec reconcile_merged(Watch.t(), DateTime.t()) :: :ok
  def reconcile_merged(%Watch{id: id} = watch, now \\ DateTime.utc_now()) do
    :ok = merged!(watch, now)

    Repo.update_all(
      from(w in Watch, where: w.id == ^id and w.merge_reconcile_pending == true),
      set: [merge_reconcile_pending: false]
    )

    :ok
  end

  @doc """
  Reconciles every merged PR watch whose `merge_reconcile_pending` flag is still
  true (for example after a crash between committing `status: :merged` and
  updating the worker track or settling a worktree thread).
  """
  @spec reconcile_pending_merges(DateTime.t()) :: [String.t()]
  def reconcile_pending_merges(now \\ DateTime.utc_now()) do
    Repo.all(
      from w in Watch,
        where: w.status == :merged and w.merge_reconcile_pending == true,
        order_by: [asc: w.updated_at]
    )
    |> Enum.flat_map(fn watch ->
      case safe_reconcile_merged(watch, now) do
        :ok -> [watch.id]
        :error -> []
      end
    end)
  end

  defp safe_reconcile_merged(watch, now) do
    reconcile_merged(watch, now)
  rescue
    _ -> :error
  end

  defp vm_started_at do
    age =
      System.monotonic_time(:microsecond) -
        :erlang.convert_time_unit(:erlang.system_info(:start_time), :native, :microsecond)

    DateTime.add(DateTime.utc_now(), -age, :microsecond)
  end

  defp focus_domains(:work), do: [:work]
  defp focus_domains(:personal), do: [:personal]

  defp focus_domains({:space, slug}) when is_binary(slug) do
    case Spaces.by_slug(slug) do
      %{domain: domain} when domain in [:work, :personal] -> [domain]
      _none -> [:work, :personal]
    end
  end

  defp focus_domains(_all), do: [:work, :personal]

  defp cast_watch_id(id) do
    case Ecto.UUID.cast(id || "") do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_active}
    end
  end

  defp validate_wake_on_update(list) when is_list(list) do
    case Enum.reject(list, &(&1 in Watch.wakes())) do
      [] -> {:ok, Enum.uniq(list)}
      _unknown -> {:error, "wake_on takes #{Enum.join(Watch.wakes(), ", ")}."}
    end
  end

  defp validate_wake_on_update(_other), do: {:error, "wake_on takes a list of events."}

  defp resolve_ui_target({:worker, ref}) when is_binary(ref) and ref != "" do
    case Repo.get_by(Worker, ticket_ref: ref) do
      nil ->
        {:error, "Worker #{ref} was not found."}

      %Worker{} = worker ->
        case Watches.gone(%Ontic.Watches.Watch{target_type: :worker, target_id: ref}) do
          nil -> {:ok, {:worker, ref}, worker_domain(worker), worker}
          reason -> {:error, "No PR watch was started: #{Watches.why(reason)}."}
        end
    end
  end

  defp resolve_ui_target({:thread, id}) when is_binary(id) and id != "" do
    case Threads.get(id) do
      nil ->
        {:error, "That thread was not found."}

      %Thread{} = thread ->
        case Watches.gone(%Ontic.Watches.Watch{target_type: :thread, target_id: thread.id}) do
          nil -> {:ok, {:thread, thread.id}, Threads.domain(thread), nil}
          reason -> {:error, "No PR watch was started: #{Watches.why(reason)}."}
        end
    end
  end

  defp resolve_ui_target({:agent, id}) when is_binary(id) and id != "" do
    case Agents.get(id) do
      %Agent{kind: :chat} = agent ->
        case Watches.gone(%Ontic.Watches.Watch{target_type: :agent, target_id: agent.id}) do
          nil -> {:ok, {:agent, agent.id}, agent_domain(agent), nil}
          reason -> {:error, "No PR watch was started: #{Watches.why(reason)}."}
        end

      _none ->
        {:error, "That chat agent was not found."}
    end
  end

  defp resolve_ui_target(_other),
    do: {:error, "Choose a worker, thread, or chat agent to notify."}

  defp worker_domain(%Worker{project_id: id}) when is_binary(id) do
    Repo.one(from p in Project, where: p.id == ^id, select: p.domain)
  end

  defp worker_domain(%Worker{domain: domain}) when domain in [:work, :personal], do: domain

  defp worker_domain(%Worker{session_id: sid}) when is_binary(sid) do
    case Repo.get(Session, sid) do
      %Session{domain: domain} when domain in [:work, :personal] -> domain
      %Session{harness: h, profile: p} -> Domains.domain_of({h, p})
      nil -> nil
    end
  end

  defp worker_domain(%Worker{}), do: nil

  defp agent_domain(%Agent{project_id: id}) when is_binary(id) do
    Repo.one(from p in Project, where: p.id == ^id, select: p.domain)
  end

  defp agent_domain(%Agent{id: id} = agent) do
    case Threads.lead_project_id(id) do
      project_id when is_binary(project_id) ->
        Repo.one(from p in Project, where: p.id == ^project_id, select: p.domain)

      nil ->
        case Agents.current_version(agent) do
          %{harness: harness, profile: profile} -> Domains.domain_of({harness, profile})
          nil -> nil
        end
    end
  end

  defp parse_repo_or_error(repo) do
    case parse_repo(repo) do
      {:ok, slug, url_number} -> {:ok, slug, url_number}
      :error -> {:error, "repo takes owner/name or a GitHub URL."}
    end
  end

  defp resolve_pr_number(number, url_number) do
    case parse_pr_number(number) do
      {:ok, n} ->
        {:ok, n}

      :blank ->
        if is_integer(url_number) and url_number > 0 do
          {:ok, url_number}
        else
          {:error, "Enter a valid pull request number or GitHub pull request URL."}
        end

      :error ->
        {:error, "Enter a valid pull request number."}
    end
  end

  defp parse_pr_number(nil), do: :blank
  defp parse_pr_number(n) when is_integer(n) and n > 0, do: {:ok, n}
  defp parse_pr_number(n) when is_integer(n), do: :error

  defp parse_pr_number(text) when is_binary(text) do
    case String.trim(text) do
      "" ->
        :blank

      trimmed ->
        case Integer.parse(trimmed) do
          {n, ""} when n > 0 -> {:ok, n}
          _other -> :error
        end
    end
  end

  defp parse_pr_number(_other), do: :error

  defp allowed_ui_repo(_slug, _worker), do: :ok

  defp ui_target_domain_ok(domain, slug) when domain in [:work, :personal] do
    case repo_domain(slug) do
      ^domain ->
        :ok

      other ->
        {:error, "#{slug} is a #{other} repo, so a #{domain} target can't watch it."}
    end
  end

  defp ui_target_domain_ok(_domain, _slug), do: :ok

  defp wake_on(nil), do: {:ok, Watch.default_wake_on()}
  defp wake_on([]), do: {:ok, []}

  defp wake_on(list) when is_list(list) do
    case Enum.reject(list, &(&1 in Watch.wakes())) do
      [] ->
        {:ok, Enum.uniq(list)}

      _unknown ->
        {:error, "wake_on takes #{Enum.join(Watch.wakes(), ", ")}."}
    end
  end

  defp wake_on(_other), do: {:error, "wake_on takes a list of events."}

  # The repo named, or the session's own project/worktree repo when none is given.
  defp own_repo([slug | _], nil), do: {:ok, slug}

  defp own_repo([], nil),
    do: {:error, "This session has no GitHub repo of its own to watch a PR on."}

  defp own_repo(_own, repo) do
    case parse_repo(repo) do
      {:ok, slug, _n} -> {:ok, slug}
      :error -> {:error, "repo takes owner/name or a GitHub URL."}
    end
  end

  defp session_repos(session, :worker, ref) do
    case Repo.get_by(Worker, ticket_ref: ref) do
      %Worker{} = worker -> worker_own_repos(worker)
      nil -> project_repo(session.project_id)
    end
  end

  defp session_repos(session, :thread, ref) do
    worktree =
      case Threads.get(ref) do
        %Thread{worktree: path} -> checkout_repo(path)
        nil -> []
      end

    Enum.uniq(project_repo(session.project_id) ++ worktree)
  end

  defp session_repos(session, _kind, _ref), do: project_repo(session.project_id)

  defp worker_repos(worker) do
    own = worker_own_repos(worker)

    watched =
      Repo.one(
        from w in Watch,
          where: w.target_kind == :worker and w.target_ref == ^worker.ticket_ref,
          order_by: [desc: w.inserted_at],
          limit: 1,
          select: w.repo_slug
      )

    if watched && watched in own do
      Enum.uniq([watched | own])
    else
      own
    end
  end

  @doc "The repos `worker` owns pull requests in: its project's and its checkout's."
  @spec worker_own_repos(Worker.t()) :: [String.t()]
  def worker_own_repos(worker) do
    Enum.uniq(project_repo(worker.project_id) ++ checkout_repo(worker.repo))
  end

  @doc """
  Whether `slug` is for sure not a repo of `worker`: Ontic knows its repos, and none has this
  name. The same name under another owner is a fork or a repo that moved, so it counts as its own.
  """
  @spec elsewhere?(Worker.t(), String.t()) :: boolean()
  def elsewhere?(worker, slug) do
    name = &(&1 |> String.downcase() |> String.split("/") |> List.last())
    own = worker_own_repos(worker)
    own != [] and name.(slug) not in Enum.map(own, name)
  end

  defp checkout_repo(path) when is_binary(path) do
    with {:ok, %{repo_key: key}} <- GitMeta.read(path),
         slug = String.downcase(key),
         true <- Regex.match?(@slug, slug) do
      [slug]
    else
      _ -> []
    end
  end

  defp checkout_repo(_path), do: []

  defp project_repo(nil), do: []

  defp project_repo(project_id) do
    case Repo.one(from p in Project, where: p.id == ^project_id, select: p.repo_key) do
      key when is_binary(key) ->
        slug = key |> String.trim() |> String.downcase()
        if Regex.match?(@slug, slug), do: [slug], else: []

      nil ->
        []
    end
  end

  defp same_domain(domain, slug) do
    case repo_domain(slug) do
      ^domain ->
        :ok

      other ->
        {:error,
         "#{slug} is a #{other} repo and this session runs in your #{domain} domain, so it can't watch it."}
    end
  end

  ## End

  @doc """
  Stops `session`'s own active watch on PR `number` (of `repo`, when given).
  Refuses an explicitly blank or malformed `repo`, and refuses when more than
  one active watch matches `number` across different repos without `repo`.
  """
  @spec unwatch(Session.t(), String.t() | nil, pos_integer(), DateTime.t()) ::
          {:ok, [Watch.t()]} | {:error, String.t()}
  def unwatch(%Session{} = session, repo, number, now \\ DateTime.utc_now()) do
    with {:ok, {kind, ref} = target} <- Watches.target(session),
         {:ok, slug} <- optional_repo_slug(repo) do
      query =
        from w in Watch,
          where:
            w.status == :active and w.target_kind == ^kind and w.target_ref == ^ref and
              w.pr_number == ^number

      query =
        if slug, do: from(w in query, where: w.repo_slug == ^slug), else: query

      {:ok, result} =
        Repo.transaction(fn ->
          matches =
            Repo.all(
              from w in query,
                order_by: [asc: w.repo_slug, asc: w.id],
                lock: "FOR UPDATE"
            )

          case matches do
            [] ->
              {:error, "This session watches no PR ##{number}. pr.status lists yours."}

            [watch] ->
              updated =
                watch
                |> Ecto.Changeset.change(
                  status: :stopped,
                  next_check_at: nil,
                  pending_delivery: nil,
                  state_changed_at: now,
                  updated_at: now
                )
                |> Repo.update!()

              {:ok, [updated]}

            many ->
              repos = Enum.map_join(many, ", ", & &1.repo_slug)

              {:error,
               "This session watches PR ##{number} in more than one repo (#{repos}). Pass repo as owner/name to choose which one to stop."}
          end
        end)

      with {:ok, stopped} <- result do
        broadcast(target)
        {:ok, stopped}
      end
    end
  end

  defp optional_repo_slug(nil), do: {:ok, nil}

  defp optional_repo_slug(repo) when is_binary(repo) do
    if String.trim(repo) == "" do
      {:error, "repo takes owner/name or a GitHub URL."}
    else
      case parse_repo(repo) do
        {:ok, slug, _n} -> {:ok, slug}
        :error -> {:error, "repo takes owner/name or a GitHub URL."}
      end
    end
  end

  defp optional_repo_slug(_other), do: {:error, "repo takes owner/name or a GitHub URL."}

  @doc "The owner's Unwatch PR on worker `ref`: its active PR watches stop."
  @spec unwatch_worker(String.t(), DateTime.t()) :: non_neg_integer()
  def unwatch_worker(ref, now \\ DateTime.utc_now()),
    do: stop_for_target({:worker, ref}, now)

  @doc """
  The owner's Stop watching: stops PR watch `id` alone, also one that paused or ran into
  an error, and tells pages. One already ended, or none, answers `{:error, :not_active}`.
  """
  @spec stop(String.t(), DateTime.t()) :: {:ok, Watch.t()} | {:error, :not_active}
  def stop(id, now \\ DateTime.utc_now()) do
    open = [:active, :paused, :errored]

    with {:ok, uuid} <- Ecto.UUID.cast(id || ""),
         [watch] <- stop_all(from(w in Watch, where: w.id == ^uuid and w.status in ^open), now) do
      broadcast(target(watch))
      {:ok, watch}
    else
      _none -> {:error, :not_active}
    end
  end

  @doc """
  Stops every active PR watch on `target`. `Ontic.Watches.cancel_for_target/2`
  calls it when a worker stops, a thread is archived or the owner ends a session.
  """
  @spec stop_for_target(target(), DateTime.t()) :: non_neg_integer()
  def stop_for_target({kind, ref} = target, now \\ DateTime.utc_now()) do
    query =
      from w in Watch,
        where: w.status == :active and w.target_kind == ^kind and w.target_ref == ^ref

    case stop_all(query, now) do
      [] ->
        0

      stopped ->
        broadcast(target)
        length(stopped)
    end
  end

  defp stop_all(query, now) do
    {_n, rows} =
      Repo.update_all(from(w in query, select: w),
        set: [
          status: :stopped,
          next_check_at: nil,
          pending_delivery: nil,
          state_changed_at: now,
          updated_at: now
        ]
      )

    rows
  end

  ## Read

  @doc """
  The PR watches a session may read, newest first: active ones, and ended
  ones from the last 30 days. Options: `:target` (one target's),
  `:work_only` (a work session's read: work repos and the target `:mine` only), `:active` (only
  the watches still polled).
  """
  @spec list(keyword()) :: [Watch.t()]
  def list(opts \\ []) do
    since = DateTime.add(Keyword.get(opts, :now, DateTime.utc_now()), -@ttl, :second)

    query =
      if opts[:active] do
        from w in Watch, where: w.status == :active, order_by: [desc: w.updated_at]
      else
        from w in Watch,
          where: w.status == :active or w.updated_at > ^since,
          order_by: [desc: w.updated_at]
      end

    query =
      case opts[:target] do
        {kind, ref} -> from w in query, where: w.target_kind == ^kind and w.target_ref == ^ref
        nil -> query
      end

    query = if opts[:work_only], do: from(w in query, where: ^readable(opts[:mine])), else: query
    Repo.all(query)
  end

  defp readable(nil), do: dynamic([w], w.domain == :work)

  defp readable({kind, ref}),
    do: dynamic([w], w.domain == :work or (w.target_kind == ^kind and w.target_ref == ^ref))

  @doc "Each worker's newest PR watch, active or not, by ticket ref."
  @spec for_workers([String.t()]) :: %{String.t() => Watch.t()}
  def for_workers([]), do: %{}

  def for_workers(refs) do
    Repo.all(
      from w in Watch,
        where: w.target_kind == :worker and w.target_ref in ^refs,
        order_by: [desc: w.inserted_at]
    )
    |> Enum.group_by(& &1.target_ref)
    |> Map.new(fn {ref, [newest | _] = watches} ->
      {ref, Enum.find(watches, newest, &(&1.status == :active))}
    end)
  end

  @doc "What stands for the owner of a watch that is no longer there."
  @spec gone(atom(), String.t()) :: String.t()
  def gone(:worker, ref), do: "#{Workers.subject(ref)} is gone"
  def gone(kind, _ref), do: "This #{kind} is gone"

  @doc """
  A watch as `pr.status` answers it: enums, safe counts, PR state, sanitized
  failing check names with GitHub run URLs, validated reviewer logins, and
  times — never PR titles, head branches, or review/comment text.
  """
  @spec describe(Watch.t(), target() | nil) :: map()
  def describe(%Watch{} = w, mine \\ nil) do
    %{
      id: w.id,
      pr: "#{w.repo_slug}##{w.pr_number}",
      target: "#{w.target_kind}:#{w.target_ref}",
      mine: mine == {w.target_kind, w.target_ref},
      status: w.status,
      checks: w.checks_state,
      review: w.review_state,
      mergeable: w.mergeable,
      wake_on: w.wake_on,
      summary: w.last_event_summary,
      last_checked_at: w.last_checked_at,
      expires_at: w.expires_at,
      error: w.error
    }
    |> Map.merge(safe_details(w.details))
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  @doc """
  Sanitized failing checks from `details`: up to #{@max_wake_checks} primary
  failures (or advisory failures when no primary check failed), each carrying
  its single-line truncated `name` and validated `https://github.com/` `url`
  (when present).
  """
  @spec failing_checks(map() | nil) :: [%{name: String.t(), url: String.t() | nil}]
  def failing_checks(%{"checks" => checks}) when is_list(checks) do
    failing = Enum.filter(checks, &match?(%{"state" => "failure"}, &1))
    primary = Enum.reject(failing, &(&1["advisory"] == true))
    chosen = if primary != [], do: primary, else: failing

    chosen
    |> Enum.take(@max_wake_checks)
    |> Enum.flat_map(fn check ->
      case sanitize_check_name(check["name"]) do
        nil ->
          []

        name ->
          entry = %{name: name}

          case safe_github_url(check["url"]) do
            nil -> [entry]
            url -> [Map.put(entry, :url, url)]
          end
      end
    end)
  end

  def failing_checks(_other), do: []

  @doc "Sanitized GitHub reviewer logins from `details` for `:changes_requested` or `:approved`."
  @spec reviewers(map() | nil, :changes_requested | :approved) :: [String.t()]
  def reviewers(%{} = details, state) when state in [:changes_requested, :approved] do
    key =
      case state do
        :changes_requested -> "reviewers_changes_requested"
        :approved -> "reviewers_approved"
      end

    case Map.get(details, key) do
      list when is_list(list) ->
        list
        |> Enum.flat_map(fn
          login when is_binary(login) ->
            login = String.trim(login)
            if Regex.match?(@github_login, login), do: [login], else: []

          _ ->
            []
        end)
        |> Enum.uniq()
        |> Enum.take(@max_wake_reviewers)

      _ ->
        []
    end
  end

  def reviewers(_details, _state), do: []

  defp safe_details(details) when is_map(details) and map_size(details) > 0 do
    base =
      Enum.reduce(@safe_detail_keys, %{}, fn {atom_key, str_key, kind}, acc ->
        case Map.fetch(details, str_key) do
          {:ok, value} ->
            case sanitize_detail(kind, value) do
              {:ok, clean} -> Map.put(acc, atom_key, clean)
              :skip -> acc
            end

          :error ->
            acc
        end
      end)

    base
    |> maybe_put_list(:failing_checks, failing_checks(details))
    |> maybe_put_list(:reviewers_changes_requested, reviewers(details, :changes_requested))
    |> maybe_put_list(:reviewers_approved, reviewers(details, :approved))
  end

  defp safe_details(_other), do: %{}

  defp maybe_put_list(map, _key, []), do: map
  defp maybe_put_list(map, key, list), do: Map.put(map, key, list)

  defp sanitize_detail(:int, v) when is_integer(v) and v >= 0, do: {:ok, v}
  defp sanitize_detail(:bool, v) when is_boolean(v), do: {:ok, v}
  defp sanitize_detail(:pr_state, v) when v in @safe_pr_states, do: {:ok, v}
  defp sanitize_detail(:merge_state, v) when v in @safe_merge_states, do: {:ok, v}
  defp sanitize_detail(:check_basis, v) when v in @safe_check_bases, do: {:ok, v}
  defp sanitize_detail(_kind, _v), do: :skip

  defp sanitize_check_name(name) when is_binary(name) do
    cleaned =
      name
      |> String.replace(~r/[\x00-\x1f\x7f`<>]+/, " ")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()
      |> String.slice(0, @max_check_name_len)

    if cleaned == "", do: nil, else: cleaned
  end

  defp sanitize_check_name(_other), do: nil

  defp safe_github_url("https://github.com/" <> rest = url) when rest != "" do
    if Regex.match?(~r/[\s\x00-\x1f]/, url), do: nil, else: url
  end

  defp safe_github_url(_other), do: nil

  @doc """
  One line on a PR's state, from its enums alone: "Checks failing. Changes
  requested." It never quotes GitHub.
  """
  @spec summary(map()) :: String.t()
  def summary(%{} = state) do
    [
      case Map.get(state, :state) do
        :merged -> "Merged."
        :closed -> "Closed without merging."
        _open -> nil
      end,
      case Map.get(state, :checks) do
        :failure -> "Checks failing."
        :pending -> "Checks running."
        :success -> "Checks passing."
        nil -> nil
      end,
      case Map.get(state, :review) do
        :changes_requested -> "Changes requested."
        :approved -> "Approved."
        :review_required -> "Review required."
        nil -> nil
      end,
      Map.get(state, :mergeable) == :conflicting && "Merge conflict."
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  @doc "The target a watch wakes."
  @spec target(Watch.t()) :: target()
  def target(%Watch{target_kind: kind, target_ref: ref}), do: {kind, ref}

  @account_refusals [
    "GitHub refused this account for the repo's organization until its SSO is authorized.",
    "GitHub refused this account's token."
  ]

  @doc "What a watch says while GitHub takes no request of the account, by its cause."
  @spec account_refusal(:sso | :unauthorized) :: String.t()
  def account_refusal(:sso), do: hd(@account_refusals)
  def account_refusal(:unauthorized), do: List.last(@account_refusals)

  @doc "Whether `error` is one of `account_refusal/1`, which only the owner can end by signing in."
  @spec account_refused?(String.t() | nil) :: boolean()
  def account_refused?(error), do: error in @account_refusals

  @doc """
  Tells the agent of `watch` once that GitHub does not show it that pull request
  (ontic.attention.notes_line). When nobody takes it, Home has a note.
  """
  @spec tell_refused(Watch.t(), String.t()) :: :ok | {:error, term()}
  def tell_refused(%Watch{} = watch, error) do
    from = %{via: "pr.watch", watch_domain: watch.domain}
    Watches.Deliver.to_target(target(watch), refused_text(watch, error), from, refused_id(watch))
  end

  # copy: agent
  defp refused_text(watch, error) do
    "PR watch: #{watch.repo_slug}##{watch.pr_number}. #{error} Ontic stopped checking it. " <>
      "Look whether the repo and the number are right and whether this account may read them. " <>
      "Then watch it again with `pr_watch`. If nobody needs it any more, do nothing."
  end

  defp refused_id(%Watch{id: id, state_changed_at: at}),
    do: "pr-refused-#{id}-#{if at, do: DateTime.to_unix(at, :microsecond)}"

  @doc "The ids of those of `watches` whose agent got `tell_refused/2`."
  @spec told_refusals([Watch.t()]) :: [String.t()]
  def told_refusals(watches) do
    case for %Watch{status: status} = w when status in [:errored, :paused] <- watches,
             into: %{},
             do: {refused_id(w), w.id} do
      none when none == %{} ->
        []

      ids ->
        got = from r in Inbox.Row, where: r.message_id in ^Map.keys(ids), select: r.message_id
        got |> Repo.all() |> Enum.map(&ids[&1])
    end
  end

  @doc "The newest session of `target`, which `Ontic.Watches.Deliver.to_session/4` wakes or resumes."
  @spec newest_session(target()) :: String.t() | nil
  def newest_session({:worker, ref}) do
    Repo.one(from w in Worker, where: w.ticket_ref == ^ref, select: w.session_id) ||
      newest(from s in Session, where: s.kind == :worker and s.ticket_ref == ^ref)
  end

  def newest_session({:thread, id}), do: newest(from s in Session, where: s.thread_id == ^id)

  def newest_session({:agent, id}),
    do:
      newest(
        from s in Session, where: s.kind == :chat and s.agent_id == ^id and is_nil(s.thread_id)
      )

  defp newest(query) do
    query
    |> order_by([s], desc: s.inserted_at, desc: s.updated_at)
    |> limit(1)
    |> select([s], s.id)
    |> Repo.one()
  end

  @doc """
  Whether the PR of `watch` is `worker`'s own: its repo, and its PR number, or its branch
  while it has no number yet.
  """
  @spec own_pr?(Worker.t(), Watch.t()) :: boolean()
  def own_pr?(%Worker{pr_number: own, ticket_ref: ref} = worker, %Watch{} = watch) do
    mine? =
      if own, do: own == watch.pr_number, else: get_in(watch.details || %{}, ["head_ref"]) == ref

    mine? and watch.repo_slug in worker_own_repos(worker)
  end

  @doc """
  Moves worker `ref`'s track to Merged when watch `watch`'s PR is the
  worker's own PR (`own_pr?/2`). The merge of any other PR it
  watches says nothing about the worker. A
  thread bound to a worktree settles quietly when a watched PR in its
  project's repo merges and no hold waits on the owner there
  (`Ontic.Threads.settle_quietly/1`), which tells every rail. The merge's own wake
  reached the thread before this, so it stays settled.
  """
  @spec merged!(Watch.t(), DateTime.t()) :: :ok
  def merged!(%Watch{target_kind: :worker, target_ref: ref, pr_number: n} = watch, now) do
    {:ok, _} =
      Repo.transaction(fn ->
        case Repo.one(from w in Worker, where: w.ticket_ref == ^ref, lock: "FOR UPDATE") do
          %Worker{} = worker ->
            if own_pr?(worker, watch),
              do: Workers.apply_moves(ref, [{:stage, :merged}, :merged, {:pr, n}], now)

          nil ->
            :ok
        end
      end)

    :ok
  end

  def merged!(%Watch{target_kind: :thread, target_ref: id, repo_slug: slug} = watch, _now) do
    head_ref = get_in(watch.details || %{}, ["head_ref"])

    with %Thread{worktree_state: :ready, settled_at: nil, archived_at: nil} = thread <-
           Threads.get(id),
         true <- is_binary(slug) and slug in project_repo(thread.project_id),
         true <- thread_branch_matches?(thread.worktree_branch, head_ref),
         false <- Ontic.Agents.Presence.open?({:thread, thread.id}) do
      {:ok, _thread} = Threads.settle_quietly(thread)
    end

    :ok
  end

  def merged!(%Watch{}, _now), do: :ok

  defp thread_branch_matches?(branch, head_ref)
       when is_binary(branch) and branch != "" and is_binary(head_ref) and head_ref != "" do
    branch == head_ref
  end

  defp thread_branch_matches?(_branch, _head_ref), do: true
end
