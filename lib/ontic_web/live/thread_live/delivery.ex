defmodule OnticWeb.ThreadLive.Delivery do
  @moduledoc """
  Sends one of the owner's messages to a thread of this machine from outside
  its page: from a linked machine (`OnticWeb.Peer.OperatorController`) and from
  the annotator (`OnticWeb.SnapController`).

  The thread's live session takes it, else one started as their first message
  on the page would start it. While Ontic updates it is kept and sent afterwards
  (`OnticWeb.ThreadLive.Kept`). The bubble shows on every page open on the
  thread.
  """

  require Logger

  alias Ontic.{Runtime, Threads}
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.{Kept, Thread}

  @type outcome :: :ok | :duplicate | :kept

  @doc """
  Sends `text` with `attachments` once, by its message id, or says in words why not.
  `starter: name` says that an agent sends it and not the owner.
  """
  @spec send(Thread.t(), String.t(), String.t(), [map()], keyword()) ::
          {:ok, outcome(), session_id :: String.t() | nil} | {:error, String.t()}
  def send(thread, mid, text, attachments \\ [], opts \\ []) do
    with {:error, words, _broke} <- attempt(thread, mid, text, attachments, opts),
         do: {:error, words}
  end

  @doc "As `send/5`, with what broke when no session started (`Thread.broke/1`)."
  @spec attempt(Thread.t(), String.t(), String.t(), [map()], keyword()) ::
          {:ok, outcome(), session_id :: String.t() | nil}
          | {:error, String.t(), broke :: String.t() | nil}
  def attempt(thread, mid, text, attachments, opts) do
    cond do
      Kept.known?(mid) ->
        {:ok, :duplicate, Runtime.lookup(thread.key)}

      Kept.waiting?(thread.slug) ->
        keep(thread, mid, text, attachments, opts)

      true ->
        case Thread.wake(thread) do
          {:ok, id} ->
            deliver(thread, id, mid, text, attachments, opts)

          {:error, reason} ->
            if Runtime.updating?(reason),
              do: keep(thread, mid, text, attachments, opts),
              else:
                {:error, Thread.start_refusal(thread, reason, Ontic.Instances.name()),
                 Thread.broke(reason)}
        end
    end
  end

  defp keep(thread, mid, text, attachments, opts) do
    Kept.keep(thread.slug, mid, text, attachments, opts)
    name(thread.record, text)
    {:ok, :kept, nil}
  end

  defp deliver(thread, id, mid, text, attachments, opts) do
    if Thread.taken?(id, mid) do
      {:ok, :duplicate, id}
    else
      queued? = match?(%{status: status} when status in [:running, :waiting], Runtime.info(id))
      show(thread, mid, text, attachments, queued?)

      case Runtime.send_message(id, mid, text, attachments, opts) do
        reply when reply in [:ok, :duplicate] ->
          if reply == :ok, do: name(thread.record, text)
          {:ok, reply, id}

        {:error, reason} ->
          broadcast(thread, {:unsaid, mid})
          Logger.warning("a message to #{thread.slug} was refused: #{inspect(reason)}")
          {:error, "The session did not take the message. Send it again.", nil}
      end
    end
  end

  @doc "Shows the owner's words on every page open on the thread, without sending them."
  @spec show(Thread.t(), String.t(), String.t(), [map()], boolean()) :: :ok
  def show(thread, mid, text, attachments \\ [], queued? \\ false) do
    entry = %{
      id: "you-" <> mid,
      type: :you,
      message_id: mid,
      text: text,
      at: DateTime.utc_now(),
      queued: queued?,
      attachments: attachments
    }

    broadcast(thread, {:said, entry})
  end

  defp broadcast(thread, change) do
    topic = Thread.topic(thread)
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, change})
  end

  defp name(%Threads.Thread{} = record, text) do
    case Threads.name_from_message(record, text) do
      {:ok, named} when named != record -> Shell.moved(named)
      _ -> :ok
    end
  end

  defp name(_none, _text), do: :ok
end
