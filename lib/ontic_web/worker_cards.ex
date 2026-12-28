defmodule OnticWeb.WorkerCards do
  @moduledoc "Card data, clocks and actions shared by the fleet and worker threads."
  import Phoenix.LiveView, only: [put_flash: 3, start_async: 3]
  alias Ontic.Workers
  alias Ontic.Bw.{Store, TicketKey}
  alias Ontic.Fleet.Reach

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

    cards
    |> OnticWeb.ThreadGuard.attach_worker_holds()
    |> OnticWeb.ThreadGuard.attach_worker_runs()
    |> Enum.map(fn view ->
      view = Map.put(view, :pr, prs[view.id])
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
        put_flash(socket, :info, dismissed(ref, answer[:never_started]))

      {:error, message} ->
        put_flash(socket, :error, message)
    end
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
        put_flash(socket, :error, "Could not stop watching #{ref}'s PR: #{inspect(reason)}")
    end
  end

  def act(socket, "unwatch_pr", ref, _project, _watch_id) do
    Ontic.PrWatcher.unwatch_worker(ref)

    put_flash(socket, :info, "Ontic stopped watching #{ref}'s PR.")
  end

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
