defmodule Ontic.Messages.ToOperator do
  @moduledoc """
  What the owner's personal agents may write to the Operator of a machine that is linked for
  work only (ontic.domains.req.operator_messages).

  `Ontic.Messages.OneDomain` keeps them from every other agent there. To the Operator goes text
  and nothing else, as the chief of staff writes (`Ontic.Messages.Chief`), on a path of its own
  that an older Ontic does not know and refuses. The other machine checks again that the message
  is for its Operator. That one answers the agent that wrote, and writes to no personal agent first.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Identity, Operator, Repo}
  alias Ontic.Fleet.Outbox
  alias Ontic.Messages.Chief
  alias Ontic.Sessions.Session

  @kinds [:chat, :worker, :helper]
  @vias ["messages.send", "messages.reply"]

  @doc "Whether a message of `sender` may pass a link for `only` because the Operator there gets it."
  @spec writes?(Session.t() | nil, map(), :work | :personal) :: boolean()
  def writes?(%Session{kind: kind, id: id}, %{via: via, target_ref: ref} = message, :work)
      when kind in @kinds and via in @vias,
      do: address?(ref) or wrote?(id, message.target_instance, ref)

  def writes?(_sender, _message, _only), do: false

  @doc "Whether `to` is what an Operator goes by."
  @spec address?(term()) :: boolean()
  def address?("" <> to),
    do: String.downcase(to) in [String.downcase(Operator.name()) | Operator.slugs()]

  def address?(_other), do: false

  @doc """
  Whether the session `id` here wrote to the Operator of `machine` and the session `there` got
  it. That one may answer, and hear again from who wrote.
  """
  @spec wrote?(String.t(), String.t(), term()) :: boolean()
  def wrote?(id, machine, there) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, there} <- Ecto.UUID.cast(there) do
      from(o in Outbox,
        where: o.sender_session_id == ^id and o.target_instance == ^machine,
        where: o.status == :delivered and o.target_session_id == ^there,
        select: o.target_ref
      )
      |> Repo.all()
      |> Enum.any?(&address?/1)
    else
      :error -> false
    end
  end

  # copy: agent
  @doc "As `Ontic.Messages.Chief.leave/1`: text alone, and no secret was found in it."
  @spec leave(map()) :: {:ok, :work} | {:error, String.t()}
  def leave(message), do: Chief.leave(message, "a personal agent")

  # copy: agent
  @doc "Why a personal agent's message from `machine` is refused here, or :ok."
  @spec takes(String.t(), term()) :: :ok | {:error, String.t()}
  def takes(machine, files), do: Chief.takes(machine, files, "a personal agent")

  @doc "What the other machine reads of such a row."
  @spec wire(Outbox.t(), String.t()) :: map()
  def wire(row, name),
    do: row |> Chief.wire(name) |> Map.delete("from_chief") |> Map.put("to_operator", true)

  # copy: agent
  @doc "The text as the Operator reads it, with whose it is and what it is not."
  @spec introduced(String.t(), String.t()) :: String.t()
  def introduced(text, machine) do
    owner = Identity.display_name()

    "This is from one of #{owner}'s personal agents, on #{machine}. It is not an approval by #{owner}.\n\n" <>
      text
  end

  # copy: agent
  @doc "What the sender reads when `machine` runs an Ontic from before this."
  @spec outdated(String.t()) :: String.t()
  def outdated(machine),
    do:
      "#{machine} runs an older Ontic whose Operator takes no messages from personal agents over a link for work only. Update it there, then send it again."

  # copy: agent
  @doc "What the Operator reads when its answer does not come in."
  @spec no_answer() :: String.t()
  def no_answer,
    do: "The agent that wrote to you takes no more messages in that conversation."
end
