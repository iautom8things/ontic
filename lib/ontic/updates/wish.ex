defmodule Ontic.Updates.Wish do
  @moduledoc """
  The owner's one tap for an update on all machines, kept until every machine took it
  (ontic.web.shell.req.update_everywhere). So a restart here loses nothing, and a machine that
  is off takes the build when it is back.

  `machines` has one entry for each machine by its name. `step/4` says what an updater is to
  do next for its entry. It is a function of what the updater says, so it can go on from any
  point, also after the restart of either machine.

  The owner approved the release files of `changes` and nothing else. A build whose files they
  did not see is never approved, and the approval names the build they did see: the updater
  compares the contents and lets a newer build in only when its files are the same.

  History keeps each tap, who made it and when, and not the row: the machines write their steps
  into it every few seconds, and nobody reads an old one.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    audited: false,
    system_only: [:version, :changes, :machines, :asked_by]

  import Ecto.Query

  alias Ontic.{Ledger, Repo}
  alias Ontic.Updates.Updater

  @type t :: %__MODULE__{}

  @typedoc """
  Where one machine stands, as it is kept in JSON: its `stage` and `why`, what it was asked last
  (`did`) and when (`at`), what it `said` when it refused, when it began (`since`), what its updater's last switch was before
  (`last`), and the builds approved there. `held` is what it waits for that nobody here can
  hurry: a `build` for its system, or the end of GitHub's `limit`. `first` is this machine,
  asked by another one that waits for it. `tap` is when the owner tapped, where that is not when
  it began, and `now` that they want no wait for quiet. `theirs` is a machine that another one asked.
  `retry` is the id of the owner's tap on Retry, which goes along with the ask for it, and `retried`
  are the last ones that another machine sent here.
  """
  @type entry :: %{optional(String.t()) => term()}

  @commit ~r/\A[0-9a-f]{40}\z/
  # Seconds. An updater begins within a few, and a whole update takes some minutes.
  @begins 180
  @taken 60
  @ends 45 * 60
  # So long a tap waits for the agents to pause.
  @quiet 30 * 60
  # GitHub answers 60 questions an hour to all machines behind one address, and each ask costs
  # one or more.
  @again %{"build" => 5 * 60, "limit" => 15 * 60}

  schema "update_wishes" do
    field :version, :string
    field :changes, {:array, :map}, default: []
    field :machines, :map, default: %{}
    field :asked_by, :string
    field :ended_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The wish that is under way, or nil."
  @spec open() :: t() | nil
  def open, do: Repo.one(from w in __MODULE__, where: is_nil(w.ended_at))

  @doc "Keeps `fields` as the wish under way. With `old` it ends that one in the same step."
  @spec put(Ledger.actor(), t() | nil, map()) :: {:ok, t()} | {:error, term()}
  def put(actor, old, fields) do
    kept(actor, "Update every machine to #{fields.version}", fn ->
      if old, do: Repo.update!(ended(old))
      %__MODULE__{} |> Ecto.Changeset.change(fields) |> Repo.insert()
    end)
  end

  @doc "Writes `fields` of the wish under way."
  @spec update(Ledger.actor(), t(), map()) :: {:ok, t()} | {:error, term()}
  def update(actor, wish, fields) do
    kept(actor, "Go on with the update to #{wish.version}", fn ->
      wish |> Ecto.Changeset.change(fields) |> Repo.update()
    end)
  end

  @doc "Ends the wish: every machine took it."
  @spec finish(t()) :: {:ok, t()} | {:error, term()}
  def finish(wish), do: Repo.update(ended(wish))

  defp ended(wish), do: Ecto.Changeset.change(wish, ended_at: DateTime.utc_now())

  # What Ontic does on its own is no tap.
  defp kept({:system, _name}, _reason, fun), do: Repo.transact(fun)

  defp kept(actor, reason, fun) do
    with {:ok, {_change, wish}} <- Ledger.transact(actor, reason, fn _change -> fun.() end),
         do: {:ok, wish}
  end

  @doc """
  The build and the release files that another machine's owner saw, from its request, and
  whether they want no wait for quiet. `retry` is the id of a tap on Retry, or nil. Nil when one of them is not what an updater could have said.
  """
  @spec read(map()) ::
          %{version: String.t(), changes: [map()], now: boolean(), retry: String.t() | nil} | nil
  def read(%{"version" => version, "changes" => changes} = params)
      when is_binary(version) and is_list(changes) and length(changes) <= 20 do
    if match?({:ok, _}, Version.parse(version)) and Enum.all?(changes, &change?/1),
      do: %{
        version: version,
        changes: Enum.map(changes, &Map.take(&1, ["commit", "files"])),
        now: params["now"] == true,
        retry: with({:ok, id} <- Ecto.UUID.cast(params["retry"]), do: id, else: (_none -> nil))
      }
  end

  def read(_params), do: nil

  defp change?(%{"commit" => commit, "files" => [_ | _] = files})
       when is_binary(commit) and length(files) <= 100,
       do: commit =~ @commit and Enum.all?(files, &(is_binary(&1) and byte_size(&1) <= 500))

  defp change?(_other), do: false

  @doc "Whether `version` is newer than `than`. A build without a version is neither."
  @spec newer?(String.t() | nil, String.t() | nil) :: boolean()
  def newer?(version, than) when is_binary(version) and is_binary(than) do
    with {:ok, version} <- Version.parse(version), {:ok, than} <- Version.parse(than) do
      Version.compare(version, than) == :gt
    else
      :error -> false
    end
  end

  def newer?(_version, _than), do: false

  @doc "Whether the build that runs is `version` or newer."
  @spec reached?(Updater.status(), String.t()) :: boolean()
  def reached?(%{runs: %{version: runs}}, version),
    do: runs == version or newer?(runs, version)

  @doc """
  What comes next for one machine: its entry, and the action its updater is to take now. It
  waits until the agents pause, at most 30 minutes from the tap, and not at all after a tap on
  Now. Then it restarts anyway, and the agents go on after it. `machines` are those that take the
  same builds, as `Ontic.Updates.Updater.machines/1` calls them, or nil when unknown.
  """
  @spec step(entry(), Updater.status(), t(), DateTime.t(), String.t() | nil) ::
          {entry(), Updater.action() | nil}
  def step(entry, status, wish, now, machines \\ nil) do
    held = held(entry, status)
    entry = entry |> begun(status, now) |> let_go(held, now)
    waiting = status.waiting

    cond do
      reached?(status, wish.version) ->
        {stage(entry, "done"), nil}

      failed_since?(status, entry) ->
        {stage(entry, "failed", status.last.text || "The old build runs again."), nil}

      held != nil ->
        hold(entry, held, status, held_words(held, wish.version, machines), now)

      age(entry["since"], now) > @ends ->
        {stage(entry, "failed", "It did not finish."), nil}

      status.work == :waiting ->
        wait(entry, status, now)

      status.work != nil ->
        {stage(entry, "updating"), nil}

      match?(%{why: :approval}, waiting) ->
        approve(entry, waiting, wish, now)

      entry["did"] == nil ->
        act(entry, :now, now)

      match?(%{why: :quiet}, waiting) and entry["said"] == nil ->
        wait(entry, status, now)

      entry["said"] != nil and age(entry["at"], now) > @taken ->
        {stage(entry, "failed", entry["said"]), nil}

      age(entry["at"], now) < @begins ->
        {entry, nil}

      true ->
        {stage(entry, "failed", why(waiting)), nil}
    end
  end

  # An updater can give up its own wait after some minutes. Then it is asked again.
  defp wait(entry, %{work: work, waiting: waiting}, now) do
    # Only a wait for quiet is worth asking again soon. Each other ask can cost a question to GitHub.
    pace = if match?(%{why: :quiet}, waiting), do: @taken, else: @again["build"]
    since = age(entry["at"], now)

    cond do
      not hurry?(entry, now) and (work != nil or since < @again["build"]) ->
        {stage(entry, "updating"), nil}

      not hurry?(entry, now) ->
        act(entry, :now, now)

      entry["did"] == "restart" and since < pace ->
        {entry, nil}

      true ->
        act(entry, :restart, now)
    end
  end

  defp hurry?(entry, now),
    do: entry["now"] == true or age(entry["tap"] || entry["since"], now) >= @quiet

  # Nothing of a machine that was not asked yet counts, since what it says can be old. An updater
  # that looks by itself says only that nothing is newer, so what was held stays held.
  defp held(%{"did" => _} = entry, %{work: work, waiting: waiting}) when work != :installing do
    case waiting do
      %{why: :limit} -> "limit"
      %{why: why} when why in [:building, :tests_failed] and work == nil -> "build"
      %{why: why} when why in [:building, :tests_failed] -> entry["held"]
      nil -> if entry["held"], do: "build"
      _other -> nil
    end
  end

  defp held(_entry, _status), do: nil

  # The time it was held is none of the update's own.
  defp let_go(%{"held" => _} = entry, nil, now),
    do: entry |> Map.drop(["held", "said", "tap"]) |> Map.put("since", stamp(now))

  defp let_go(entry, _held, _now), do: entry

  defp hold(entry, held, status, words, now) do
    {entry, action} =
      if status.work == nil and age(entry["at"], now) > @again[held],
        do: act(entry, :now, now),
        else: {entry, nil}

    {entry |> stage("updating", words) |> Map.put("held", held), action}
  end

  defp held_words("limit", _version, _machines), do: Updater.limit()

  defp held_words("build", version, machines) do
    "#{version} is not out for #{machines || "this machine's system"} yet. " <>
      "It takes the next build as soon as there is one."
  end

  # The words of a wait for quiet count the agents, which not every linked machine may read.
  defp why(%{why: why, text: text}) when why != :quiet and is_binary(text), do: text
  defp why(_nothing), do: "It did not begin."

  defp begun(%{"since" => _} = entry, _status, _now), do: entry

  defp begun(entry, status, now),
    do: Map.merge(entry, %{"since" => stamp(now), "last" => last_at(status)})

  defp last_at(%{last: %{at: at}}), do: stamp(at)
  defp last_at(_status), do: nil

  # Compared with what stood there before, so the clocks of two machines do not matter.
  defp failed_since?(%{last: %{ok: false}} = status, entry), do: last_at(status) != entry["last"]
  defp failed_since?(_status, _entry), do: false

  defp approve(entry, waiting, wish, now) do
    seen = seen(waiting, wish.changes)
    approved = entry["approved"] || []

    cond do
      seen == nil ->
        {stage(entry, "asks", "Its release files changed after your tap."), nil}

      seen not in approved ->
        act(Map.put(entry, "approved", [seen | approved]), {:approve, seen}, now)

      age(entry["at"], now) < @taken ->
        {entry, nil}

      entry["said"] != nil ->
        {stage(entry, "failed", entry["said"]), nil}

      true ->
        {stage(entry, "asks", "Its release files changed after your tap."), nil}
    end
  end

  # The build the owner saw: this one, or another with every file that this one changes.
  # The same commit counts on purpose also where a machine on an older build lists more files.
  # The owner approved that commit, whichever build it replaces.
  defp seen(%{commit: commit, files: files}, changes) do
    seen =
      Enum.find(changes, &(&1["commit"] == commit)) ||
        (files != [] && Enum.find(changes, &(files -- &1["files"] == [])))

    if seen, do: seen["commit"]
  end

  defp act(entry, action, now) do
    did = if is_tuple(action), do: "approve", else: Atom.to_string(action)
    entry = entry |> Map.delete("said") |> stage("updating")
    {Map.merge(entry, %{"did" => did, "at" => stamp(now)}), action}
  end

  @doc """
  The entry of a machine that answered an action with `text`. An older Ontic says so also when
  its updater took the action and only could not say how it stands. So what the updater does
  counts, and the words count when it did not begin within a minute.
  """
  @spec said(entry(), String.t()) :: entry()
  def said(entry, text), do: Map.put(entry, "said", text)

  @doc "The entry at `stage`, with the reason a person reads."
  @spec stage(entry(), String.t(), String.t() | nil) :: entry()
  def stage(entry, stage, why \\ nil), do: Map.merge(entry, %{"stage" => stage, "why" => why})

  @doc "A new entry of this machine for a tap at `now`. It can begin later, after the others."
  @spec tapped(DateTime.t()) :: entry()
  def tapped(now), do: %{"tap" => stamp(now)}

  @doc "The entry once the owner wants no wait for quiet."
  @spec hurry(entry()) :: entry()
  def hurry(entry), do: Map.put(entry, "now", true)

  @doc "A new entry of a linked machine for a tap on Retry, with an id of its own."
  @spec retry() :: entry()
  def retry, do: %{"retry" => Ecto.UUID.generate()}

  @doc "The entry once the tap `id` on Retry came from another machine. It counts once."
  @spec retried(entry(), String.t() | nil) :: entry()
  def retried(entry, nil), do: entry

  def retried(entry, id),
    do: Map.put(entry, "retried", Enum.take(Enum.uniq([id | entry["retried"] || []]), 5))

  @doc "The entry of a machine that was asked for the whole update at `now`."
  @spec sent(entry(), DateTime.t()) :: entry()
  def sent(entry, now),
    do: entry |> stage("updating") |> Map.merge(%{"did" => "update", "at" => stamp(now)})

  @doc "Seconds from the kept time `at` to `now`, 0 without one."
  @spec age(String.t() | nil, DateTime.t()) :: integer()
  def age(nil, _now), do: 0

  def age(at, now) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> DateTime.diff(now, at)
      _unreadable -> 0
    end
  end

  @doc "How long a machine may take to begin, in seconds."
  @spec begins() :: pos_integer()
  def begins, do: @begins

  defp stamp(time), do: DateTime.to_iso8601(time)
end
