defmodule Ontic.Fleet.Copies.Check do
  @moduledoc """
  The check before this temporary machine ends (ontic.platform.copy_check): whether a machine
  that stays has everything, by content and not by what was noted earlier.

    * It reads every file here whole, one at a time and with pauses. One that did not change
      since is not read again.
    * Each machine that keeps copies reads its own again and says which it has, by key and
      sha256 (`answer/4`). It asks for that itself, since this one often cannot reach it.
    * A file whose content no such machine has goes once more (`again/3`).

  `status/0` looks at the files as they are at that moment, so a new write ends `:safe` at once.
  It changes nothing, and nothing here ends the machine.
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies
  alias Ontic.Fleet.Copies.{Commits, Files, Folders, Inventory, Own, Preparing, Receipt, Receipts}
  alias Ontic.Repo
  alias Ontic.Usage.ForLink

  # New files are looked for this often while a check is on.
  @pass_ms to_timeout(second: 15)
  @commits_ms to_timeout(minute: 1)

  @type status :: %{
          state: :off | :copying | :would_lose | :safe,
          at: DateTime.t(),
          left: %{files: non_neg_integer(), bytes: non_neg_integer(), records: non_neg_integer()},
          read: %{done: non_neg_integer(), bytes: non_neg_integer()},
          waits_for: [String.t()],
          usage_waits_for: [String.t()],
          older: [String.t()],
          has: %{String.t() => Own.has()},
          lost: [Inventory.item()],
          gone: [Inventory.item()],
          commits: [Commits.item() | Folders.item()] | nil,
          looked_at: DateTime.t() | nil,
          pushes: %{Path.t() => :running | String.t()},
          kept: %{conversations: non_neg_integer(), artifacts: non_neg_integer()}
        }

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Starts a check, or goes on with the one there is."
  @spec start(GenServer.server()) :: :ok
  def start(check \\ named()), do: GenServer.call(check, :start)

  @doc "Looks at Git and the folders of agents again, unless a look began after `since`."
  @spec look(DateTime.t(), GenServer.server()) :: :ok
  def look(since, check \\ named()), do: GenServer.cast(check, {:look, since})

  @doc """
  Pushes the branches of `repo` that the owner saw, by name, and of those only what the check
  listed (`Ontic.Fleet.Copies.Commits.push/2`). `pushes` says how it goes, with words when it failed.
  """
  @spec push(Path.t(), [String.t()], GenServer.server()) :: :ok
  def push(repo, names, check \\ named()), do: GenServer.cast(check, {:push, repo, names})

  @doc "Ends the check and forgets what it found."
  @spec stop(GenServer.server()) :: :ok
  def stop(check \\ named()), do: GenServer.call(check, :stop)

  @doc """
  How the check stands. `left` is what no machine has yet, `read` how much was read here,
  `waits_for` the machines that did not say yet what they have, and `older` those whose Ontic is
  too old to keep every record that waits. `lost` is what will not be copied
  and why, `gone` what has no file here any more and no copy.
  `commits` is what only Git has here (`Ontic.Fleet.Copies.Commits`) and the folders where agents
  keep files (`Ontic.Fleet.Copies.Folders`), nil until it was read, and `looked_at` when that
  look began.
  It is read again after a minute, and it does not count for `state`.
  """
  @spec status(GenServer.server()) :: status()
  def status(check \\ named()) do
    case data(check) do
      nil -> %{blank() | state: :off}
      data -> judge(Inventory.all(), data)
    end
  end

  @doc "The check `keeper` has to answer and after which of its keys it goes on, or nil."
  @spec wanted(String.t(), GenServer.server()) ::
          %{check: String.t(), after: [String.t()] | nil} | nil
  def wanted(keeper, check \\ named()) do
    with %{id: id, answers: answers} <- data(check),
         %{done?: false, after: last} <- Map.get(answers, keeper, %{done?: false, after: nil}),
         do: %{check: id, after: last},
         else: (_none_or_answered -> nil)
  end

  @doc "`keeper` has what was used here up to `mark`, or `:skipped` when it takes none of this machine."
  @spec used(String.t(), ForLink.mark() | :skipped, GenServer.server()) :: :ok
  def used(keeper, mark, check \\ named()), do: GenServer.cast(check, {:used, keeper, mark})

  @doc "`keeper` has these projects, agents and eval suites of its own."
  @spec has(String.t(), Own.has(), GenServer.server()) :: :ok
  def has(keeper, has, check \\ named()), do: GenServer.cast(check, {:has, keeper, has})

  @doc "`keeper` asks for records of these `kinds`, so it can keep no others."
  @spec takes(String.t(), [String.t()], GenServer.server()) :: :ok
  def takes(keeper, kinds, check \\ named()), do: GenServer.cast(check, {:takes, keeper, kinds})

  @doc "Keeps what `keeper` read of its copies. With `done?` that was all."
  @spec answer(
          String.t(),
          String.t(),
          [map()],
          %{after: [String.t()] | nil, done?: boolean()},
          GenServer.server()
        ) :: :ok
  def answer(keeper, id, rows, part, check \\ named()),
    do: GenServer.call(check, {:answer, keeper, id, rows, part})

  @doc "`keeper` stored `key` just now."
  @spec confirmed(String.t(), String.t(), String.t(), String.t(), GenServer.server()) :: :ok
  def confirmed(keeper, kind, key, sha, check \\ named()),
    do: GenServer.cast(check, {:confirmed, keeper, kind, key, sha})

  @doc "`keeper` could not copy `key`."
  @spec failed(String.t(), String.t(), String.t(), GenServer.server()) :: :ok
  def failed(keeper, key, why, check \\ named()),
    do: GenServer.cast(check, {:failed, keeper, key, why})

  @doc "A file whose content `keeper` does not have although it was copied, or nil."
  @spec again(String.t(), [atom()], [String.t()], GenServer.server()) :: String.t() | nil
  def again(keeper, domains, skip, check \\ named()) do
    with %{answers: %{^keeper => %{done?: true, has: has}}, read: read} <- data(check) do
      Enum.find_value(read, fn {_key, %{item: item, key: key, sha: sha}} ->
        if item.domain in domains and key not in skip and has[{Files.kind(key), key}] != sha and
             not changed?(item),
           do: key
      end)
    else
      _no_check_or_answer -> nil
    end
  end

  defp changed?(item), do: Inventory.file(item.key, item.path, item.domain)[:stamp] != item.stamp

  # A test has one of its own.
  defp named, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :name, __MODULE__)

  defp data(check) do
    if GenServer.whereis(check), do: GenServer.call(check, :data)
  end

  ## What it means

  defp blank do
    %{
      state: :copying,
      at: DateTime.utc_now(),
      left: %{files: 0, bytes: 0, records: 0},
      read: %{done: 0, bytes: 0},
      waits_for: [],
      usage_waits_for: [],
      older: [],
      has: %{},
      lost: [],
      gone: [],
      commits: nil,
      looked_at: nil,
      pushes: %{},
      kept: %{conversations: 0, artifacts: 0}
    }
  end

  defp judge(items, data) do
    keepers = Copies.keepers()
    {missed, files} = Enum.split_with(items, &is_map_key(&1, :why))
    {gone, lost} = Enum.split_with(missed, &(&1.why == :gone))
    {uncovered, files} = Enum.split_with(files, &(Map.get(keepers, &1.domain, []) == []))
    named = keepers |> Map.values() |> List.flatten() |> Enum.uniq()
    unheard = Copies.unheard()
    waits_for = unheard ++ for name <- named, not answered?(data, name), do: name
    # A machine that did not speak yet may keep them.
    {uncovered, later} = if unheard == [], do: {uncovered, []}, else: {[], uncovered}
    receipts = receipts(named)

    {failed, left} =
      files
      |> Enum.reject(&kept?(&1, keepers, data))
      |> Enum.split_with(&failed(&1, data))

    left = later ++ left

    copied =
      MapSet.new(receipts, fn {_keeper, _kind, key, _sha} -> Files.without_content(key) end)

    gone = Enum.reject(gone, &(&1.key in copied))
    records = Enum.sum(for {domain, names} <- keepers, names != [], do: waiting(names, domain))
    read = Enum.filter(files, &read?(&1, data))

    lost =
      lost ++
        Enum.map(uncovered, &Map.put(&1, :why, :uncovered)) ++
        Enum.map(failed, &Map.merge(&1, %{why: :failed, words: failed(&1, data)})) ++
        lost_there(receipts, files, data)

    behind = for name <- named, behind?(data, name), do: name

    state =
      cond do
        left != [] or records > 0 or waits_for != [] or behind != [] -> :copying
        lost != [] -> :would_lose
        true -> :safe
      end

    %{
      blank()
      | state: state,
        left: %{files: length(left), bytes: bytes(left), records: records},
        read: %{done: bytes(read), bytes: bytes(files)},
        waits_for: waits_for,
        usage_waits_for: behind,
        older: if(records > 0, do: Enum.filter(named, &older?(data, &1)), else: []),
        has: Map.take(data.has, named),
        lost: lost,
        gone: gone,
        commits: data.commits,
        looked_at: data.looked_at,
        pushes: data.pushes,
        kept: %{
          conversations: Enum.count(files, &(Files.kind(&1.key) == "transcript")),
          artifacts: Enum.count(files, &String.starts_with?(&1.key, "artifact:"))
        }
    }
  end

  defp bytes(items), do: items |> Enum.map(& &1.size) |> Enum.sum()

  # It asked, and not for every kind of record there is here, as an older Ontic does.
  defp older?(data, name) do
    asked = data.takes[name]
    asked != nil and Map.keys(Receipts.kinds()) -- asked != []
  end

  defp answered?(data, name), do: match?(%{done?: true}, data.answers[name])

  defp behind?(data, name) do
    case data.usage[name] do
      :skipped -> false
      nil -> true
      mark -> not ForLink.read?(mark)
    end
  end

  defp read?(item, data),
    do: match?(%{item: %{stamp: stamp}} when stamp == item.stamp, data.read[item.key])

  # Its content of now, on any machine that has its domain.
  defp kept?(item, keepers, data) do
    with true <- read?(item, data), %{key: key, sha: sha} <- data.read[item.key] do
      Enum.any?(keepers[item.domain], fn name ->
        get_in(data.answers, [name, :has, {Files.kind(key), key}]) == sha
      end)
    end
  end

  defp failed(item, data) do
    with %{key: key} <- data.read[item.key],
         do: data.failed[key],
         else: (_ -> data.failed[item.key])
  end

  defp waiting(names, domain), do: names |> Enum.map(&Receipts.count(&1, [domain])) |> Enum.min()

  defp receipts(names) do
    Repo.all(
      from r in Receipt,
        where: r.keeper in ^names and r.kind in ^Files.kinds() and r.sha256 != "",
        select: {r.keeper, r.kind, r.key, r.sha256}
    )
  end

  # Copied once and no longer here, and the machine that had it does not have it now.
  defp lost_there(receipts, files, data) do
    here = MapSet.new(files, fn item -> (data.read[item.key] || item).key end)

    for {key, all} <- Enum.group_by(receipts, &elem(&1, 2)),
        key not in here,
        Enum.all?(all, fn {keeper, kind, _key, sha} ->
          answered?(data, keeper) and data.answers[keeper].has[{kind, key}] != sha
        end),
        do: Inventory.missed(key, nil, :lost_there)
  end

  ## Server

  @impl GenServer
  def init(opts) do
    Ontic.Env.adopt_callers(Keyword.get(opts, :callers, []))
    Phoenix.PubSub.subscribe(Ontic.PubSub, Copies.topic())
    tasks = Keyword.get(opts, :tasks, Copies.Runner.Tasks)
    state = %{data: nil, task: nil, timer: nil, tasks: tasks, next_look: nil, since: nil}
    # After a restart it starts from the beginning.
    {:ok, state, {:continue, :preparing}}
  end

  @impl GenServer
  def handle_continue(:preparing, state),
    do: {:noreply, if(Preparing.on?(), do: begin(state), else: state)}

  @impl GenServer
  def handle_call(:start, _from, %{data: nil} = state), do: {:reply, :ok, begin(state)}

  def handle_call(:start, _from, state), do: {:reply, :ok, state}

  def handle_call(:stop, _from, state) do
    # It ends by itself after the file it reads. A kill could hit it in the middle of a query.
    if state.task do
      Process.demonitor(state.task.ref, [:flush])
      send(state.task.pid, :stop)
    end

    {:reply, :ok, %{state | data: nil, task: nil, next_look: nil, since: nil}}
  end

  def handle_call(:data, _from, state), do: {:reply, state.data, state}

  def handle_call({:answer, keeper, id, rows, part}, _from, %{data: %{id: id} = data} = state) do
    answer = Map.get(data.answers, keeper, %{has: %{}})
    # One that was stored meanwhile is newer than what was read there.
    has =
      rows |> Map.new(&{{&1.kind, &1.key}, &1.sha256}) |> Map.merge(Map.get(answer, :new, %{}))

    answer =
      Map.merge(answer, %{has: Map.merge(answer.has, has), after: part.after, done?: part.done?})

    if part.done?, do: Receipts.forget_missing(keeper, answer.has)
    {:reply, :ok, put_in(state.data.answers[keeper], answer)}
  end

  def handle_call({:answer, _keeper, _old, _rows, _part}, _from, state), do: {:reply, :ok, state}

  @impl GenServer
  def handle_cast({:confirmed, keeper, kind, key, sha}, %{data: %{} = data} = state) do
    answer = Map.get(data.answers, keeper, %{has: %{}, after: nil, done?: false})
    new = answer |> Map.get(:new, %{}) |> Map.put({kind, key}, sha)
    answer = Map.merge(answer, %{new: new, has: Map.put(answer.has, {kind, key}, sha)})

    data = %{
      data
      | answers: Map.put(data.answers, keeper, answer),
        failed: Map.delete(data.failed, key)
    }

    {:noreply, %{state | data: data}}
  end

  def handle_cast({:failed, _keeper, key, why}, %{data: %{}} = state),
    do: {:noreply, put_in(state.data.failed[key], why)}

  # One that runs now may have read a checkout before `since`, so another one follows it.
  def handle_cast({:look, since}, %{data: %{}} = state) do
    state = %{state | since: Enum.max([since, state.since || since], DateTime)}
    {:noreply, if(asked?(state), do: pass(state), else: state)}
  end

  def handle_cast({:push, repo, names}, %{data: %{commits: [_ | _] = items} = data} = state) do
    chosen = for %{kind: :branch, repo: ^repo} = item <- items, item.name in names, do: item

    if chosen == [] or data.pushes[repo] == :running do
      {:noreply, state}
    else
      check = self()
      push = fn -> send(check, {:pushed, repo, Commits.push(repo, chosen)}) end
      {:ok, _pid} = Task.Supervisor.start_child(state.tasks, push)
      {:noreply, put_in(state.data.pushes[repo], :running)}
    end
  end

  def handle_cast({:takes, keeper, kinds}, %{data: %{}} = state),
    do: {:noreply, put_in(state.data.takes[keeper], kinds)}

  def handle_cast({:has, keeper, has}, %{data: %{}} = state),
    do: {:noreply, put_in(state.data.has[keeper], has)}

  def handle_cast({:used, keeper, mark}, %{data: %{}} = state),
    do: {:noreply, put_in(state.data.usage[keeper], mark)}

  def handle_cast(_no_check, state), do: {:noreply, state}

  @impl GenServer
  def handle_info({:read, item, key, sha}, %{data: %{}} = state),
    do: {:noreply, put_in(state.data.read[item.key], %{item: item, key: key, sha: sha})}

  def handle_info({:commits, items, at, ms}, %{data: %{}} = state) do
    # In large checkouts it takes long, so it is done a tenth of the time at most.
    next = System.monotonic_time(:millisecond) + max(@commits_ms, 10 * ms)
    data = %{state.data | commits: items, looked_at: at}
    {:noreply, %{state | data: data, next_look: next}}
  end

  # What is on origin now is no longer listed once it looked again.
  def handle_info({:pushed, repo, :ok}, %{data: %{}} = state) do
    send(self(), :pass)
    {:noreply, update_in(%{state | next_look: nil}.data.pushes, &Map.delete(&1, repo))}
  end

  def handle_info({:pushed, repo, {:error, words}}, %{data: %{}} = state),
    do: {:noreply, put_in(state.data.pushes[repo], words)}

  def handle_info(:pass, state), do: {:noreply, pass(%{state | timer: nil})}
  def handle_info(:copies_changed, state), do: {:noreply, pass(state)}

  def handle_info({ref, read?}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    # What was read now may have to go once more, and a turn can be counted after the last run.
    # A title can change too, with no turn that says so.
    if read? or (state.data && (records_wait?(state.data) or any_behind?(state.data))),
      do: Copies.changed()

    # A look was asked for while an older one ran.
    if state.data && asked?(state), do: send(self(), :pass)
    {:noreply, later(%{state | task: nil})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _why}, %{task: %Task{ref: ref}} = state),
    do: {:noreply, later(%{state | task: nil})}

  def handle_info(_message, state), do: {:noreply, state}

  defp any_behind?(data), do: Enum.any?(Map.keys(data.usage), &behind?(data, &1))

  # Those that an older Ontic does not take wait until it is updated, and asking again is no use.
  defp records_wait?(data) do
    Enum.any?(Copies.keepers(), fn {domain, names} ->
      Enum.any?(names, &(not older?(data, &1) and Receipts.count(&1, [domain]) > 0))
    end)
  end

  defp begin(state) do
    Copies.changed()

    pass(%{
      state
      | data: %{
          id: Ecto.UUID.generate(),
          read: %{},
          answers: %{},
          failed: %{},
          usage: %{},
          takes: %{},
          has: %{},
          commits: nil,
          looked_at: nil,
          pushes: %{}
        }
    })
  end

  defp later(%{data: nil} = state), do: state

  defp later(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :pass, @pass_ms)}
  end

  defp asked?(%{since: nil}), do: false
  defp asked?(%{data: %{looked_at: nil}}), do: true
  defp asked?(%{since: since, data: data}), do: DateTime.before?(data.looked_at, since)

  defp pass(%{data: %{read: read}, task: nil} = state) do
    check = self()
    now = System.monotonic_time(:millisecond)
    commits? = state.next_look == nil or state.next_look < now or asked?(state)

    %{
      state
      | task: Task.Supervisor.async_nolink(state.tasks, fn -> read(check, read, commits?) end)
    }
  end

  defp pass(state), do: state

  # Reads what is new or changed, and says whether there was any.
  defp read(check, read, commits?) do
    Process.flag(:priority, :low)

    any? = files(check, read)

    if commits? and not stopped?() do
      at = DateTime.utc_now()
      {us, items} = :timer.tc(fn -> Commits.look() ++ Folders.look(Inventory.all()) end)
      send(check, {:commits, items, at, div(us, 1000)})
    end

    any?
  end

  defp files(check, read) do
    Inventory.all()
    |> Enum.filter(&(is_map_key(&1, :stamp) and not read?(&1, %{read: read})))
    |> Enum.reduce_while(false, fn item, _any ->
      if stopped?() do
        {:halt, true}
      else
        case Inventory.read(item) do
          {:ok, key, sha} -> send(check, {:read, item, key, sha})
          {:error, "" <> _ = words} -> failed("here", item.key, words, check)
          # It changes now. The next pass reads it.
          {:error, _why} -> :ok
        end

        {:cont, true}
      end
    end)
  end

  defp stopped? do
    receive do
      :stop -> true
    after
      0 -> false
    end
  end
end
