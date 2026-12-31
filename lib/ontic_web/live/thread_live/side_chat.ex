defmodule OnticWeb.ThreadLive.SideChat do
  @moduledoc """
  The thread page's half of a `/btw` side chat (ontic.web.threads.req.side_chat).
  `OnticWeb.ThreadLive` hands it `/btw` from the composer, the drawer's
  `side:` events and the side chat's `{:side_chat, id, view}` messages;
  `Ontic.Runtime.SideChat` holds the conversation. A side chat sits beside
  a project or standalone thread, keyed by its id, or a chat agent's
  canonical chat (the chief of staff's, a PM's), keyed by the
  agent's id. A worker and a helper take none. A linked thread's side chat runs on its
  machine: `OnticWeb.ThreadLive.Act` asks it there and the thread's stream carries its view.

  The page keeps the drawer's view in `side_chat`, an assign that exists
  only once a side chat shows (read with `view/1`), so a page that never
  opens one carries nothing for it. Opening a thread whose side chat still
  runs, after a reload or a phone lock, opens its drawer again; leaving
  the thread stops watching it, and with no page left it ends after a
  short grace.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]

  alias Ontic.Agents.Agent
  alias Ontic.Runtime.SideChat
  alias Ontic.Threads.Thread, as: ThreadRecord
  alias OnticWeb.ThreadLive.Remote

  @only_threads "Side chats do not open on worker or helper threads. Remove /btw to send here, or ask in an agent chat or project thread."
  @failed "The side chat could not start. Try again."
  @busy "The side chat is still answering. Ask again once it is done."

  @doc "The side chat view the page holds, or nil."
  @spec view(Phoenix.LiveView.Socket.t()) :: map() | nil
  def view(socket), do: Map.get(socket.assigns, :side_chat)

  @doc """
  `/btw <question>` from the composer under message id `mid`: asks it in
  the thread's side chat, starting one if none runs, opens the drawer and
  clears the composer. A bare `/btw` only opens the drawer.
  """
  @spec ask(Phoenix.LiveView.Socket.t(), String.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def ask(socket, question, mid) do
    case start(socket.assigns.thread, question, self()) do
      {:ok, view} ->
        socket
        |> assign(:side_chat, view)
        |> assign(:composer_error, nil)
        |> push_event("composer:sent", %{message_id: mid})

      {:error, why} ->
        assign(socket, :composer_error, why)
    end
  end

  @doc "Asks `question` beside `thread`, with `viewer` watching, or says why not."
  @spec start(map() | nil, String.t(), pid()) :: {:ok, SideChat.view()} | {:error, String.t()}
  def start(thread, question, viewer) do
    with %{} = target <- beside(thread),
         {:ok, view} <- SideChat.ask(target, question, viewer) do
      {:ok, view}
    else
      nil -> {:error, @only_threads}
      {:error, :busy} -> {:error, @busy}
      {:error, _reason} -> {:error, @failed}
    end
  end

  @doc """
  A side chat's view for a linked machine's page, without what Diagnose sends. A link that serves
  `only` one domain hears nothing of a login of `thread` that it does not serve.
  """
  @spec json(SideChat.view() | :closed, map(), atom()) :: map()
  def json(:closed, _thread, _only), do: %{"status" => "closed", "turns" => []}

  def json(view, thread, only),
    do: %{
      "thread_id" => view.thread_id,
      "status" => to_string(view.status),
      "error" => view.error && Remote.told(view.error, thread, only),
      "turns" =>
        for(
          turn <- view.turns,
          do: %{
            "id" => turn.id,
            "question" => turn.question,
            "answer" => turn.answer,
            "status" => to_string(turn.status)
          }
        )
    }

  @doc "What `json/3` said, as the drawer draws it, or nil once it closed."
  @spec from_json(map()) :: map() | nil
  def from_json(%{"status" => "closed"}), do: nil

  def from_json(json) do
    %{
      thread_id: json["thread_id"],
      status: one_of(json["status"], [:starting, :ready, :thinking, :error, :ended]),
      error: json["error"],
      failure: nil,
      turns:
        for(
          %{"id" => id} = turn <- json["turns"] || [],
          do: %{
            id: id,
            question: turn["question"] || "",
            answer: turn["answer"] || "",
            status: one_of(turn["status"], [:thinking, :done, :failed])
          }
        )
    }
  end

  defp one_of(word, allowed), do: Enum.find(allowed, hd(allowed), &(to_string(&1) == word))

  @doc """
  The drawer's events: a follow-up question, which clears the drawer's
  field once the side chat took it (`side:asked`), and Close.
  """
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("side:ask", %{"question" => question}, socket) when is_binary(question) do
    with %{} = target <- target(socket),
         question when question != "" <- String.trim(question),
         {:ok, view} <- SideChat.ask(target, question, self()) do
      {:noreply, socket |> assign(:side_chat, view) |> push_event("side:asked", %{})}
    else
      _nothing -> {:noreply, socket}
    end
  end

  def handle_event("side:close", _params, socket) do
    if target = target(socket), do: SideChat.close(target.id)
    {:noreply, forget(socket)}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @doc "A side chat's new view, or `:closed`, for the thread or chat the page shows."
  @spec handle_info({:side_chat, String.t(), map() | :closed}, Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_info({:side_chat, id, update}, socket) do
    case target(socket) do
      %{id: ^id} when update == :closed -> {:noreply, forget(socket)}
      %{id: ^id} -> {:noreply, assign(socket, :side_chat, update)}
      _other -> {:noreply, socket}
    end
  end

  @doc "Opens the drawer again when the side chat beside the page still runs. Reads no table."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    with %{id: id} <- target(socket),
         %{} = view <- SideChat.watch(id, self()) do
      assign(socket, :side_chat, view)
    else
      _none -> socket
    end
  end

  @doc "The page leaves the thread: it stops watching its side chat and drops the drawer."
  @spec leave(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def leave(socket) do
    if view(socket) do
      SideChat.unwatch(view(socket).thread_id, self())
      forget(socket)
    else
      socket
    end
  end

  defp forget(socket),
    do:
      if(Map.has_key?(socket.assigns, :side_chat),
        do: assign(socket, :side_chat, nil),
        else: socket
      )

  defp target(%{assigns: %{thread: thread}}), do: beside(thread)
  defp target(_socket), do: nil

  @doc """
  What a side chat sits beside: a project or standalone thread's record, or the chat
  agent of a canonical chat. A worker and a helper have neither.
  """
  @spec beside(map() | nil) :: ThreadRecord.t() | Agent.t() | nil
  def beside(%{record: %ThreadRecord{} = record}), do: record
  def beside(%{key: {:chat, _}, agent: %Agent{kind: :chat} = agent}), do: agent
  def beside(_thread), do: nil
end
