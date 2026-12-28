defmodule Ontic.Messages.Relay do
  @moduledoc """
  Passes a message on between two workers whose machines are not linked
  (ontic.tools.passed_on). Both were started from here by the same agent, and that is the
  permission. No agent wakes for it here.

  The message comes from a linked machine and names its recipient `machine/ref`. It goes on
  through the outbox under the id and the domain it came with, one hop and no more. The
  recipient reads this machine as the sender's, with the sender's own session id, so its
  reply comes back here, and the row that passed the message on says where it goes.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.{Outbox, RemoteNotify}
  alias Ontic.Messages.Files
  alias Ontic.{Messages, Repo}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session

  # A start that never ran, or whose worker is somebody else's by now.
  @gone ["replaced", "lost", "unlinked", "no longer listed there"]

  @type sender :: %{
          instance: String.t(),
          session_id: String.t(),
          ref: String.t() | nil,
          via: String.t()
        }

  @doc """
  Passes `text` from `sender` on when `to` is a worker on another linked machine that the
  sender's own starter started, or the sender of a message that was passed on to it. Nil when
  `to` is nothing of the kind, so it resolves here. `land` keeps the files that came with it.
  """
  @spec pass_on(
          sender(),
          :work | :personal,
          String.t(),
          String.t(),
          String.t(),
          (-> {:ok, [Files.kept()]} | {:error, String.t()})
        ) ::
          nil | {:ok, map()} | {:error, String.t()}
  def pass_on(sender, domain, to, text, message_id, land) do
    case answered(sender, to) || addressed(to) do
      nil -> nil
      %Outbox{} = row -> back(sender, row, to, domain, text, message_id, land)
      {machine, ref} -> between(sender, machine, ref, domain, text, message_id, land)
    end
  end

  # The one that got the message answers it, whose name the row can lack.
  defp back(sender, row, to, domain, text, message_id, land) do
    if sender.ref == nil or row.origin_ref == nil or
         same_starter?({sender.instance, sender.ref}, {row.origin_instance, row.origin_ref}),
       do:
         go_on(
           sender,
           sender.ref || row.target_ref,
           {row.origin_instance, to},
           domain,
           text,
           message_id,
           land
         ),
       else: not_between(sender)
  end

  # A reply to a message that came through here.
  defp answered(%{instance: instance}, to) do
    with {:ok, id} <- Ontic.UUID.cast_text(to) do
      Repo.one(
        from o in Outbox,
          where: o.target_instance == ^instance and o.sender_session_id == ^id,
          where: not is_nil(o.origin_instance) and o.origin_instance != ^Ontic.Instances.name(),
          order_by: [desc: o.inserted_at],
          limit: 1
      )
    else
      :error -> nil
    end
  end

  defp addressed(to) do
    with [machine, ref] <- String.split(to, "/", parts: 2),
         true <- ref != "" and machine != Ontic.Instances.name() and Messages.linked?(machine) do
      {machine, ref}
    else
      _here -> nil
    end
  end

  defp between(%{instance: machine}, machine, ref, _domain, _text, _id, _land),
    do: {:error, "#{ref} is on your own machine. Write to #{ref}."}

  defp between(sender, machine, ref, domain, text, message_id, land) do
    if sender.ref != nil and same_starter?({sender.instance, sender.ref}, {machine, ref}),
      do: go_on(sender, sender.ref, {machine, ref}, domain, text, message_id, land),
      else: not_between(sender)
  end

  defp not_between(sender) do
    {:error,
     "#{Ontic.Instances.name()} passes a message on only between two workers that the same agent started from it." <>
       if(sender.ref,
         do: "",
         else:
           " #{sender.instance} did not say which worker wrote. An older Ontic there does not."
       )}
  end

  # The domain is not asked here. A worker's name comes under a work key only for work, and
  # the recipient's machine refuses what is not of the key's domain.
  defp same_starter?(a, b) do
    one = starter(a)
    one != nil and one == starter(b)
  end

  # Who started the run that the name stands for now. A stopped one answers for itself.
  defp starter({machine, ref}) do
    newest =
      Repo.one(
        from w in RemoteNotify,
          where: w.peer == ^machine and w.ticket_ref == ^ref,
          order_by: [desc: w.inserted_at],
          limit: 1
      )

    if newest && newest.last_state not in @gone, do: agent(newest)
  end

  # A chat goes on in a later session of its thread, or of its agent when it has none.
  defp agent(%{starter_thread_id: id}) when is_binary(id), do: {:thread, id}

  defp agent(%{starter_session_id: id}) do
    case Repo.get(Session, id) do
      %Session{kind: :chat, agent_id: agent} -> {:agent, agent}
      %Session{kind: :worker, ticket_ref: "" <> ref} -> {:worker, ref}
      _other -> {:session, id}
    end
  end

  defp go_on(sender, ref, {machine, to}, domain, text, message_id, land) do
    {_mode, allowed} = Outbox.pull_policy(machine)

    cond do
      Outbox.get(machine, message_id) != nil ->
        passed()

      domain not in allowed ->
        {:error, "#{machine} takes no #{domain} messages from #{Ontic.Instances.name()}."}

      true ->
        with {:ok, files} <- land.() do
          row = %{
            message_id: message_id,
            sender_session_id: sender.session_id,
            sender_agent_id: nil,
            sender_name: Inbox.shown_name("#{ref} from #{sender.instance}"),
            sender_domain: domain,
            target_instance: machine,
            target_ref: to,
            via: sender.via,
            body: text,
            files: if(files != [], do: files),
            origin_instance: sender.instance,
            origin_ref: ref
          }

          with {:ok, _row} <- Outbox.enqueue(row), do: passed()
        end
    end
  end

  # The sender's machine takes it as delivered. What fails later comes as a message.
  defp passed, do: {:ok, %{session_id: nil, target_name: nil, delivery: "passed on"}}

  @doc "Tells the sender on its own machine that a message passed on from here did not arrive."
  @spec refused(Outbox.t(), String.t()) :: :ok
  def refused(%Outbox{origin_instance: origin} = row, why) when is_binary(origin) do
    text =
      "Your message to #{row.target_ref} on #{row.target_instance}, which #{Ontic.Instances.name()} passed on, did not arrive: #{why}"

    _ =
      Outbox.enqueue(%{
        message_id: "msg-back-" <> String.slice(hash(row.message_id), 0, 48),
        # Nobody here to answer.
        sender_session_id: row.id,
        sender_agent_id: nil,
        sender_name: "Ontic",
        sender_domain: row.sender_domain,
        target_instance: origin,
        target_ref: row.sender_session_id,
        via: "messages.passed_on",
        origin_instance: Ontic.Instances.name(),
        body: text
      })

    :ok
  end

  defp hash(id), do: :sha256 |> :crypto.hash(id) |> Base.encode16(case: :lower)
end
