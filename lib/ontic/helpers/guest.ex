defmodule Ontic.Helpers.Guest do
  @moduledoc """
  A helper here that an agent of a linked machine asked (ontic.helpers.elsewhere), the side that
  runs it. `Ontic.Helpers.Away` is the side that asks.

  It has no parent here. The row says who asked and which call it was, and its answer goes to
  that session as a message through `Ontic.Fleet.Outbox`. That holds across a restart, and also
  for a machine that only fetches. It runs in the domain of the key the call came with, on a
  login of this machine.
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Domains, Helpers, Instances, Messages, Projects, Repo}
  alias Ontic.Fleet.Outbox
  alias Ontic.Helpers.Away
  alias Ontic.Jobs.GuestAnswer
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Recovery
  alias Ontic.Safety.AskFirst
  alias Ontic.Sessions.Session

  schema "guest_helpers" do
    field :request, Ecto.UUID
    field :instance, :string
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :asker_session_id, Ecto.UUID
    field :asker, :string
    field :told_at, :utc_datetime_usec
    timestamps(updated_at: false)
  end

  @type t :: %__MODULE__{}

  @doc """
  Starts a helper for the remote `actor`, whose call has the id `request`. Whatever is missing
  here is said before anything starts, with the name of this machine.
  """
  @spec ask(Ontic.Ledger.actor(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def ask({:remote_agent, instance, agent, session_id, domain}, request, args) do
    project = project(args["project"], domain)

    with {:ok, run} <- Helpers.checked(nil, project || domain, fields(args)),
         :ok <- login(run, domain),
         {:ok, answer} <-
           Helpers.start_guest(run, project, %{
             permission:
               if(args["run_free"] == true and AskFirst.starts_free?(), do: :run_free, else: :ask),
             brief: run.brief <> asked_by(agent, instance),
             from: %{
               session_id: session_id,
               via: "helpers.ask",
               instance: instance,
               name: agent
             },
             opened: fn id ->
               Repo.insert!(%__MODULE__{
                 id: id,
                 request: request,
                 instance: instance,
                 domain: domain,
                 asker_session_id: session_id,
                 asker: agent
               })
             end
           }) do
      {:ok, answer}
    else
      {:error, why} -> {:error, "On #{Instances.name()}: #{why}"}
    end
  end

  defp fields(args) do
    %{
      topic: args["topic"],
      brief: args["brief"],
      harness: args["harness"],
      model: Ontic.Tools.Schema.optional(args, "model"),
      effort: Ontic.Tools.Schema.optional(args, "effort"),
      profile: Ontic.Tools.Schema.optional(args, "profile"),
      daybreak: args["daybreak"]
    }
  end

  # The caller's project, when this machine has one of that name in the same domain.
  defp project(slug, domain) when is_binary(slug) and slug != "" do
    with %Project{domain: ^domain} = project <- Projects.get_by_slug(slug),
         do: project,
         else: (_ -> nil)
  end

  defp project(_slug, _domain), do: nil

  # A login of the other domain would read there.
  defp login(run, domain) do
    session = %{
      kind: :helper,
      parent_session_id: nil,
      project_id: nil,
      agent_id: nil,
      harness: run.harness,
      profile: run.profile
    }

    if Domains.reads(session) == domain,
      do: :ok,
      else:
        {:error,
         "the login #{run.profile} is not for #{domain}, so nothing was started. Name another profile."}
  end

  defp asked_by(agent, instance) do
    "\n\nYou were asked by #{agent} on the machine #{instance}. Paths in this text may be of that machine. Your last message is the answer, and it goes there by itself."
  end

  @doc "Whether an agent of another machine asked for the helper session `id`."
  @spec asked?(String.t()) :: boolean()
  def asked?(id), do: Repo.exists?(from g in __MODULE__, where: g.id == ^id)

  @doc "Whether session `id` still owes an agent of another machine its answer."
  @spec owed?(String.t()) :: boolean()
  def owed?(id), do: Repo.exists?(from g in __MODULE__, where: g.id == ^id and is_nil(g.told_at))

  @doc "Whether `session` is a helper that was asked from another machine, or one below it."
  @spec below?(Session.t()) :: boolean()
  def below?(%Session{} = session) do
    line = Enum.filter([session.id, session.parent_session_id, session.root_session_id], & &1)
    Repo.exists?(from g in __MODULE__, where: g.id in ^line)
  end

  @doc """
  Sends `text`, how helper `id` ended, to the agent that asked. Once, whoever calls. When it
  cannot leave now, `Ontic.Jobs.GuestAnswer` tries again.
  """
  @spec tell(String.t(), String.t()) :: :ok
  def tell(id, text) do
    if owed?(id) do
      with {:error, why} <- send_answer(id, text) do
        Logger.warning("The answer of helper #{id} waits to go out: #{why}")
        GuestAnswer.enqueue(id, text)
      end

      Repo.update_all(from(g in __MODULE__, where: g.id == ^id),
        set: [told_at: DateTime.utc_now()]
      )
    end

    :ok
  end

  @doc "Puts `text` on its way to the agent that asked helper `id`, or says why it cannot leave."
  @spec send_answer(String.t(), String.t()) :: :ok | {:error, String.t()}
  def send_answer(id, text) do
    guest = Repo.get!(__MODULE__, id)

    with {:ok, _queued} <-
           Messages.answer_asker(
             Repo.get!(Session, id),
             guest.instance,
             guest.asker_session_id,
             text,
             Away.message_id(guest.request)
           ),
         do: :ok
  end

  @doc """
  Whether the message `message_id` of session `id` is the answer of a helper that another machine
  asked. When it does not arrive, that machine finds out by itself (`how/2`): the helper has ended.
  """
  @spec answer?(String.t() | nil, String.t()) :: boolean()
  def answer?(id, "msg-helper-" <> _request) when is_binary(id), do: asked?(id)
  def answer?(_id, _message_id), do: false

  @doc """
  How the helpers of the calls `requests` in `domain` are, for the machine that asked them
  (`Ontic.Helpers.Away.look_after/1`): each `runs`, or is `over` with the `text` that says how it
  ended. An answer that is on its way counts as running. A call that is not in the list started
  nothing here.
  """
  @spec how([String.t()], :work | :personal) :: [map()]
  def how(requests, domain) do
    ids = for id <- requests, {:ok, id} <- [Ontic.UUID.cast_text(id)], do: id

    rows =
      from g in __MODULE__,
        join: s in Session,
        on: s.id == g.id,
        where: g.request in ^ids and g.domain == ^domain,
        select: {g, s}

    for {guest, session} <- Repo.all(rows) do
      %{
        request: guest.request,
        session_id: session.id,
        helper: Helpers.label(session),
        title: session.title,
        harness: session.harness,
        profile: session.profile
      }
      |> Map.merge(state(guest, session))
    end
  end

  defp state(guest, session) do
    sent = Outbox.get(guest.instance, Away.message_id(guest.request))

    # What was sent and did not arrive, else what its record says.
    ended =
      if not on_its_way?(guest, sent), do: (sent && sent.body) || Helpers.guest_end(session)

    if ended, do: %{state: "over", text: ended}, else: %{state: "runs"}
  end

  defp on_its_way?(_guest, %{status: status}), do: status == :queued

  defp on_its_way?(%{told_at: nil, id: id}, nil),
    do: Helpers.answering?(id) or Recovery.running?()

  # The link was off when it ended, and it goes out once that is on again.
  defp on_its_way?(%{id: id}, nil), do: GuestAnswer.waits?(id)

  @doc "Ends the helper of `args` for the machine that asked it with the call it names."
  @spec settle(Ontic.Ledger.actor(), map()) :: {:ok, map()} | {:error, String.t()}
  def settle({:remote_agent, instance, _agent, _session, domain} = actor, args) do
    with {:ok, id} <- Ontic.UUID.cast_text(args["session_id"]),
         {:ok, request} <- Ontic.UUID.cast_text(args["request"]),
         %__MODULE__{} <-
           Repo.get_by(__MODULE__, id: id, request: request, instance: instance, domain: domain) do
      parent = %{id: nil, project_id: Repo.get!(Session, id).project_id}
      Helpers.settle(%{session: parent, actor: actor}, id)
    else
      _none -> {:error, "No helper of this session has that id."}
    end
  end
end
