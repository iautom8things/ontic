defmodule Ontic.Runtime.Asks do
  @moduledoc """
  Settles the open ask and question holds of sessions that ended or that
  Recovery found at boot (ontic.runtime.floor.ask_settles_on_end): each
  pending ask or question of the
  session is withdrawn with the receipt "The session ended before you
  answered; nothing ran.", its pending item settles with the same receipt
  and offers nothing more, and none of the held calls runs. One ledger
  change covers them all.

  It also answers a session's waiting asks from the gate when the owner picks
  Run free for it (`gate_answer/2`, ontic.runtime.floor.live_permission), and settles the
  tool holds that Run free lets run (`run_free/1`).

  C3 opens ask holds; this module only closes them.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [json_text: 2, overlaps: 2]

  alias Ontic.{Holds, Ledger, Pending, Repo}
  alias Ontic.Agents.Presence
  alias Ontic.Holds.Hold
  alias Ontic.Ops.{Cmd, Health, ShipReceipt}
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.{Normalize, Rows}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @receipt "The session ended before you answered; nothing ran."
  @allowed "Allowed when you switched to Run free."
  @let_run "Run free let it run."
  # What the ledger's secret screen leaves in place of a secret (Ontic.Secrets).
  @redacted "[redacted]"
  @adhoc_ship_sha_re ~r/\Aadhoc-ship-([0-9a-f]{7,40})(?:-|\z)/i
  @ship_title_re ~r/\b(?:ship|deploy|release)\b/i
  @ship_hold_re ~r/\b(?:ship|shipped|shipping|deploy|deployed|deploying|deployment|release|promote|promotion|rollback|rollout|live)\b/i
  @uuid_re ~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/i
  @hex_sha_re ~r/\b([0-9a-f]{7,40})\b/i
  @sha_re ~r/\A[0-9a-f]{7,40}\z/

  @doc "The receipt a settled ask carries."
  @spec receipt() :: String.t()
  def receipt, do: @receipt

  @doc "Settles every open ask and question of `session_ids`. Returns the holds it settled."
  @spec settle([String.t()]) :: [Hold.t()]
  @spec settle([String.t()], keyword()) :: [Hold.t()]
  def settle(session_ids, opts \\ [])
  def settle([], _opts), do: []

  def settle(session_ids, opts) do
    # Never withdraw soft_limit holds on session end/recovery: they carry
    # pending limit approvals rather than ephemeral harness tool requests.
    query =
      from h in Hold,
        where:
          h.session_id in ^session_ids and h.kind in [:ask, :question] and
            fragment("?->>'soft_limit' IS NULL", h.payload)

    with_pending(query, fn holds ->
      reason = "Settled #{refs(holds)}: the session ended"
      withdraw_locked(holds, reason, @receipt, opts)
    end)
  end

  @doc "Withdraws pending messages when either participant ends. Boot also clears old requests."
  def withdraw_messages(session_id, opts \\ []) do
    query = from h in Hold, where: h.kind == :cross_domain and h.status == :pending

    query =
      case session_id do
        :boot ->
          from h in query,
            join: s in Ontic.Sessions.Session,
            on:
              (s.id == h.session_id and (s.end_reason != :idle or not is_nil(h.digest))) or
                type(s.id, :string) == fragment("?->>'target_session_id'", h.payload),
            where: s.status == :ended,
            select: h.id

        id ->
          sender_idle? =
            match?(
              %{status: :ended, end_reason: :idle},
              Repo.one(
                from s in Ontic.Sessions.Session,
                  where: s.id == ^id,
                  select: %{status: s.status, end_reason: s.end_reason}
              )
            )

          if sender_idle? do
            from h in query,
              where:
                fragment("?->>'target_session_id'", h.payload) == ^id or
                  (h.session_id == ^id and not is_nil(h.digest)),
              select: h.id
          else
            from h in query,
              where: h.session_id == ^id or fragment("?->>'target_session_id'", h.payload) == ^id,
              select: h.id
          end
      end

    with_pending(from(h in Hold, where: h.id in subquery(query)), fn holds ->
      receipt = "A session ended before approval. Nothing was sent."
      withdraw_locked(holds, "Withdrew #{refs(holds)} because a session ended", receipt, opts)
    end)
  end

  @doc "Withdraws the pending holds on commands in the terminal `id`. Returns them."
  @spec withdraw_terminal(Ecto.UUID.t(), String.t()) :: [Hold.t()]
  def withdraw_terminal(id, receipt) do
    query = from h in Hold, where: h.kind == :tool and json_text(h.payload, "terminal") == ^id

    with_pending(query, fn holds ->
      withdraw_locked(holds, "Withdrew #{refs(holds)}: the terminal ended", receipt, [])
    end)
  end

  @doc false
  def withdraw(session_id, request_ids, receipt) do
    ids = Enum.map(request_ids, &to_string/1)

    query =
      from h in Hold,
        where:
          h.session_id == ^session_id and h.kind in [:ask, :question] and
            json_text(h.payload, "request_id") in ^ids

    with_pending(query, fn holds ->
      reason = "Withdrew #{refs(holds)}: the turn ended"
      withdraw_locked(holds, reason, receipt, [])
    end)
  end

  @doc """
  Withdraws pending `:decision_ask` holds from Ontic ship workers or sessions
  whose target commit SHA is already live in the currently serving release
  (equal to, a prefix of, or an ancestor of the serving release SHA).

  Strictly scoped to `kind: :decision_ask, status: :pending`. Never touches
  `:tool`, `:draft`, `:field_change`, `:cross_domain`, `:ask`, `:question`,
  or `:routine_proposal` holds (ontic.runtime.floor.hold_lifecycle).

  Options:

    * `:serving_sha` - currently serving release SHA (defaults to `"full_sha"`
      or `"sha"` from `Ontic.Ops.Health.release([])`; ignored when nil, empty,
      `"dev"`, or `"unknown"`).
    * `:repo_dir` - Ontic checkout path (defaults to `"checkout"` from
      `Ontic.Ops.Health.release([])`).
    * `:ancestor_fn` - `(repo_dir, target_sha, serving_sha) -> boolean()`
      predicate confirming git ancestry (defaults to `git -C <repo_dir>
      merge-base --is-ancestor <target_sha> <serving_sha>`).
    * `:attempts_fn` - optional lookup for `Ontic.Ops.ShipReceipt` attempts by
      `session_id` (arity 1) or all attempts (arity 0).
    * `:within` - optional enclosing `Ontic.Ledger.Change` to join.

  Returns the withdrawn holds.
  """
  @spec withdraw_superseded_ship_holds(keyword()) :: [Hold.t()]
  def withdraw_superseded_ship_holds(opts \\ []) do
    {serving_sha, release} = resolve_serving_sha(opts)

    if is_nil(serving_sha) do
      []
    else
      pending =
        Repo.all(
          from h in Hold,
            where: h.kind == :decision_ask and h.status == :pending and is_nil(h.answer_at),
            order_by: [asc: h.inserted_at]
        )

      if pending == [] do
        []
      else
        do_withdraw_superseded_ship_holds(pending, serving_sha, release, opts)
      end
    end
  end

  defp do_withdraw_superseded_ship_holds(pending, serving_sha, release, opts) do
    repo_dir = resolve_repo_dir(opts, release)
    ancestor_fn = Keyword.get(opts, :ancestor_fn, &default_ancestor?/3)

    {sessions_by_id, workers_by_session_id, workers_by_ref} = load_ship_context(pending)

    {resolved_by_worker, unresolved} =
      Enum.reduce(pending, {%{}, []}, fn hold, {resolved, rest} ->
        worker = worker_for_hold(hold, workers_by_session_id, workers_by_ref, sessions_by_id)

        case worker && ontic_worker?(worker, repo_dir) && ship_worker_target_sha(hold, worker) do
          sha when is_binary(sha) ->
            {Map.put(resolved, hold.id, sha), rest}

          _ ->
            {resolved, [{hold, worker} | rest]}
        end
      end)

    candidates = resolve_via_attempts(Enum.reverse(unresolved), resolved_by_worker, opts)

    {matched, _cache} =
      Enum.reduce(pending, {%{}, %{}}, fn hold, {acc, cache} ->
        case Map.fetch(candidates, hold.id) do
          {:ok, target_sha} ->
            case live_in_release?(target_sha, serving_sha, repo_dir, ancestor_fn, cache) do
              {true, next_cache} -> {Map.put(acc, hold.id, target_sha), next_cache}
              {false, next_cache} -> {acc, next_cache}
            end

          :error ->
            {acc, cache}
        end
      end)

    if map_size(matched) == 0 do
      []
    else
      ids = Map.keys(matched)
      short_serving = short_sha(serving_sha)

      query =
        from h in Hold, where: h.id in ^ids and h.kind == :decision_ask and is_nil(h.answer_at)

      withdrawn =
        with_pending(query, fn holds ->
          label = if length(holds) == 1, do: "hold", else: "holds"
          reason = "Withdrew superseded ship #{label} #{refs(holds)}: live in #{short_serving}"

          {:ok, {_change, settled}} =
            Ledger.transact(
              {:system, :deploy},
              reason,
              fn change ->
                {:ok,
                 Enum.map(holds, fn hold ->
                   short_target = matched |> Map.fetch!(hold.id) |> short_sha()
                   receipt = "Superseded: #{short_target} is already live in #{short_serving}."
                   close!(change, hold, :withdrawn, receipt)
                 end)}
              end,
              Keyword.take(opts, [:within])
            )

          settled
        end)

      announce_withdrawn(withdrawn, sessions_by_id)
      withdrawn
    end
  end

  defp resolve_serving_sha(opts) do
    if Keyword.has_key?(opts, :serving_sha) do
      {normalize_sha(Keyword.get(opts, :serving_sha)), nil}
    else
      release = Health.release([])
      {normalize_sha(release["full_sha"]) || normalize_sha(release["sha"]), release}
    end
  end

  defp resolve_repo_dir(opts, release) do
    if Keyword.has_key?(opts, :repo_dir) do
      normalize_dir(Keyword.get(opts, :repo_dir))
    else
      rel = release || Health.release([])
      normalize_dir(rel["checkout"])
    end
  end

  defp normalize_sha(sha) when is_binary(sha) do
    trimmed = String.trim(sha)

    if trimmed in ["", "dev", "unknown"] do
      nil
    else
      lowered = String.downcase(trimmed)
      if Regex.match?(@sha_re, lowered), do: lowered, else: nil
    end
  end

  defp normalize_sha(_), do: nil

  defp normalize_dir(dir) when is_binary(dir) do
    case String.trim(dir) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_dir(_), do: nil

  defp load_ship_context(pending) do
    session_ids =
      pending
      |> Enum.map(& &1.session_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    sessions_by_id =
      if session_ids == [] do
        %{}
      else
        Repo.all(from s in Session, where: s.id in ^session_ids)
        |> Map.new(&{&1.id, &1})
      end

    ticket_refs =
      sessions_by_id
      |> Map.values()
      |> Enum.flat_map(fn
        %Session{kind: :worker, ticket_ref: ref} when is_binary(ref) and ref != "" -> [ref]
        _ -> []
      end)
      |> Enum.uniq()

    workers =
      cond do
        session_ids == [] and ticket_refs == [] ->
          []

        session_ids == [] ->
          Repo.all(from w in Worker, where: w.ticket_ref in ^ticket_refs)

        ticket_refs == [] ->
          Repo.all(
            from w in Worker,
              where:
                w.session_id in ^session_ids or
                  overlaps(w.session_ids, type(^session_ids, {:array, Ecto.UUID}))
          )

        true ->
          Repo.all(
            from w in Worker,
              where:
                w.session_id in ^session_ids or
                  overlaps(w.session_ids, type(^session_ids, {:array, Ecto.UUID})) or
                  w.ticket_ref in ^ticket_refs
          )
      end

    workers_by_session_id =
      Enum.reduce(workers, %{}, fn worker, acc ->
        ids =
          [worker.session_id | List.wrap(worker.session_ids)]
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        Enum.reduce(ids, acc, fn sid, inner -> Map.put_new(inner, sid, worker) end)
      end)

    workers_by_ref = Map.new(workers, &{&1.ticket_ref, &1})
    {sessions_by_id, workers_by_session_id, workers_by_ref}
  end

  defp worker_for_hold(%Hold{session_id: nil}, _by_sid, _by_ref, _sessions), do: nil

  defp worker_for_hold(%Hold{session_id: sid}, by_sid, by_ref, sessions) do
    case Map.get(by_sid, sid) do
      %Worker{} = worker ->
        worker

      nil ->
        case Map.get(sessions, sid) do
          %Session{kind: :worker, ticket_ref: ref} when is_binary(ref) -> Map.get(by_ref, ref)
          _ -> nil
        end
    end
  end

  defp ontic_worker?(%Worker{} = worker, repo_dir) do
    has_repo_dir? = is_binary(repo_dir) and repo_dir != ""
    has_worker_repo? = is_binary(worker.repo) and worker.repo != ""
    has_worker_worktree? = is_binary(worker.worktree) and worker.worktree != ""

    cond do
      not has_repo_dir? ->
        true

      has_worker_repo? ->
        same_or_under_path?(worker.repo, repo_dir) or
          same_or_under_path?(worker.worktree, repo_dir)

      has_worker_worktree? ->
        same_or_under_path?(worker.worktree, repo_dir)

      true ->
        true
    end
  end

  defp same_or_under_path?(path, root)
       when is_binary(path) and path != "" and is_binary(root) and root != "" do
    expanded_path = normalize_path(path)
    expanded_root = normalize_path(root)

    expanded_path == expanded_root or
      String.starts_with?(expanded_path, String.trim_trailing(expanded_root, "/") <> "/")
  end

  defp same_or_under_path?(_, _), do: false

  defp normalize_path(path) do
    case Path.expand(path) do
      "/private/tmp" <> rest when rest == "" or binary_part(rest, 0, 1) == "/" ->
        "/tmp" <> rest

      "/private/var" <> rest when rest == "" or binary_part(rest, 0, 1) == "/" ->
        "/var" <> rest

      expanded ->
        expanded
    end
  end

  defp ship_worker_target_sha(%Hold{} = hold, %Worker{} = worker) do
    ref = worker.ticket_ref || ""
    title = worker.title || ""

    case Regex.run(@adhoc_ship_sha_re, ref) do
      [_, sha] ->
        String.downcase(sha)

      nil ->
        if ship_worker?(worker) do
          payload = hold.payload || %{}

          [title, hold.target, payload["topic"], payload["question"]]
          |> Enum.find_value(&extract_sha_from_text/1)
        else
          nil
        end
    end
  end

  defp ship_worker?(%Worker{} = worker) do
    ref = worker.ticket_ref || ""
    title = worker.title || ""
    String.starts_with?(ref, "adhoc-ship-") or Regex.match?(@ship_title_re, title)
  end

  defp ship_worker?(_), do: false

  defp extract_sha_from_text(text) when is_binary(text) and text != "" do
    cleaned = Regex.replace(@uuid_re, text, " ")

    @hex_sha_re
    |> Regex.scan(cleaned)
    |> Enum.find_value(fn [_, candidate] ->
      if Regex.match?(~r/[0-9]/, candidate), do: String.downcase(candidate), else: nil
    end)
  end

  defp extract_sha_from_text(_), do: nil

  defp resolve_via_attempts([], resolved, _opts), do: resolved

  defp resolve_via_attempts(unresolved, resolved, opts) do
    unresolved_sids =
      unresolved
      |> Enum.map(fn {hold, _worker} -> hold.session_id end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if unresolved_sids == [] do
      resolved
    else
      attempts_by_session = load_attempts_by_session(unresolved_sids, opts)

      Enum.reduce(unresolved, resolved, fn {hold, worker}, acc ->
        attempts = Map.get(attempts_by_session, hold.session_id, [])

        case attempt_target_sha(hold, worker, attempts) do
          sha when is_binary(sha) -> Map.put(acc, hold.id, sha)
          nil -> acc
        end
      end)
    end
  end

  defp load_attempts_by_session(session_ids, opts) do
    case Keyword.get(opts, :attempts_fn) do
      fun when is_function(fun, 1) ->
        Map.new(session_ids, fn sid ->
          attempts =
            sid
            |> fun.()
            |> List.wrap()
            |> Enum.filter(fn attempt ->
              is_map(attempt) and
                case Map.get(attempt, :caller_session) do
                  nil -> true
                  ^sid -> true
                  _ -> false
                end
            end)

          {sid, attempts}
        end)

      fun when is_function(fun, 0) ->
        group_attempts_for_sessions(List.wrap(fun.()), session_ids)

      nil ->
        group_attempts_for_sessions(safe_list_attempts(), session_ids)
    end
  end

  defp group_attempts_for_sessions(attempts, session_ids) do
    sid_set = MapSet.new(session_ids)

    attempts
    |> Enum.filter(fn attempt ->
      is_map(attempt) and MapSet.member?(sid_set, Map.get(attempt, :caller_session))
    end)
    |> Enum.group_by(&Map.get(&1, :caller_session))
  end

  defp safe_list_attempts do
    ShipReceipt.list_attempts()
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp attempt_target_sha(_hold, _worker, []), do: nil

  defp attempt_target_sha(%Hold{} = hold, worker, attempts) do
    if ship_worker?(worker) or ship_hold_text?(hold, attempts) do
      payload = hold.payload || %{}

      mentioned_sha =
        [hold.target, payload["topic"], payload["question"]]
        |> Enum.find_value(&extract_sha_from_text/1)

      if is_binary(mentioned_sha) do
        attempts
        |> Enum.find_value(fn attempt ->
          case attempt_sha(attempt) do
            sha when is_binary(sha) ->
              if sha_prefix_match?(sha, mentioned_sha), do: sha, else: nil

            _ ->
              nil
          end
        end)
      else
        Enum.find_value(attempts, &attempt_sha/1)
      end
    else
      nil
    end
  end

  defp attempt_sha(attempt) when is_map(attempt) do
    normalize_sha(Map.get(attempt, :target_sha)) ||
      normalize_sha(Map.get(attempt, :target_short_sha))
  end

  defp attempt_sha(_), do: nil

  defp ship_hold_text?(%Hold{} = hold, attempts) do
    payload = hold.payload || %{}
    texts = Enum.filter([hold.target, payload["topic"], payload["question"]], &is_binary/1)
    combined = Enum.join(texts, " ")

    Regex.match?(@ship_hold_re, combined) or
      Enum.any?(attempts, fn attempt ->
        tokens =
          [
            Map.get(attempt, :target_short_sha),
            Map.get(attempt, :target_sha),
            Map.get(attempt, :release),
            Map.get(attempt, :deploy_id)
          ]
          |> Enum.filter(&(is_binary(&1) and byte_size(&1) >= 7))

        Enum.any?(tokens, fn token ->
          String.contains?(String.downcase(combined), String.downcase(token))
        end)
      end)
  end

  defp live_in_release?(target_sha, serving_sha, repo_dir, ancestor_fn, cache) do
    cond do
      sha_prefix_match?(serving_sha, target_sha) ->
        {true, cache}

      is_binary(repo_dir) and repo_dir != "" ->
        case Map.fetch(cache, target_sha) do
          {:ok, result} ->
            {result, cache}

          :error ->
            result = ancestor_fn.(repo_dir, target_sha, serving_sha) == true
            {result, Map.put(cache, target_sha, result)}
        end

      true ->
        {false, cache}
    end
  end

  defp sha_prefix_match?(a, b)
       when is_binary(a) and is_binary(b) and byte_size(a) >= 7 and byte_size(b) >= 7 do
    a = String.downcase(a)
    b = String.downcase(b)
    String.starts_with?(a, b) or String.starts_with?(b, a)
  end

  defp sha_prefix_match?(_, _), do: false

  defp default_ancestor?(repo_dir, target_sha, serving_sha)
       when is_binary(repo_dir) and repo_dir != "" and is_binary(target_sha) and
              is_binary(serving_sha) do
    case Cmd.run_leaf(
           "git",
           ["-C", repo_dir, "merge-base", "--is-ancestor", target_sha, serving_sha],
           timeout: 5_000,
           stderr_to_stdout: true
         ) do
      {:ok, {_out, 0}} -> true
      _ -> false
    end
  end

  defp default_ancestor?(_, _, _), do: false

  defp short_sha(sha), do: String.slice(sha, 0, 9)

  defp announce_withdrawn([], _sessions_by_id), do: :ok

  defp announce_withdrawn(withdrawn, sessions_by_id) do
    withdrawn
    |> Enum.map(& &1.session_id)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.each(fn sid ->
      if session = Map.get(sessions_by_id, sid) || Repo.get(Session, sid) do
        try do
          Presence.announce(session)
        rescue
          _ -> :ok
        catch
          :exit, _ -> :ok
        end
      end
    end)

    :ok
  end

  # Always lock holds in ID order before their pending items. A waiter
  # rechecks status after the winner commits and can skip the ledger entirely.
  defp with_pending(query, fun) do
    {:ok, result} =
      Repo.transaction(fn ->
        case Repo.all(
               from h in query, where: h.status == :pending, order_by: h.id, lock: "FOR UPDATE"
             ) do
          [] -> []
          holds -> fun.(Enum.sort_by(holds, & &1.n))
        end
      end)

    result
  end

  defp refs(holds), do: Enum.map_join(holds, ", ", & &1.ref)

  defp withdraw_locked(holds, reason, receipt, opts) do
    {:ok, {_change, settled}} =
      Ledger.transact(
        {:system, :runtime},
        reason,
        fn change ->
          {:ok, Enum.map(holds, &close!(change, &1, :withdrawn, receipt))}
        end,
        Keyword.take(opts, [:within])
      )

    settled
  end

  @doc """
  Answers the open asks of live session `session_id` for `request_ids` as a
  gate-answered session's requests are answered, once the owner picks Run free
  for it. Each call is classified again (`Ontic.Runtime.Gate.classify/2`)
  against the session's gate row. An allowed one settles as approved with
  "Allowed when you switched to Run free.", a denied one as denied with the
  gate's reason, and each pending item settles with its receipt and offers
  nothing more, in one ledger change. Run free has no shell floor, so a call
  the ask-first floor held then is allowed now (ontic.runtime.floor.run_free_no_floor).
  An ask whose stored call the secret screen redacted stays open for the owner,
  since its verdict cannot be read again, and so does any call the row's
  mode still holds. The call is read at the cwd stored with it, so a cwd the gate
  could not resolve stays unknown. Returns `[{request_id, :allow | :deny,
  note}]` for the answers the harness gets.
  """
  @spec gate_answer(String.t(), [term()]) :: [{term(), :allow | :deny, String.t() | nil}]
  def gate_answer(_session_id, []), do: []

  def gate_answer(session_id, request_ids) do
    row = Rows.get(session_id)
    ids = Enum.map(request_ids, &to_string/1)

    # Normalization may wait for filesystem lookups. Do that before locking.
    query =
      from h in Hold,
        where:
          h.session_id == ^session_id and h.kind == :ask and
            json_text(h.payload, "request_id") in ^ids

    verdicts =
      for hold <- Repo.all(from h in query, where: h.status == :pending),
          decision = verdict(hold, row),
          decision != :held,
          into: %{},
          do: {hold.id, decision}

    if map_size(verdicts) == 0 do
      []
    else
      with_pending(from(h in query, where: h.id in ^Map.keys(verdicts)), fn holds ->
        answered = Enum.map(holds, &{&1, Map.fetch!(verdicts, &1.id)})

        {:ok, _} =
          Ledger.transact({:system, :gate}, "Run free answered #{refs(holds)}", fn change ->
            {:ok, Enum.each(answered, &answer!(change, &1))}
          end)

        Enum.map(answered, fn
          {hold, :allow} -> {request_id(hold, request_ids), :allow, nil}
          {hold, {:deny, reason}} -> {request_id(hold, request_ids), :deny, reason}
        end)
      end)
    end
  end

  @doc """
  Settles the waiting tool holds of live session `session_id` that its gate would let run
  now, once the owner picks Run free for it (ontic.runtime.own_servers.run_free). Those are
  calls to local own servers alone: `Ontic.Runtime.Gate.allows_server?/2` asks
  `Gate.classify/2`, so a connector's stays with the owner. The agent was told to wait, so a
  job tells it to go on, after this process is free to take the message. Returns the
  holds it settled.
  """
  @spec run_free(String.t()) :: [Hold.t()]
  def run_free(session_id) do
    query =
      from h in Hold,
        where:
          h.session_id == ^session_id and h.kind == :tool and
            not is_nil(json_text(h.payload, "own_server"))

    ids =
      for %{} = row <- [Rows.get(session_id)],
          hold <- Repo.all(from h in query, where: h.status == :pending),
          Gate.allows_server?(Holds.thread_server(hold), row),
          do: hold.id

    if ids == [],
      do: [],
      else: with_pending(from(h in query, where: h.id in ^ids), &let_run/1)
  end

  # The call runs by the mode, not by an approval, so none is left to spend.
  defp let_run(holds) do
    {:ok, {_change, settled}} =
      Ledger.transact({:system, :gate}, "Run free let #{refs(holds)} run", fn change ->
        {:ok,
         for hold <- holds do
           hold = close!(change, hold, :approved, @let_run, used_at: DateTime.utc_now())

           {:ok, _job} =
             Oban.insert(
               Holds.Notify.new(%{
                 session_id: hold.session_id,
                 text: Holds.message(hold, :approved, nil),
                 via: "hold decision",
                 message_id: "hold-decision:" <> hold.id
               })
             )

           hold
         end}
      end)

    settled
  end

  defp verdict(_hold, nil), do: :held

  defp verdict(%Hold{payload: payload} = hold, row) do
    if String.contains?(Jason.encode!(payload), @redacted) do
      :held
    else
      raw = %{
        tool: hold.tool,
        input: payload["input"] || %{},
        command: payload["command"],
        tool_use_id: payload["tool_use_id"],
        cwd: payload["cwd"]
      }

      # The call is read at the cwd the gate resolved when it asked, never
      # the session's.
      case raw |> Normalize.call(Map.put(row, :cwd, nil)) |> Gate.classify(row) do
        {:hold, _class} -> :held
        :allow -> :allow
        {:deny, _reason} = deny -> deny
      end
    end
  end

  defp answer!(change, {hold, verdict}) do
    {status, receipt} =
      case verdict do
        :allow -> {:approved, @allowed}
        {:deny, reason} -> {:denied, "Denied: #{reason}"}
      end

    close!(change, hold, status, receipt)
  end

  defp close!(change, hold, status, receipt, more \\ []) do
    if hold.kind == :cross_domain, do: Ontic.Messages.withdraw_remote(hold, receipt)

    updated =
      hold |> Ecto.Changeset.change([status: status, result: receipt] ++ more) |> Repo.update!()

    for item <- Pending.open_for(:hold, "hold_id", hold.id) do
      item
      |> Ecto.Changeset.change(offers: [])
      |> Repo.update!()
      |> then(&Pending.settle!(change, &1, receipt))
    end

    updated
  end

  # The request id as the harness gave it: the payload stores it as JSON,
  # and a harness may use an integer.
  defp request_id(hold, request_ids),
    do: Enum.find(request_ids, &(to_string(&1) == to_string(hold.payload["request_id"])))
end
