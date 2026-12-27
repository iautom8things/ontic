defmodule Ontic.Threads.Onward do
  @moduledoc """
  Where a wake for a thread goes once the thread went on on another machine
  (ontic.runtime.session.req.wake_follows).

  Only the owner opens the old copy again. A timer, a notice or a message for it goes on
  through the outbox to the machine and the thread that its `away` names. The id of what is
  sent comes from the wake's own id, so a repeat sends nothing more.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Outbox
  alias Ontic.{Messages, Repo, Threads}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Watches.Deliver

  @type place :: nil | {:moving, String.t()} | {:gone, String.t(), String.t()}

  @doc "Where the thread of a wake's target is: nil for here, on its way, or gone."
  @spec where(Ontic.Watches.target()) :: place()
  def where({:thread, id}) do
    case Threads.get(id) do
      %Thread{away: %{"state" => "moving", "instance" => machine}} ->
        {:moving, machine}

      %Thread{away: %{"state" => "gone", "instance" => machine, "slug" => id}} ->
        {:gone, machine, id}

      _here ->
        nil
    end
  end

  def where(_target), do: nil

  @doc """
  Passes a wake on to where its thread is now. `before_dispatch` can still refuse it, as it
  can for a session here. A thread on its way takes nothing yet, so the caller tries again.
  """
  @spec pass_on(place(), Ontic.Watches.target(), String.t(), map(), String.t(), function() | nil) ::
          :ok | {:error, term()}
  def pass_on(place, target, text, from, message_id, before_dispatch \\ nil)

  def pass_on({:moving, _machine}, _target, _text, _from, _message_id, _before),
    do: {:error, :moving}

  def pass_on({:gone, machine, id}, {:thread, old} = target, text, from, message_id, before) do
    sender = sender(target, old, from)
    message_id = outbox_id(message_id)

    with nil <- Outbox.get(machine, message_id),
         :ok <- if(before, do: before.(sender.session_id, nil), else: :ok),
         :ok <- replace(machine, message_id),
         {:ok, _row} <-
           Messages.pass_on(%{
             message_id: message_id,
             sender_session_id: sender.session_id,
             sender_agent_id: sender.agent_id,
             sender_name: Ontic.Runtime.Inbox.shown_name(sender.name),
             sender_domain: sender.domain,
             target_instance: machine,
             target_ref: id,
             via: from.via,
             body: text
           }) do
      :ok
    else
      %Outbox{status: status} when status in [:queued, :delivered] -> :ok
      %Outbox{last_error: why} -> {:error, why || "It expired."}
      {:error, _reason} = error -> error
    end
  end

  @doc "Whether the wake `message_id` went on to another machine."
  @spec sent?(String.t()) :: boolean()
  def sent?(message_id) do
    id = outbox_id(message_id)

    Repo.exists?(
      from o in Outbox, where: o.message_id == ^id and o.status in [:queued, :delivered]
    )
  end

  # A watch has one run waiting, as it has here, however long the other machine sleeps.
  defp replace(machine, "msg-wake-" <> <<watch::binary-size(36), "-", _run::binary>>),
    do: Outbox.replace!(machine, "msg-wake-#{watch}-")

  defp replace(_machine, _message_id), do: :ok

  # An agent's message keeps its sender, so the answer finds it. Ontic's own wakes come
  # from the conversation that asked for them.
  defp sender(target, old, from) do
    thread = Threads.get(old)
    agent = Ontic.Agents.get(thread.agent_id)

    session_id =
      case Deliver.newest(target) do
        %Session{id: id} -> id
        nil -> old
      end

    %{
      session_id: from[:session_id] || session_id,
      agent_id: thread.agent_id,
      name: agent && agent.name,
      domain: Threads.domain(thread)
    }
  end

  # The other machine takes ids that begin with msg- and have at most 64 letters.
  defp outbox_id("msg-" <> _ = id) when byte_size(id) <= 64, do: id

  # `watch-<id>-<run>` keeps its watch in sight.
  defp outbox_id("watch-" <> <<watch::binary-size(36), "-", run::binary>>)
       when byte_size(run) <= 18,
       do: "msg-wake-#{watch}-#{run}"

  defp outbox_id(id) do
    hash = :crypto.hash(:sha256, id) |> Base.encode16(case: :lower) |> binary_part(0, 48)
    "msg-wake-" <> hash
  end
end
