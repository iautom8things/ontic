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

  alias Ontic.{Domains, Helpers, Instances, Messages, Projects, Repo}
  alias Ontic.Agents.Presence
  alias Ontic.Helpers.Away
  alias Ontic.Projects.Project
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
             permission: if(args["run_free"] == true, do: :run_free, else: :ask),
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
      profile: Ontic.Tools.Schema.optional(args, "profile")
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

  @doc """
  The live helpers here that agents of linked machines asked, by who asked, the first asked
  first. They have no parent here, so this is what they stand under in the sidebar.
  """
  @spec askers() :: [
          %{name: String.t(), instance: String.t(), domain: atom(), asked_at: DateTime.t()}
          | map()
        ]
  def askers do
    from(g in __MODULE__,
      join: s in Session,
      on: s.id == g.id,
      where: s.status != :ended,
      order_by: [asc: g.inserted_at, asc: g.id],
      select: {g, s}
    )
    |> Repo.all()
    |> Enum.group_by(fn {g, _s} -> {g.instance, g.asker_session_id, g.domain} end)
    |> Enum.map(fn {{instance, session_id, domain}, [{first, _s} | _] = asked} ->
      %{
        name: name(first),
        instance: instance,
        session_id: session_id,
        domain: domain,
        asked_at: first.inserted_at,
        helpers: for({_g, s} <- asked, do: Presence.helper(s))
      }
    end)
    |> Enum.sort_by(& &1.asked_at, DateTime)
  end

  @doc "Who asked for the helper session `id`, \"Ada on annex\", or nil when nobody elsewhere did."
  @spec asker(String.t()) :: String.t() | nil
  def asker(id) do
    with %__MODULE__{} = row <- Repo.get(__MODULE__, id), do: name(row)
  end

  defp name(row), do: "#{row.asker || "An agent"} on #{row.instance}"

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

  @doc "Sends `text`, how helper `id` ended, to the agent that asked. Once, whoever calls."
  @spec tell(String.t(), String.t()) :: :ok
  def tell(id, text) do
    with %__MODULE__{told_at: nil} = guest <- Repo.get(__MODULE__, id) do
      session = Repo.get!(Session, id)

      sent =
        Messages.answer_asker(
          session,
          guest.instance,
          guest.asker_session_id,
          text,
          Away.message_id(guest.request)
        )

      case sent do
        {:ok, _queued} ->
          Repo.update_all(from(g in __MODULE__, where: g.id == ^id),
            set: [told_at: DateTime.utc_now()]
          )

        # The link is off or gone. The answer stays in this thread.
        {:error, why} ->
          require Logger
          Logger.warning("The answer of helper #{id} did not go out: #{why}")
      end
    end

    :ok
  end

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
