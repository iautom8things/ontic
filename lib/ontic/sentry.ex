defmodule Ontic.Sentry do
  @moduledoc """
  Watches Sentry projects for the projects of Ontic (ontic.sentry). One machine, the Home of a
  link, keeps a row for each issue (`Ontic.Sentry.Incident`). Another one may do the reading, and
  sends how things stand (`Ontic.Events.Linked`).

  Every write goes through `write/3`. A database that was copied to another machine, or a Home that
  was replaced meanwhile, therefore changes nothing.
  """
  import Ecto.Query

  alias Ontic.{Instances, Repo, Stamp}
  alias Ontic.Events.{Source, Subscription}
  alias Ontic.Jobs.SentryClock
  alias Ontic.Sentry.{Days, Effects, Incident, Link, State}

  @shadow_days 3

  @doc """
  Runs `fun` with the link in one transaction, under the link's lock, when this machine is its Home
  under the number `home_gen` and it is not paused or ended. Else it answers `{:error, :not_home}`.
  """
  @spec write(String.t(), pos_integer(), (Link.t() -> result)) ::
          {:ok, result} | {:error, :not_home}
        when result: term()
  def write(link_id, home_gen, fun) do
    # No rollback, since that would undo the page of the source this may be a part of.
    {:ok, answer} =
      Repo.transaction(fn ->
        lock!(link_id)
        link = Repo.get(Link, link_id)

        if link && link.home_gen == home_gen && gone(link) == nil,
          do: {:ok, fun.(link)},
          else: {:error, :not_home}
      end)

    answer
  end

  @doc "Keeps the link and its rows still until the transaction ends. `Ontic.Events.lock!/0` goes first."
  @spec lock!(String.t()) :: term()
  def lock!(link_id), do: Repo.advisory_lock!("sentry_link:" <> link_id)

  @doc "Why the link `id` hears nothing on this machine, or nil while it watches."
  @spec gone(String.t() | Link.t() | nil) :: :watch_stopped | :watch_moved | nil
  def gone(id) when is_binary(id), do: Link |> Repo.get(id) |> gone()

  def gone(%Link{status: status} = link) when status in [:seeding, :shadow, :active],
    do: if(link.home_machine != Instances.name(), do: :watch_moved)

  def gone(_none_or_stopped), do: :watch_stopped

  @doc "The domain of the link's project now, nil without one."
  @spec domain(String.t()) :: :work | :personal | nil
  def domain(id) do
    Repo.one(from l in Link, join: p in assoc(l, :project), where: l.id == ^id, select: p.domain)
  end

  @doc "The links that `subscriptions` are for, each by the id of its subscription."
  @spec watches([Subscription.t()]) :: %{String.t() => Link.t()}
  def watches(subscriptions) do
    case for(%{target_type: :sentry_link} = s <- subscriptions, do: s) do
      [] ->
        %{}

      ours ->
        ids = Enum.map(ours, & &1.target_id)
        links = Map.new(Repo.all(from l in Link, where: l.id in ^ids), &{&1.id, &1})
        for s <- ours, link = links[s.target_id], into: %{}, do: {s.id, link}
    end
  end

  @doc """
  The claims board of each Sentry organization that this machine watches or watched, by its
  remote. A linked machine asks before it starts its first watch (`Ontic.Sentry.Setup`).
  """
  @spec claims_boards() :: %{String.t() => String.t()}
  def claims_boards do
    Map.new(Repo.all(from l in Link, order_by: l.updated_at, select: {l.tenant, l.claims_remote}))
  end

  @doc "What the link goes by: its own settings over the defaults."
  @spec settings(Link.t()) :: map()
  def settings(link) do
    Map.new(State.defaults(), fn {key, default} ->
      {key, Map.get(link.settings, to_string(key), default)}
    end)
  end

  @doc "Changes the counts of the link's days by `fun`, inside `write/3`."
  @spec count!(Link.t(), (Days.t() -> Days.t())) :: :ok
  def count!(%Link{id: id}, fun) do
    same = from l in Link, where: l.id == ^id
    days = Repo.one!(from l in same, select: l.days)
    {1, _} = Repo.update_all(same, set: [days: fun.(days)])
    :ok
  end

  @doc "What the watch did a day in its last three days, in one sentence."
  @spec tally(Link.t(), DateTime.t()) :: String.t()
  def tally(link, at \\ DateTime.utc_now()) do
    Days.words(link.days, Repo.get!(Source, link.source_id), link.inserted_at, at)
  end

  @doc """
  Whether the owner can end the shadow of `link` now, else why not. It has to be in shadow for
  three days, here at its Home, on an Ontic that sends its questions.
  """
  @spec can_activate(Link.t(), DateTime.t()) :: :ok | {:error, String.t()}
  def can_activate(link, at \\ DateTime.utc_now()) do
    ready = DateTime.add(link.shadow_at || link.inserted_at, @shadow_days, :day)

    cond do
      gone(link) == :watch_moved -> {:error, "#{link.home_machine} watches this Sentry project."}
      link.status == :active -> {:error, "This watch asks already."}
      link.status != :shadow -> {:error, "This watch does not run."}
      DateTime.before?(at, ready) -> {:error, "It tries out until #{Stamp.stamp(ready, at)}."}
      not sends?() -> {:error, "Ontic can't send its questions yet."}
      true -> :ok
    end
  end

  # Set in the config by the build that sends a question to the PM and starts its worker.
  defp sends?, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :sends, false)

  @doc """
  Ends the shadow of a watch: from `at` on its questions count. What it only wrote down before did
  not happen. An incident with an event in the last day begins as new, with its real history, and
  an older one is closed.
  """
  @spec activate(String.t(), pos_integer(), DateTime.t()) ::
          {:ok, :active} | {:ok, {:error, String.t()}} | {:error, :not_home}
  def activate(link_id, home_gen, at \\ DateTime.utc_now()) do
    write(link_id, home_gen, fn link ->
      with :ok <- can_activate(link, at) do
        begun = %{status: :active, active_at: at, next_ask_at: at, urgent_ask_at: at}
        link = Repo.update!(Ecto.Changeset.change(link, begun))

        rows = Repo.all(from i in Incident, where: i.link_id == ^link.id)

        for row <- rows,
            do: Effects.put!(link, row.id, move!(link, row, {:activated, %{at: at}}), at)

        SentryClock.set!(link)
        :active
      end
    end)
  end

  @doc """
  Changes one incident by `input` (`Ontic.Sentry.State`), inside `write/3`, and answers what is to do
  once the transaction holds.
  """
  @spec move!(Link.t(), Incident.t(), State.input()) :: [State.effect()]
  def move!(link, %Incident{link_id: link_id, revision: revision} = row, input)
      when link_id == link.id do
    case State.next(row, input, settings(link)) do
      :ignore ->
        []

      {changes, effects} ->
        set = [revision: revision + 1, updated_at: DateTime.utc_now()]
        same = from i in Incident, where: i.id == ^row.id and i.revision == ^revision
        {1, _} = Repo.update_all(same, set: Map.to_list(changes) ++ set)
        effects
    end
  end
end
