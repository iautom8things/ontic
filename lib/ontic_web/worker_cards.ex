defmodule OnticWeb.WorkerCards do
  @moduledoc "Card data, clocks and actions shared by the fleet and worker threads."
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveView, only: [put_flash: 3, start_async: 3]
  alias Ontic.{Repo, Workers}
  alias Ontic.Bw.{Store, TicketKey}
  alias Ontic.Fleet.Reach
  alias Ontic.Projects.Project
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Workers.Worker
  alias OnticWeb.ThreadLive.Thread

  # A worker's domain for the focus: its project's, else the one its
  # session or its brief stored.
  def worker_domain(%{project: %{domain: domain}}), do: domain
  def worker_domain(%{session: %{domain: domain}}) when not is_nil(domain), do: domain
  def worker_domain(%{worker: worker}), do: worker.domain

  def visible?(view, focus), do: OnticWeb.DomainFocus.matches?(worker_domain(view), focus)

  def for_thread(ref, focus) do
    case Workers.for_thread(ref) do
      nil -> nil
      view -> if visible?(view, focus), do: List.first(prepare_cards([view], focus))
    end
  end

  def prepare_cards(cards, focus) do
    prs = cards |> Enum.map(& &1.id) |> Ontic.PrWatcher.for_workers()

    current =
      cards
      |> Enum.map(& &1.worker)
      |> Enum.filter(&(&1.board && Store.board(&1.board)))
      |> TicketKey.current_ids()

    plans = last_plans(cards)

    cards
    |> OnticWeb.ThreadGuard.attach_worker_holds()
    |> OnticWeb.ThreadGuard.attach_worker_runs()
    |> Enum.map(fn view ->
      view =
        Map.merge(view, %{pr: prs[view.id], plan: if(idle?(view), do: plans[view.session.id])})

      board = MapSet.member?(current, view.worker.ticket_key_id) && Store.board(view.worker.board)

      ticket =
        if board && OnticWeb.TicketComponents.visible_board?(board, focus) do
          id = view.worker.ticket_id || view.id
          summary = Store.get_summary(board.path, id)

          %{
            id: id,
            slug: board.slug,
            fields: summary && Map.take(summary, ["status", "priority"])
          }
        end

      Map.put(view, :ticket, ticket)
    end)
  end

  defp idle?(%{state: :idle, session: %{id: _}}), do: true
  defp idle?(_view), do: false

  @doc """
  The step list that the newest turn of each idle worker of `views` ended with, as
  `%{turn: seq, steps: steps}` by session. One that kept none has none here, also when a turn
  before it did.
  """
  @spec last_plans([map()]) :: %{String.t() => map()}
  def last_plans(views) do
    case for(view <- views, idle?(view), do: view.session.id) do
      [] -> %{}
      ids -> plans(ids)
    end
  end

  defp plans(ids) do
    newest =
      from t in Turn,
        where: t.session_id in ^ids,
        group_by: t.session_id,
        select: %{session_id: t.session_id, seq: max(t.seq)}

    turns =
      Repo.all(
        from t in Turn,
          join: n in subquery(newest),
          on: n.session_id == t.session_id and n.seq == t.seq,
          where: not is_nil(t.ended_at) and not is_nil(t.plan),
          select: map(t, [:session_id, :seq, :plan])
      )

    for turn <- turns,
        [_ | _] = steps <- [Ontic.Activity.plan_steps(%{"plan" => turn.plan})],
        into: %{},
        do: {turn.session_id, %{turn: turn.seq, steps: steps}}
  end

  def clock_targets(%{state: :running, session: session} = view),
    do: clock_target(view, session.started_at, "running")

  def clock_targets(%{state: :waiting, holds: [%{at: at} | _]} = view),
    do: clock_target(view, at, "waiting")

  def clock_targets(%{state: :waiting, session: session} = view),
    do: clock_target(view, session.updated_at, "waiting")

  def clock_targets(_view), do: []

  defp clock_target(_view, nil, _format), do: []

  defp clock_target(view, at, format) do
    id = "worker-" <> view.id
    binding = %{since: DateTime.to_iso8601(at), format: format}

    [
      Map.merge(binding, %{id: id <> "-state", selector: ":scope > b"}),
      Map.merge(binding, %{id: id, selector: ":scope > div > [data-lamp][aria-hidden=true] > b"})
    ]
  end

  def act(socket, action, ref, project, watch_id \\ nil)

  def act(socket, "stop", ref, project, _watch_id) do
    case Workers.stop(Workers.owner(project), ref) do
      {:ok, %{status: "stopped"}} ->
        put_flash(socket, :info, "#{ref} left the queue.")

      {:ok, _answer} ->
        put_flash(socket, :info, "Stopped #{ref}. Its worktree stays as it was.")

      {:error, message} ->
        put_flash(socket, :error, message)
    end
  end

  def act(socket, "dismiss", ref, project, _watch_id) do
    case Workers.dismiss(Workers.owner(project), ref) do
      {:ok, answer} ->
        put_flash(socket, :info, dismissed_flash(ref, answer))

      {:error, message} ->
        put_flash(socket, :error, message)
    end
  end

  # The page takes the answer to `{:worker_retry, ref}` with `retried/3`.
  def act(socket, "retry", ref, project, _watch_id) do
    start_async(socket, {:worker_retry, ref}, fn -> retry(Workers.owner(project), ref) end)
  end

  def act(socket, "watch_pr", ref, _project, _watch_id) do
    case Ontic.PrWatcher.watch_worker(ref) do
      {:ok, watch} ->
        put_flash(
          socket,
          :info,
          "Ontic watches PR ##{watch.pr_number} and wakes #{ref} if checks fail, changes are requested or it conflicts."
        )

      {:error, message} ->
        put_flash(socket, :error, message)
    end
  end

  def act(socket, "unwatch_pr", ref, _project, watch_id)
      when is_binary(watch_id) and watch_id != "" do
    case Ontic.PrWatcher.stop(watch_id) do
      {:ok, _watch} ->
        put_flash(socket, :info, "Ontic stopped watching #{ref}'s PR.")

      {:error, :not_found} ->
        put_flash(socket, :error, "That pull request watch was already stopped.")

      {:error, reason} ->
        put_flash(
          socket,
          :error,
          "Ontic still watches #{ref}'s PR. " <> Ontic.Reason.words(reason, "Ending a PR watch")
        )
    end
  end

  def act(socket, "unwatch_pr", ref, _project, _watch_id) do
    Ontic.PrWatcher.unwatch_worker(ref)

    put_flash(socket, :info, "Ontic stopped watching #{ref}'s PR.")
  end

  # A worker runs again where it ran, but never on the login that has no quota or no
  # sign-in left.
  defp retry(caller, ref) do
    case {Workers.get(ref), last_session(ref)} do
      {%Worker{}, %Session{end_reason: reason}} when reason in [:quota, :login_expired] ->
        retry_elsewhere(caller, ref, true)

      {%Worker{harness: harness, profile: profile}, _session} ->
        Workers.retry(caller, ref, harness: harness, profile: profile, stuck: true)

      {nil, _session} ->
        {:error, "#{ref} has no worker any more."}
    end
  end

  @doc """
  A Retry that names no pair: it runs on the pair this machine's own Retry
  offers first for the worker's last session (`Thread.retry/2`), one of the
  project's own domain before any other. The answer names it as `pair`. A link
  that serves `only` one domain gets a login of that one.
  """
  @spec retry_elsewhere(map(), String.t(), String.t() | true, atom()) ::
          {:ok, map()} | {:error, String.t()}
  def retry_elsewhere(caller, ref, stuck, only \\ nil) do
    with %Worker{} = worker <- Workers.get(ref),
         %Session{} = ended <- last_session(ref) do
      project = worker.project_id && Repo.get(Project, worker.project_id)

      %{allowed: pairs} =
        Thread.retry(%Thread{project: project, kind: :worker, slug: ref}, ended)

      case Enum.filter(pairs, &Ontic.Domains.shown?(only, {&1.harness, &1.profile})) do
        [pair | _] ->
          with {:ok, answer} <-
                 Workers.retry(caller, ref,
                   harness: pair.harness,
                   profile: pair.profile,
                   stuck: stuck
                 ),
               do: {:ok, Map.put(answer, :pair, pair.label)}

        [] ->
          {:error, "No profile is signed in here for #{ref}."}
      end
    else
      _none -> Workers.retry(caller, ref, stuck: stuck)
    end
  end

  defp last_session(ref) do
    Repo.one(
      from s in Session,
        where: s.kind == :worker and s.ticket_ref == ^ref and s.status == :ended,
        order_by: [desc: s.inserted_at],
        limit: 1
    )
  end

  @doc "What a Retry on this machine came to, as the page's flash."
  @spec retried(Phoenix.LiveView.Socket.t(), String.t(), {:ok, term()} | {:exit, term()}) ::
          Phoenix.LiveView.Socket.t()
  def retried(socket, ref, {:ok, {:ok, %{status: "queued", position: n} = answer}}),
    do: put_flash(socket, :info, "Queued #{ref}, #{ordinal(n)} in line. #{answer.message}")

  def retried(socket, ref, {:ok, {:ok, %{pair: pair}}}),
    do: put_flash(socket, :info, "Running #{ref} again on #{pair}.")

  def retried(socket, ref, {:ok, {:ok, _answer}}),
    do: put_flash(socket, :info, "Running #{ref} again.")

  def retried(socket, _ref, {:ok, {:error, message}}), do: put_flash(socket, :error, message)

  def retried(socket, ref, {:exit, _reason}),
    do: put_flash(socket, :error, "#{ref} did not start.")

  def operate(socket, name, action, ref) when action in ~w(stop retry start_now dismiss) do
    action = String.to_existing_atom(action)

    start_async(socket, {:remote, action, name, ref}, fn ->
      Ontic.Fleet.Remote.operate_worker(name, action, %{"ticket_ref" => ref})
    end)
  end

  def result(asked, answer, socket) do
    {kind, text} = outcome(asked, answer)
    {:noreply, put_flash(socket, kind, text)}
  end

  @doc "What a peer's worker action came to, as a flash's kind and words."
  @spec outcome({:remote, atom(), String.t(), String.t()}, {:ok, term()} | {:exit, term()}) ::
          {:info | :error, String.t()}
  def outcome({:remote, action, name, ref}, {:ok, {:ok, answer}}),
    do: {:info, remote_done(action, name, ref, answer)}

  def outcome({:remote, _action, name, _ref}, {:ok, {:error, reason}}),
    do: {:error, peer_error(reason, name)}

  def outcome({:remote, _action, name, _ref}, {:exit, _reason}),
    do: {:error, peer_error(:exit, name)}

  # What a peer's worker action did, in words.
  defp remote_done(:stop, name, ref, %{"status" => "stopped"}),
    do: "#{ref} left the queue on #{name}."

  defp remote_done(:stop, name, ref, _answer),
    do: "Stopped #{ref} on #{name}. Its worktree stays as it was."

  defp remote_done(:dismiss, name, ref, answer),
    do: dismissed("#{ref} on #{name}", answer["never_started"])

  defp remote_done(_action, name, ref, %{"status" => "queued", "position" => n} = answer),
    do: "Queued #{ref} on #{name}, #{ordinal(n)} in line. #{answer["message"]}"

  defp remote_done(_action, _name, _ref, %{"instance" => _other, "message" => message}),
    do: message

  defp remote_done(:retry, name, ref, %{"pair" => pair}),
    do: "Running #{ref} again on #{name}, on #{pair}."

  defp remote_done(:retry, name, ref, _answer), do: "Running #{ref} again on #{name}."
  defp remote_done(:start_now, name, ref, _answer), do: "Started #{ref} now on #{name}."

  @doc "What a Dismiss of `who` came to. A worker that never started has nothing to keep."
  @spec dismissed(String.t(), boolean() | nil) :: String.t()
  def dismissed(who, true), do: "Dismissed #{who}."
  def dismissed(who, _started), do: "Dismissed #{who}. Its worktree stays as it was."

  @doc "Toast for a local worker dismissal, carrying Undo only when nothing irreversible was cancelled."
  @spec dismissed_flash(String.t(), map()) :: String.t() | map()
  def dismissed_flash(ref, answer) do
    text = dismissed(ref, answer[:never_started])

    if answer[:reversible] == true,
      do: OnticWeb.Live.Shell.undo_flash(text, "shell_undismiss_worker", {:worker, ref}),
      else: text
  end

  def ordinal(1), do: "first"
  def ordinal(2), do: "second"
  def ordinal(3), do: "third"
  def ordinal(n), do: "number #{n}"

  @doc "What a failed call to the peer `name` reads, in words."
  @spec peer_error(term(), String.t()) :: String.t()
  def peer_error(:offline, name),
    do: Reach.why(name, "#{name} is out of reach.") <> " Try again when it is back."

  def peer_error(:timeout, name),
    do:
      "#{name} did not answer within 5 seconds. It may still be on it, and its card here updates when it is."

  def peer_error(:updating, name),
    do: "#{name} is updating to a newer release. Try again in a minute."

  def peer_error({:refused, text}, _name) when is_binary(text), do: text
  def peer_error(_reason, name), do: "#{name} changed nothing. Open #{name} to see why."
end
