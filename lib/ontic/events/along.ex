defmodule Ontic.Events.Along do
  @moduledoc """
  The subscriptions of a thread that moves to another machine (ontic.events.along). They go with
  it: `pack/2` says what they are, `arrive!/2` makes them in the transaction that makes the
  thread there, and `left!/2` ends the old ones once that is confirmed. A move that fails
  touches none.

  The login stays on its machine, and who made a subscription stays who made it. Its wish goes
  along too, so the machine with the login knows that the new one goes on from the old one and
  lets it hear at once. What the old one heard and did not tell yet is told in the new thread
  (`Ontic.Threads.Onward`). In the seconds in which both hear, an event can come twice.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Events, Instances, Repo, Threads}
  alias Ontic.Events.{Filter, Linked, Source, Subscription}
  alias Ontic.Jobs.EventPoll
  alias Ontic.Threads.{Onward, Thread}

  @open [:starting, :active, :paused]
  @texts ~w(provider workspace login machine)

  ## The machine the thread leaves

  @doc "What goes to `machine` with `thread`, as JSON."
  @spec pack(Thread.t(), String.t()) :: [map()]
  def pack(%Thread{} = thread, machine) do
    domain = Threads.domain(thread)

    for s <- open(thread), s.source.domain == domain or Linked.serves_both?(machine) do
      %{
        "id" => s.id,
        "wish" => s.wish_id,
        "provider" => s.source.provider,
        "workspace" => s.source.workspace,
        "login" => Linked.login(s.source),
        "machine" => if(s.source.machine == "", do: Instances.name(), else: s.source.machine),
        "domain" => to_string(s.source.domain),
        "filter" => s.filter,
        "made_by" => s.created_by_session_id,
        "crossing" => s.crossing,
        "status" => to_string(s.status),
        "muted_until" => s.muted_until,
        "expires_at" => s.expires_at
      }
    end
  end

  @doc """
  Ends the subscriptions of `thread`, which went on on `machine`. A login of this machine hears
  for the new one from here on. One of a linked machine is asked once more first.
  """
  @spec left!(Thread.t(), String.t()) :: :ok
  def left!(%Thread{} = thread, machine) do
    Events.lock!()

    for s <- open(thread) do
      if s.source.machine == "", do: hand_on!(s, machine), else: EventPoll.now(s.source_id)
      Events.unfit(s)
    end

    :ok
  end

  defp hand_on!(%{status: :paused}, _machine), do: :ok

  defp hand_on!(%{source: source} = s, machine) do
    if Events.over_a_link?(source, s.filter, s.created_by_session_id == nil) and
         (not s.crossing or Linked.serves_both?(machine)) do
      Linked.take!(source.id, machine, %{
        wish: s.wish_id,
        filter: Linked.spoken(s.filter),
        text: source.outside_text or is_map_key(s.filter, "text_any"),
        status: s.status
      })
    end

    :ok
  end

  @doc "Whether what `subscription` heard may follow its thread: work for a personal one needs a link for both."
  @spec may?(Subscription.t()) :: boolean()
  def may?(%Subscription{crossing: false}), do: true

  def may?(%Subscription{target_type: type, target_id: id}) do
    case Onward.where({type, id}) do
      {:gone, machine, _id} -> Linked.serves_both?(machine)
      _here -> false
    end
  end

  defp open(%Thread{id: id}) do
    Repo.all(
      from s in Subscription,
        where: s.target_type == :thread and s.target_id == ^id and s.status in ^@open,
        order_by: [s.inserted_at, s.id],
        preload: :source
    )
  end

  ## The machine it goes on on

  @doc "Makes the subscriptions of `packed`, from `pack/2`, for `thread`. An older Ontic sends none."
  @spec arrive!(Thread.t(), term()) :: :ok
  def arrive!(%Thread{} = thread, [_ | _] = packed) do
    Events.lock!()
    for %{} = row <- packed, {:ok, came} <- [read(row)], do: make!(thread, came)
    :ok
  end

  def arrive!(_thread, _none), do: :ok

  # Another machine wrote it, so what is not whole is passed over.
  defp read(%{"domain" => domain, "status" => status} = row)
       when domain in ~w(work personal) and status in ~w(starting active paused) do
    with true <- Enum.all?(@texts, &match?("" <> _, row[&1])),
         true <- Events.service?(row["provider"]),
         {:ok, wish} <- Ecto.UUID.cast(row["wish"]),
         {:ok, maker} <- Ecto.Type.cast(Ecto.UUID, row["made_by"]),
         known = Events.fields(%Source{provider: row["provider"]}),
         {:ok, filter} <- Filter.new(row["filter"], known) do
      {:ok,
       %{
         row: row,
         domain: String.to_existing_atom(domain),
         fields: %{
           id: free_id(row["id"]),
           wish_id: wish,
           created_by_session_id: maker,
           filter: filter,
           status: String.to_existing_atom(status),
           crossing: row["crossing"] == true,
           muted_until: time(row["muted_until"]),
           expires_at: time(row["expires_at"])
         }
       }}
    else
      _not_whole -> :error
    end
  end

  defp read(_row), do: :error

  # The agent knows it by its id. A thread that comes back finds the old one here.
  defp free_id(id) do
    with {:ok, id} <- Ecto.UUID.cast(id), nil <- Repo.get(Subscription, id) do
      id
    else
      _taken -> Ecto.UUID.generate(version: 7)
    end
  end

  defp time(at) do
    case Ecto.Type.cast(:utc_datetime_usec, at) do
      {:ok, at} -> at
      :error -> nil
    end
  end

  defp make!(thread, %{row: row, domain: domain, fields: fields}) do
    source = source!(row, domain)
    place = %{source_id: source.id, target_type: :thread, target_id: thread.id}
    # A login that is off here hears nothing until it is on, and then starts silent.
    fields =
      if source.connected or fields.status == :paused,
        do: fields,
        else: %{fields | status: :starting}

    subscription = Repo.insert!(struct!(Subscription, Map.merge(fields, place)))

    # It pauses or ends with the reason when its new place may not hear this login.
    Events.unfit(%{subscription | source: source})
    if Events.wanted?(source.id), do: EventPoll.now(source.id)
    Events.changed(source.id)
  end

  defp source!(%{"provider" => name, "machine" => machine} = row, domain) do
    login = %{workspace: row["workspace"], login: row["login"]}

    if machine == Instances.name(),
      do: Events.source_here!(name, login, domain),
      else: Events.source_there!(name, login, machine, domain)
  end
end
