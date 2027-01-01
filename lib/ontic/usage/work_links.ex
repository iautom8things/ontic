defmodule Ontic.Usage.WorkLinks do
  @moduledoc """
  Which pull request a session worked on, and when (ontic.usage.work_links), so that what it used
  counts for that one.

  It is a short log: a session `opened` a pull request or `touched` one, and a pull request
  `merged` or `closed`. The sessions, the workers and `usage_entries` hold all else, and stay for
  good. A watch of a pull request goes 60 days after it ended, so its end and its title are kept
  here. The ticket of a session is not in it: its worker says that.

  What linked machines tell of their sessions is in a table of its own with the same columns
  (`Ontic.Usage.LinkedWork`). `log/1` reads both.

  `spans/1` is the rule for time. Use counts for the pull request that is open at that moment, the
  one touched last when there are several. With none open it counts for the next one the session
  opens, as it is being written. What fits none has none, and no use counts twice.
  """
  use Ontic, :schema

  import Ecto.Query
  import Ontic.Repo.Dialect, only: [one_of: 2]

  require Logger

  alias Ontic.PrWatcher.Watch
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Track, Worker}

  schema "usage_work_links" do
    field :session_id, Ecto.UUID
    field :repo_slug, :string
    field :pr_number, :integer
    field :event, Ecto.Enum, values: [:opened, :touched, :merged, :closed]
    field :title, :string
    field :at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
  @type pull :: {repo :: String.t(), pos_integer()}
  @type span :: %{from: DateTime.t() | nil, to: DateTime.t() | nil, pull: pull() | nil}

  ## What a session does

  @doc """
  Keeps what a completed `call` of `session` did to a pull request. It writes beside the session,
  so the turn never waits for it and never fails with it.
  """
  @spec note(Session.t(), map() | nil) :: :ok
  def note(%Session{id: id}, %{name: name, input: %{} = input, output: output}) do
    command = input["command"] || input["cmd"]

    if is_binary(command) and Track.shell?(name) do
      opened = Track.opened(command, output)
      touched = Track.touched(command)
      if opened != [] or touched != [], do: beside(id, opened, touched, DateTime.utc_now())
    end

    :ok
  end

  def note(_session, _call), do: :ok

  defp beside(id, opened, touched, at) do
    Task.Supervisor.start_child(Ontic.Ops.Health.Tasks, fn ->
      try do
        for {repo, number} <- opened, do: opened!(id, repo, number, at)
        for what <- touched, do: touched!(id, what, at)
      rescue
        error ->
          Logger.warning(
            "session #{id} worked on a pull request that was not kept: #{Exception.message(error)}"
          )
      end
    end)
  end

  @doc "Session `id` opened the pull request. The first word of it counts."
  @spec opened!(Ecto.UUID.t(), String.t(), pos_integer(), DateTime.t()) :: :ok
  def opened!(id, repo, number, at),
    do: insert!(%{session_id: id, repo_slug: repo, pr_number: number, event: :opened, at: at})

  @doc """
  Session `id` did something to a pull request that it named: by number, with its repo or nil, or
  by the branch it pushed. Without a repo it is one that the session knows. It is kept only when
  it says something new, so a long piece of work on one pull request is one row.
  """
  @spec touched!(
          Ecto.UUID.t(),
          {String.t() | nil, pos_integer()} | {:branch, [String.t()]},
          DateTime.t()
        ) ::
          :ok
  def touched!(id, what, at) do
    log = log([id])

    with {repo, number} <- known(what, log),
         false <- current(log, at) == {repo, number} do
      insert!(%{session_id: id, repo_slug: repo, pr_number: number, event: :touched, at: at})
    else
      _nothing_new -> :ok
    end
  end

  defp known({"" <> _ = repo, number}, _log), do: {repo, number}

  defp known({nil, number}, log),
    do: Enum.find_value(log, fn l -> if l.pr_number == number, do: pull(l) end)

  defp known({:branch, names}, log) do
    pulls = log |> Enum.map(&pull/1) |> Enum.uniq()
    numbers = Enum.map(pulls, &elem(&1, 1))

    from(w in Watch,
      where: w.pr_number in ^numbers,
      select: {w.repo_slug, w.pr_number, w.details}
    )
    |> Repo.all()
    |> Enum.find_value(fn {repo, number, details} ->
      if details["head_ref"] in names and {repo, number} in pulls, do: {repo, number}
    end)
  end

  ## What becomes of a pull request

  @doc "Keeps the end of the pull request of `watch`, in the transaction that writes it there."
  @spec ended!(Watch.t()) :: Watch.t()
  def ended!(%Watch{status: status} = watch) when status in [:merged, :closed] do
    insert!(%{
      repo_slug: watch.repo_slug,
      pr_number: watch.pr_number,
      event: status,
      title: title(watch),
      at: watch.state_changed_at || watch.updated_at
    })

    watch
  end

  def ended!(watch), do: watch

  defp title(watch) do
    case (watch.details || %{})["title"] do
      "" <> _ = title -> String.slice(title, 0, 200)
      _none -> nil
    end
  end

  defp insert!(row) do
    # One that was closed, opened again and closed once more ended the second time. A linked
    # machine reads on by id (`Ontic.Usage.ForLink`), so a new one brings it there.
    later =
      from l in __MODULE__,
        where: l.event == :closed and l.at < fragment("EXCLUDED.at"),
        update: [set: [id: fragment("EXCLUDED.id"), at: fragment("EXCLUDED.at")]]

    Repo.insert_all(__MODULE__, [Map.put(row, :id, Ecto.UUID.generate(version: 7))],
      on_conflict: later,
      conflict_target:
        {:unsafe_fragment, "(repo_slug, pr_number, event) WHERE event <> 'touched'"}
    )

    :ok
  end

  @doc """
  Keeps what the watches still know: the ends, and for each worker the pull request on its row,
  opened when its watch began. It runs after the start and before old watches go, and adds only
  what is not there.
  """
  @spec fill() :: :ok
  def fill do
    ended =
      from w in Watch,
        left_join: l in __MODULE__,
        on: l.repo_slug == w.repo_slug and l.pr_number == w.pr_number and l.event == w.status,
        where: w.status in [:merged, :closed] and is_nil(l.id),
        order_by: w.state_changed_at

    for watch <- Repo.all(ended), do: ended!(watch)

    opened =
      from w in Watch,
        join: k in Worker,
        on: k.ticket_ref == w.target_ref and k.pr_number == w.pr_number,
        left_join: l in __MODULE__,
        on: l.repo_slug == w.repo_slug and l.pr_number == w.pr_number and l.event == :opened,
        where: w.target_kind == :worker and is_nil(l.id) and not is_nil(k.session_id),
        order_by: w.inserted_at,
        select: {k.session_id, w.repo_slug, w.pr_number, w.inserted_at}

    for {id, repo, number, at} <- Repo.all(opened), do: opened!(id, repo, number, at)
    :ok
  end

  ## The rule for time

  @doc "All that this machine saw of `pulls`. What linked ones tell is not in it."
  @spec of([pull()]) :: [t()]
  def of(pulls) do
    numbers = pulls |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    links = Repo.all(from l in __MODULE__, where: l.pr_number in ^numbers)
    pulls = MapSet.new(pulls)
    Enum.filter(links, &(pull(&1) in pulls))
  end

  @doc """
  What `sessions`, here or of a linked machine, did and the ends of those pull requests, the
  oldest first.
  """
  @spec log([Ecto.UUID.t()]) :: [t()]
  def log(sessions) do
    own = everywhere(&from(l in &1, where: one_of(l.session_id, ^sessions)))
    pulls = MapSet.new(own, &pull/1)
    numbers = own |> Enum.map(& &1.pr_number) |> Enum.uniq()

    ends =
      everywhere(&from(l in &1, where: l.event in [:merged, :closed] and l.pr_number in ^numbers))

    Enum.sort_by(
      own ++ Enum.filter(ends, &(pull(&1) in pulls)),
      &{DateTime.to_unix(&1.at, :microsecond), &1.id}
    )
  end

  defp everywhere(query) do
    Repo.all(query.(__MODULE__)) ++ Repo.all(query.({"usage_linked_work", __MODULE__}))
  end

  @doc "Every session, here or of a linked machine, that worked on a pull request."
  @spec sessions() :: [Ecto.UUID.t()]
  def sessions do
    (&from(l in &1, where: not is_nil(l.session_id), distinct: true, select: l.session_id))
    |> everywhere()
    |> Enum.uniq()
  end

  @doc """
  The time of a conversation told apart by pull request, from `log/1` of its sessions. The spans
  follow each other without a gap, from nil, before all, to nil, now and after.
  """
  @spec spans([t()]) :: [span()]
  def spans(log) do
    times = log |> Enum.map(& &1.at) |> Enum.uniq()

    Enum.zip([nil | times], times ++ [nil])
    |> Enum.map(fn {from, to} -> %{from: from, to: to, pull: current(log, from)} end)
    |> Enum.chunk_by(& &1.pull)
    |> Enum.map(fn same -> %{hd(same) | to: List.last(same).to} end)
  end

  # The pull request that counts from the moment `at` on. A merge ends one for good. One that was
  # closed is open again once the session touches it.
  defp current(log, at) do
    {past, next} = Enum.split_with(log, &(at != nil and DateTime.compare(&1.at, at) != :gt))

    open =
      Enum.reduce(past, [], fn link, open ->
        rest = List.delete(open, pull(link))
        merged? = Enum.any?(past, &(&1.event == :merged and pull(&1) == pull(link)))
        if link.event in [:merged, :closed] or merged?, do: rest, else: [pull(link) | rest]
      end)

    List.first(open) || Enum.find_value(next, &if(&1.event == :opened, do: pull(&1)))
  end

  @doc "The pull request of a row."
  @spec pull(t()) :: pull()
  def pull(link), do: {link.repo_slug, link.pr_number}
end
