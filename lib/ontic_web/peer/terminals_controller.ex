defmodule OnticWeb.Peer.TerminalsController do
  @moduledoc """
  The terminals of a thread, an agent's own chat or a worker here for the owner on a linked machine (ontic.terminals.linked), behind
  the operator key and the switch of the link, `Ontic.Instances.may_terminal_here?/1`. Whoever
  holds that key types commands here as the owner, so the switch is asked on every request.
  `Ontic.Terminals.Linked` is the other side.

  `GET /peer/v1/operator/terminals` lists those of all conversations in the domains that the link
  serves (`OnticWeb.TerminalList`).

  Below `/peer/v1/operator/threads/:slug/terminals`:

    * `GET` lists them, and `POST` opens one in the folder of the thread, or with `again` in the
      place of an ended one. The folder is never the asking machine's to say.
    * `POST /code` puts the code of a message (`text`, `lang`) beside the terminal they are `at`, else
      beside another one that is theirs or a new one. With `now` it runs at once where it may
      (`Ontic.Terminals.Command`), else it waits there until they run it. The answer has the `run`, and
      whether it `ran`. The thread's stream says how it ended.
    * `POST /:id/close`, `/:id/share` (`access`) and `/:id/open_native` act on one.
    * `GET /:id/ws` is its WebSocket, which speaks as `OnticWeb.TerminalSocket` does and closes
      when the link may no longer have it (`OnticWeb.Peer.LinkedSocket`).

  A refusal has a `reason`, one of `Ontic.Terminals.Linked.reasons/0`, beside the words.
  """
  use OnticWeb, :controller

  alias Ontic.Terminals
  alias Ontic.Terminals.{Command, Fence, Linked, Terminal}
  alias OnticWeb.Peer.{LinkedSocket, Scope}
  alias OnticWeb.{TerminalList, TerminalSocket}
  alias OnticWeb.ThreadLive.Thread

  # As the page's own socket, and a page says something every 30 seconds.
  @socket [timeout: 60_000, max_frame_size: 1_048_576, compress: false]

  @statuses %{
    not_allowed: 403,
    no_such_terminal: 404,
    full: 409,
    unavailable: 409,
    no_folder: 409,
    no_app: 409
  }

  def all(conn, _params) do
    if Terminals.for_link?(conn.assigns.peer_name),
      do: json(conn, %{terminals: TerminalList.answer(conn)}),
      else: refuse(conn, :not_allowed)
  end

  def index(conn, params) do
    with_thread(conn, params, fn thread ->
      json(conn, %{
        terminals:
          for(
            terminal <- thread |> Thread.conversation() |> Terminals.shown(),
            Scope.terminal?(conn, terminal),
            do: Linked.wire(terminal)
          )
      })
    end)
  end

  def create(conn, params) do
    with_thread(conn, params, fn thread ->
      with {:ok, like} <- again(conn, thread, params["again"]),
           title = (like && like.title) || next_title(thread),
           {:ok, terminal} <- open(thread, like, title, :human, params) do
        if like, do: Terminals.forget(like)
        json(conn, %{terminal: Linked.wire(terminal)})
      else
        {:error, why} -> refuse(conn, why)
      end
    end)
  end

  def code(conn, %{"text" => text, "lang" => lang} = params)
      when is_binary(text) and is_binary(lang) do
    with_thread(conn, params, fn thread ->
      with {:ok, command} <- Fence.command(text, lang),
           {:ok, terminal} <- for_code(conn, thread, command, params),
           {ran, run} when is_binary(run) <- sent(terminal, command, params["now"] == true) do
        json(conn, %{terminal: Linked.wire(terminal), run: run, ran: ran == :ran})
      else
        :error -> refuse(conn, "That code is no command for a terminal.")
        {:error, why} -> refuse(conn, why)
      end
    end)
  end

  defp sent(terminal, command, now?) do
    case Command.send(terminal, command, now?) do
      {:ran, run} -> {:ran, run}
      {:waits, {:ok, run}} -> {:waits, run}
      {:waits, no} -> no
    end
  end

  defp for_code(conn, thread, command, params) do
    seen =
      thread
      |> Thread.conversation()
      |> Terminals.list()
      |> Enum.filter(&Scope.terminal?(conn, &1))

    case Terminals.theirs(seen, params["at"]) do
      nil -> open(thread, nil, Fence.title(command), :run_in_terminal, params)
      terminal -> {:ok, terminal}
    end
  end

  # The size is that of the page over there.
  defp open(thread, like, title, origin, params) do
    with {:ok, domain, place} <- Thread.terminal_place(thread, Thread.last_session(thread)) do
      attrs = %{
        origin: origin,
        cwd: (like && like.cwd) || place.cwd,
        project_id: place.project_id,
        title: title,
        size: Terminals.size(params["cols"], params["rows"])
      }

      Terminals.create(Thread.conversation(thread), domain, attrs)
    end
  end

  def act(conn, %{"act" => act} = params) do
    with_terminal(conn, params, fn terminal ->
      case act(act, terminal, params) do
        :ok -> json(conn, %{done: true})
        {:error, why} -> refuse(conn, why)
      end
    end)
  end

  defp act("close", %{closed_at: nil} = terminal, _params), do: Terminals.close(terminal)
  defp act("close", ended, _params), do: Terminals.forget(ended)

  # One that an agent opened is the agent's to type in, and has no such choice.
  defp act("share", %{closed_at: nil, access: now} = terminal, %{"access" => access})
       when now != :type and access in ["private", "read"],
       do: Terminals.share(terminal, String.to_existing_atom(access))

  defp act("open_native", %{closed_at: nil} = terminal, _params) do
    if Terminals.native?(terminal),
      do: Terminals.open_native(terminal),
      else: {:error, :no_app}
  end

  defp act(_act, _terminal, _params), do: {:error, "This terminal does not take that."}

  def ws(conn, %{"slug" => slug} = params) do
    with_terminal(conn, params, fn terminal ->
      case WebSockAdapter.UpgradeValidation.validate_upgrade(conn) do
        :ok ->
          link = %{
            assigns: Map.take(conn.assigns, ~w(opened peer_domains peer_name peer_shares)a)
          }

          still? = fn -> still?(link, slug) end

          conn
          |> LinkedSocket.upgrade(
            TerminalSocket,
            TerminalSocket.linked(terminal),
            still?,
            @socket
          )
          |> halt()

        {:error, _words} ->
          conn |> put_status(400) |> json(%{error: "This address takes a WebSocket."})
      end
    end)
  end

  defp still?(link, slug) do
    thread = Terminals.for_link?(link.assigns.peer_name) && Thread.load(slug)
    !!thread and Scope.still?(link, thread)
  end

  defp with_thread(conn, %{"slug" => slug}, answer) do
    with true <- Terminals.for_link?(conn.assigns.peer_name),
         %Thread{} = thread <- Thread.load(slug),
         "" <> _ <- Thread.conversation(thread),
         true <- Scope.shared?(conn, Scope.thread_domain(thread)) do
      answer.(thread)
    else
      false -> refuse(conn, :not_allowed)
      _none_or_helper -> refuse(conn, :no_such_terminal)
    end
  end

  defp with_terminal(conn, %{"id" => id} = params, answer) do
    with_thread(conn, params, fn thread ->
      case one(conn, thread, id) do
        nil -> refuse(conn, :no_such_terminal)
        terminal -> answer.(terminal)
      end
    end)
  end

  # The thread's alone, so an id of another thread finds nothing.
  defp one(conn, thread, id) do
    terminal = thread |> Thread.conversation() |> Terminals.one(id)
    if terminal && Scope.terminal?(conn, terminal), do: terminal
  end

  defp again(_conn, _thread, nil), do: {:ok, nil}

  defp again(conn, thread, id) do
    case one(conn, thread, id) do
      %Terminal{closed_at: %{}} = ended -> {:ok, ended}
      _open_or_gone -> {:error, :no_such_terminal}
    end
  end

  defp next_title(thread),
    do: thread |> Thread.conversation() |> Terminals.list() |> Terminals.next_title()

  defp refuse(conn, :gone), do: refuse(conn, :no_such_terminal)

  # As words, so that an older Ontic on the other side shows them too.
  defp refuse(conn, {:stopped, why}),
    do: refuse(conn, Terminals.Setup.stopped_words(Ontic.Instances.name(), why))

  defp refuse(conn, reason) when is_map_key(@statuses, reason),
    do: conn |> put_status(@statuses[reason]) |> json(%{reason: reason, error: words(reason)})

  defp refuse(conn, "" <> _ = words), do: conn |> put_status(422) |> json(%{error: words})

  defp refuse(conn, _why),
    do: conn |> put_status(422) |> json(%{error: "The terminal there did not take that."})

  defp words(:not_allowed), do: "Terminals here are not allowed for your machine."
  defp words(:no_such_terminal), do: "There is no such terminal here."
  defp words(:full), do: "This thread has #{Terminals.most()} terminals. End one to open another."
  defp words(:unavailable), do: "This machine has no terminal program that Ontic can use."
  defp words(:no_folder), do: "The folder of this thread is not there."
  defp words(:no_app), do: "No app that shows this terminal is connected here."
end
