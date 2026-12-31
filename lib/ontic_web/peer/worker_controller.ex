defmodule OnticWeb.Peer.WorkerController do
  @moduledoc """
  `GET /peer/v1/operator/workers/:ticket_ref` - what the owner reads on a worker's card here
  beyond its row in the snapshot, for the card on their other machine
  (ontic.workers.linked_card): the state of its ticket, what its worktree setup said, the facts
  of More details and, once a quota or a login ended it, the logins it can run on.

  `GET .../peek` answers what Peek shows of it (`OnticWeb.Components.WorkerPeekDrawer.json/1`), read
  only while Peek is open there.

  A link with one domain hears of nothing of the other: no login, no board, no hold that is not
  listed there, and the last folder of a path in place of the path.
  """
  use OnticWeb, :controller

  alias Ontic.Domains
  alias Ontic.Projects.Shared
  alias OnticWeb.Components.WorkerPeekDrawer
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{Act, Thread}
  alias OnticWeb.{WorkerCards, WorkerComponents}

  # A full path in a text, but not the one of a web address.
  @path ~r{(?<![\w./-])(?!//)~?/(?:[^\s"'`()/:,;]+/)+([^\s"'`()/:,;]+)/?}

  def show(conn, %{"ticket_ref" => ref}) do
    one = Scope.one(conn)
    # A worker of an opened project is of the other domain.
    focus = if conn.assigns[:opened], do: :all, else: one || :all

    case WorkerCards.for_thread(ref, focus) do
      nil ->
        conn |> put_status(404) |> json(%{error: "#{ref} has no worker any more."})

      view ->
        json(conn, %{
          "ticket" => view.ticket && board?(view.worker.board, conn) && view.ticket.fields,
          "setup_problem" => view.worker |> WorkerComponents.setup_problem() |> cut(one),
          "facts" => view |> WorkerComponents.facts() |> narrow(ref, one, conn),
          "retry" => retry(view, one)
        })
    end
  end

  def peek(conn, %{"ticket_ref" => ref}) do
    case WorkerPeekDrawer.open(ref) do
      nil ->
        conn |> put_status(404) |> json(%{error: "#{ref} has no worker any more."})

      %{view: view} = peek ->
        one = Scope.one(conn)
        login = view[:session] || view.worker
        told = WorkerPeekDrawer.json(peek)
        told = %{told | "setup_problem" => cut(told["setup_problem"], one)}
        told = %{told | "last" => cut(told["last"], one)}

        # What a program wrote as it broke can name its login.
        json(
          conn,
          if(Domains.shown?(one, {login.harness, login.profile}),
            do: told,
            else: Map.drop(told, ["error", "stderr"])
          )
        )
    end
  end

  # Each full path in `text` as its last folder or file.
  defp cut(nil, _one), do: nil
  defp cut(text, nil), do: text

  defp cut(text, _one),
    do: Regex.replace(@path, text, "\\1")

  defp narrow(facts, _ref, nil, _conn), do: facts

  defp narrow(facts, ref, one, conn) do
    unseen? = MapSet.member?(Scope.unseen(one), {:worker, ref})

    %{
      facts
      | board: if(board?(facts.board, conn), do: Path.basename(facts.board)),
        repo: facts.repo && Path.basename(facts.repo),
        worktree: facts.worktree && Path.basename(facts.worktree),
        waiting: if(unseen?, do: [], else: facts.waiting),
        # What GitHub refused can name an account.
        watch: facts.watch && %{facts.watch | error: nil}
    }
  end

  # Whether the link sees the board of a worker: one of its domain, or of a project opened to it.
  # A link for both domains sees each, also one that is gone.
  defp board?(name, conn) do
    case Scope.wide_reach(conn) do
      nil -> true
      reach -> board_in?(name && Ontic.Bw.Store.board(name), reach)
    end
  end

  defp board_in?(nil, _reach), do: false

  defp board_in?(board, {:opened, only}),
    do: board[:domain] == only or board.path in Shared.board_paths(only)

  defp board_in?(board, only), do: board[:domain] == only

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
