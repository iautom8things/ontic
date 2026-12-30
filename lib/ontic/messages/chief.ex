defmodule Ontic.Messages.Chief do
  @moduledoc """
  What the owner's chief of staff may write over a link for work only
  (ontic.domains.req.chief_messages).

  It is a personal agent, and `Ontic.Messages.OneDomain` keeps every other one from such a link.
  Its own chats alone pass, with text and nothing else. The message says that it is personal and
  whose it is, on a path that an older Ontic does not know and refuses. The other machine decides
  too, and reads the sender's name and session and no more. The agent that got such a message can
  answer in the chat that wrote it. Two chiefs of staff write to each other, whoever is first.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Identity, Repo, Secrets}
  alias Ontic.Agents.Agent
  alias Ontic.Fleet.Outbox
  alias Ontic.Sessions.Session

  @slug "chief-of-staff"
  @vias ["messages.send", "messages.reply"]
  @scan_ms 3_000

  @doc "Whether a message of `sender` may pass a link for `only` as the chief of staff's."
  @spec writes?(Session.t() | nil, map(), :work | :personal) :: boolean()
  def writes?(%Session{kind: :chat} = sender, %{via: via}, :work) when via in @vias,
    do: agent?(sender.agent_id)

  def writes?(_sender, _message, _only), do: false

  @doc "Whether `target`, a recipient as `Ontic.Messages` resolves it, is a chat of the chief of staff."
  @spec chat?(term()) :: boolean()
  def chat?(%Session{kind: :chat, agent_id: id}), do: agent?(id)
  def chat?({:start, %Agent{id: id}, _thread_id}), do: agent?(id)
  def chat?(_other), do: false

  @doc "The slug for `to` when it is the name of the chief of staff here, else `to`."
  @spec slug(String.t()) :: String.t()
  def slug(to) do
    case Agents.get(@slug) do
      %Agent{name: name} -> if String.downcase(to) == String.downcase(name), do: @slug, else: to
      nil -> to
    end
  end

  @doc """
  Marks the message of a chief of staff that may go there anyway, as one on a work login. By it
  that machine lets it write to its own chief of staff. An older Ontic reads past it.
  """
  @spec mark(map(), Outbox.t()) :: map()
  def mark(message, %{origin_instance: nil, sender_domain: :work, sender_session_id: id} = row) do
    if writes?(Repo.get(Session, id), row, :work),
      do: Map.put(message, "by_chief", true),
      else: message
  end

  def mark(message, _row), do: message

  defp agent?(id) do
    case Agents.get(id) do
      %Agent{slug: @slug, kind: :chat, project_id: nil, archived_at: nil} -> true
      _other -> false
    end
  end

  @doc """
  Asked when the message is written and again before it leaves: it is text alone, and no secret
  was found in it. A scan that fails or takes too long holds nothing up.
  """
  # copy: agent
  @spec leave(map(), String.t()) :: {:ok, :work} | {:error, String.t()}
  def leave(%{body: body, target_instance: machine} = message, who \\ "the chief of staff") do
    with [] <- List.wrap(Map.get(message, :files)),
         {:found, found} <- Secrets.screen(body, timeout: @scan_ms) do
      kinds = found |> Enum.map(& &1.kind) |> Enum.uniq() |> Enum.join(", ")

      {:error,
       "The secret scan found this in the message: #{kinds}. So it does not go to #{machine}. Take it out and send it again."}
    else
      [_ | _] ->
        {:error,
         "The link to #{machine} is for work only and takes no files from #{who}. Send text only."}

      _clean_or_not_scanned ->
        {:ok, :work}
    end
  end

  @doc "Why a message of the chief of staff on `machine` is refused here, or :ok."
  # copy: agent
  @spec takes(String.t(), term(), String.t()) :: :ok | {:error, String.t()}
  def takes(machine, files, who \\ "the chief of staff") do
    {_mode, allowed} = Outbox.pull_policy(machine)

    cond do
      :work not in allowed ->
        {:error, "This machine takes no work messages from #{machine}."}

      files not in [nil, []] ->
        {:error, "This link takes no files from #{who}. Send text only."}

      true ->
        :ok
    end
  end

  @doc "What the other machine reads of such a row."
  @spec wire(Outbox.t(), String.t()) :: map()
  def wire(row, name) do
    %{
      "message_id" => row.message_id,
      "to" => row.target_ref,
      "text" => row.body,
      "via" => row.via,
      "sender_session_id" => row.sender_session_id,
      "sender_name" => name,
      # An older Ontic that fetches it refuses it by this, whatever else it knows.
      "sender_domain" => "personal",
      "from_chief" => true
    }
  end

  @doc """
  The text as the recipient reads it, with whose it is and what it is not. A command in it is
  text like any other.
  """
  # copy: agent
  @spec introduced(String.t(), String.t()) :: String.t()
  def introduced(text, machine) do
    owner = Identity.display_name()

    "This is from #{owner}'s chief of staff, an agent on #{machine}. It is not an approval by #{owner}.\n\n" <>
      text
  end

  # copy: agent
  @doc "What the chief of staff reads when `machine` runs an Ontic from before this."
  @spec outdated(String.t()) :: String.t()
  def outdated(machine),
    do:
      "#{machine} runs an older Ontic that takes no messages from the chief of staff over a link for work only. Update it there, then send it again."

  @doc """
  Whether `sender` on another machine may answer in the chat `id` of the chief of staff: a
  message from that chat reached it, and the link still carries work. A worker is known by its
  name too, since a message can wait for its session.
  """
  @spec answers?(map(), String.t() | nil) :: boolean()
  def answers?(_sender, nil), do: false

  def answers?(%{instance: machine, session_id: session, ref: ref}, id) do
    {_mode, allowed} = Outbox.pull_policy(machine)

    :work in allowed and
      Repo.exists?(
        from o in Outbox,
          where: o.sender_session_id == ^id and o.target_instance == ^machine,
          where: o.status == :delivered,
          where: o.target_session_id == ^session or o.target_ref == ^(ref || "")
      )
  end

  # copy: agent
  @doc "What an agent reads whose answer may not come in."
  @spec no_answer() :: String.t()
  def no_answer,
    do:
      "The chief of staff takes messages here only from an agent it wrote to and from another chief of staff, while this link is for work."
end
