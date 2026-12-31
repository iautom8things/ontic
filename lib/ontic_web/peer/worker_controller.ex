defmodule OnticWeb.Peer.WorkerController do
  @moduledoc """
  `GET /peer/v1/operator/workers/:ticket_ref` - what the owner reads on a worker's card here
  beyond its row in the snapshot, for the card on their other machine
  (ontic.workers.linked_card): the state of its ticket, what its worktree setup said, the facts
  of More details and, once a quota or a login ended it, the logins it can run on.

  A link with one domain hears of nothing of the other: no login, no board, no hold that is not
  listed there, and the last folder of a path in place of the path.
  """
  use OnticWeb, :controller

  alias Ontic.Domains
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{Act, Thread}
  alias OnticWeb.{WorkerCards, WorkerComponents}

  def show(conn, %{"ticket_ref" => ref}) do
    one = Scope.one(conn)

    case WorkerCards.for_thread(ref, one || :all) do
      nil ->
        conn |> put_status(404) |> json(%{error: "#{ref} has no worker any more."})

      view ->
        json(conn, %{
          "ticket" => view.ticket && view.ticket.fields,
          "setup_problem" => WorkerComponents.setup_problem(view.worker),
          "facts" => view |> WorkerComponents.facts() |> narrow(ref, one),
          "retry" => retry(view, one)
        })
    end
  end

  defp narrow(facts, _ref, nil), do: facts

  defp narrow(facts, ref, one) do
    unseen? = MapSet.member?(Scope.unseen(one), {:worker, ref})

    %{
      facts
      | board: board(facts.board, one),
        repo: facts.repo && Path.basename(facts.repo),
        worktree: facts.worktree && Path.basename(facts.worktree),
        waiting: if(unseen?, do: [], else: facts.waiting),
        # What GitHub refused can name an account.
        watch: facts.watch && %{facts.watch | error: nil}
    }
  end

  defp board(nil, _one), do: nil

  defp board(name, one) do
    board = Ontic.Bw.Store.board(name)
    if board && board[:domain] == one, do: Path.basename(name)
  end

  defp retry(%{state: :ended_early, session: %{end_reason: reason}} = view, one)
       when reason in [:quota, :login_expired] do
    thread = %Thread{project: view.project, kind: :worker, slug: view.id}
    %{allowed: allowed, refused: refused} = Thread.retry(thread, view.session)

    rows =
      &for row <- &1, Domains.shown?(one, {row.harness, row.profile}), do: Act.retry_json(row)

    %{"allowed" => rows.(allowed), "refused" => rows.(refused)}
  end

  defp retry(_view, _one), do: nil
end
