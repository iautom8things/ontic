defmodule Ontic.Terminals do
  @moduledoc """
  The terminals of a conversation (ontic.terminals): a thread, an agent's own chat or a worker, by
  the key that `Ontic.Threads.Starter.key/1` has for it. A backend keeps the program and its screen
  (`Ontic.Terminals.Backend`), a row says whose it is (`Ontic.Terminals.Terminal`), and a Hub
  brings it to everybody who watches (`Ontic.Terminals.Hub`).

  `config :ontic, Ontic.Terminals, backends: [{"name", Module}]` lists the backends, the one to
  prefer first. `{"terminals": {"backend": "tmux"}}` in a host's `host.json` puts another one first.
  A terminal stays on the backend that made it. One that is installed and stopped is started, and
  when that fails no terminal opens on the next one in silence.

  Every machine has terminals until the owner turns them off on /instances. Then no page shows one
  and no agent has a tool for them. `on?` beside the backends wins over that, for tests.
  """
  require Logger

  import Ecto.Query

  alias Ontic.Agents.Agent
  alias Ontic.{Repo, Settings, Threads, Workers}
  alias Ontic.Terminals.Terminal
  alias Ontic.Threads.Thread

  @size {80, 24}
  @most 4

  @typedoc "`thread:<id>`, `chat:<agent id>` or `worker:<ticket ref>`."
  @type key :: String.t()

  @typedoc """
  What a new terminal needs beside its conversation: who opened it, and the folder it starts in.
  `:launch` is the owner's shell unless it names a program.
  """
  @type attrs :: %{
          required(:origin) => :human | :run_in_terminal | :agent,
          required(:cwd) => String.t(),
          optional(:project_id) => Ecto.UUID.t() | nil,
          optional(:title) => String.t(),
          optional(:size) => Ontic.Terminals.Backend.size() | nil,
          optional(:launch) => :shell | {:command, [String.t(), ...]}
        }

  @doc "Whether this machine has terminals: its pages show them, and agents and links can have them."
  @spec on?() :: boolean()
  def on?, do: Keyword.get_lazy(Ontic.Env.get(__MODULE__, []), :on?, &saved_on?/0)

  # bin/ontic-ship asks from a release eval, which has no database.
  defp saved_on? do
    GenServer.whereis(Repo.get_dynamic_repo()) != nil and
      Settings.Resolve.committed()["terminals"].value
  end

  @doc """
  Turns terminals on or off for this machine. The owner can, and an agent they asked, through
  `Ontic.Tools.Machine`. It ends no terminal: what runs in one goes on.
  """
  @spec switch(Ontic.Ledger.actor(), boolean()) :: :ok | {:error, term()}
  def switch(actor, on?) when is_boolean(on?) do
    if Settings.switches?(actor),
      do: with({:ok, _} <- save(actor, on?, 2), do: Settings.Resolve.catch_up()),
      else: {:error, :owner_only}
  end

  # Another change of the settings can land between the read and the write.
  defp save(actor, on?, tries) do
    head = Settings.current(:workspace)

    case Settings.put(actor, :workspace, "terminals", on?, (head && head.version) || 0) do
      {:error, {:stale, _}} when tries > 1 -> save(actor, on?, tries - 1)
      result -> result
    end
  end

  @doc "Tells pages, streams and open sockets that the owner turned terminals on or off."
  @spec switched(boolean()) :: :ok | {:error, term()}
  def switched(on?),
    do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:terminals_switched, on?})

  @doc "Whether the owner on the linked machine `name` may reach the terminals here."
  @spec for_link?(String.t()) :: boolean()
  def for_link?(name), do: on?() and Ontic.Instances.may_terminal_here?(name)

  @doc "The name of the app in which a backend's terminals can be open too, or nil."
  @spec app(Terminal.t()) :: String.t() | nil
  def app(%Terminal{backend: "rex"}), do: "Rex"
  def app(%Terminal{}), do: nil

  @doc "How many open terminals a conversation has at most."
  def most, do: @most

  @doc "Where `{:terminals_changed, key}` is told when a terminal opens, ends or is shared."
  def topic, do: Ontic.Env.test_topic("terminals")

  @doc "The key of the conversation that a terminal is of."
  @spec key(Terminal.t()) :: key()
  def key(%{thread_id: "" <> _ = id}), do: "thread:" <> id
  def key(%{agent_id: "" <> _ = id}), do: "chat:" <> id
  def key(%{ticket_ref: "" <> _ = ref}), do: "worker:" <> ref

  defp whose("thread:" <> id), do: [thread_id: id]
  defp whose("chat:" <> id), do: [agent_id: id]
  defp whose("worker:" <> ref), do: [ticket_ref: ref]

  @doc "The open terminals of a conversation, the oldest first."
  @spec list(key()) :: [Terminal.t()]
  def list(key), do: key |> of() |> where([t], is_nil(t.closed_at)) |> Repo.all()

  @doc """
  What the list of a conversation shows: the open terminals, and those whose program ended with a failure
  until `forget/1`.
  """
  @spec shown(key()) :: [Terminal.t()]
  def shown(key) do
    key
    |> of()
    |> where([t], is_nil(t.closed_at) or t.last_exit_code != 0)
    |> Repo.all()
  end

  defp of(key), do: from(t in Terminal, where: ^whose(key), order_by: [asc: t.inserted_at])

  @doc "The terminal `id` of a conversation, open or ended, or nil."
  @spec one(key(), Ecto.UUID.t()) :: Terminal.t() | nil
  def one(key, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         do: key |> of() |> where([t], t.id == ^id) |> Repo.one(),
         else: (:error -> nil)
  end

  @doc "The open terminals of this machine and those that ended in the last day, the oldest first."
  @spec recent() :: Ecto.Query.t()
  def recent do
    day = DateTime.add(DateTime.utc_now(), -1, :day)
    from t in Terminal, where: is_nil(t.closed_at) or t.closed_at > ^day, order_by: t.inserted_at
  end

  @doc """
  Which of `terminals` gets the code of a message: the one the owner is `at`, else the last that is
  theirs, and never one that an agent opened.
  """
  @spec theirs([Terminal.t()], Ecto.UUID.t() | nil) :: Terminal.t() | nil
  def theirs(terminals, at) do
    theirs = Enum.filter(terminals, &(&1.closed_at == nil and &1.origin != :agent))
    Enum.find(theirs, &(&1.id == at)) || List.last(theirs)
  end

  @doc "The title of the next terminal the owner opens: shell, then shell 2."
  @spec next_title([Terminal.t()]) :: String.t()
  def next_title(terminals) do
    taken = Enum.map(terminals, & &1.title)
    Enum.find(["shell" | Enum.map(2..99, &"shell #{&1}")], "shell", &(&1 not in taken))
  end

  @doc "Lets agents read a terminal and propose commands there, or takes that back."
  @spec share(Terminal.t(), :private | :read) :: :ok
  def share(%Terminal{id: id} = terminal, access) when access in [:private, :read] do
    Repo.update_all(from(t in Terminal, where: t.id == ^id), set: [access: access])
    Ontic.Terminals.Hub.look_again(id)
    changed(key(terminal))
  end

  @doc "Takes an ended terminal out of the list."
  @spec forget(Terminal.t()) :: :ok
  def forget(%Terminal{id: id} = terminal) do
    Repo.delete_all(from t in Terminal, where: t.id == ^id and not is_nil(t.closed_at))
    changed(key(terminal))
  end

  @doc """
  What the backend knows of a terminal now. One that is gone while no Hub follows it, such as one
  that the owner closed in the app of its backend, gets its row closed, since nobody else tells.
  """
  @spec facts(Terminal.t()) :: {:ok, Ontic.Terminals.Backend.facts()} | {:error, term()}
  def facts(%Terminal{} = terminal) do
    with {:ok, backend} <- backend(terminal),
         {:error, :gone} = gone <- backend.facts(terminal.backend_ref) do
      if Ontic.Terminals.Supervisor.whereis(terminal.id) == nil, do: closed(terminal.id, nil)
      gone
    end
  end

  @doc "Says that a terminal of the conversation came, ended or was shared, or what waits beside one."
  @spec changed(key()) :: :ok | {:error, term()}
  def changed(key),
    do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:terminals_changed, key})

  @doc "The open terminal `id`, or nil."
  @spec get(Ecto.UUID.t()) :: Terminal.t() | nil
  def get(id), do: Repo.one(from t in Terminal, where: t.id == ^id and is_nil(t.closed_at))

  @doc """
  Opens a terminal in the conversation `key`, whose domain is `domain`, on the first backend that can be used
  here. `:unavailable` says that there is none, `{:stopped, why}` that it is installed and did not start
  (`Ontic.Terminals.Setup`), and `:full` that the conversation has as many as it can.
  """
  @spec create(key(), :work | :personal, attrs()) ::
          {:ok, Terminal.t()}
          | {:error, :unavailable | {:stopped, String.t() | :app} | :full | term()}
  def create(key, domain, attrs) do
    # Two at once would each start the backend, make a tab of their own, and one too many.
    :global.trans({{__MODULE__, topic()}, self()}, fn -> open(key, domain, attrs) end, [node()])
  end

  defp open(key, domain, attrs) do
    id = Ecto.UUID.generate(version: 7)

    spec = %{
      idempotency_key: id,
      domain: domain,
      title: attrs[:title],
      cwd: attrs.cwd,
      launch: Map.get(attrs, :launch, :shell),
      size: attrs[:size] || @size
    }

    with :ok <- room(key),
         {:ok, name, backend} <- usable(),
         {:ok, ref} <- backend.create(Map.merge(spec, place(key, domain, name))) do
      row = %{
        id: id,
        project_id: attrs[:project_id],
        domain: domain,
        backend: name,
        backend_ref: ref,
        origin: attrs.origin,
        title: attrs[:title],
        cwd: attrs.cwd
      }

      # A program without a row would run on with nobody who knows of it.
      case key |> whose() |> Enum.into(row) |> Terminal.new() |> Repo.insert() do
        {:ok, terminal} ->
          changed(key)
          {:ok, terminal}

        error ->
          backend.close(ref)
          error
      end
    end
  end

  @doc """
  The size that a page says its terminals have, or nil when it says none that can be. A shell that
  starts at that size has no long lines to fold when its page shows it.
  """
  @spec size(term(), term()) :: Ontic.Terminals.Backend.size() | nil
  def size(cols, rows) when cols in 20..1_000 and rows in 4..1_000, do: {cols, rows}
  def size(_cols, _rows), do: nil

  # One that the owner ended in the app of its backend takes no place.
  defp room(key) do
    open = list(key)
    if length(open) < @most or Enum.any?(open, &ended?/1), do: :ok, else: {:error, :full}
  end

  defp ended?(terminal), do: facts(terminal) == {:error, :gone}

  # Where a backend with an app of its own shows the terminal there.
  defp place(key, domain, backend) do
    last =
      from t in Terminal,
        where: t.backend == ^backend,
        order_by: [desc: t.inserted_at],
        limit: 1,
        select: t.backend_ref

    %{
      tab: tab(name(key), domain),
      beside: for(%{backend: ^backend, backend_ref: ref} <- list(key), do: ref),
      last: Repo.one(last)
    }
  end

  defp tab(name, domain) do
    if length(Ontic.Instances.local_domains()) > 1, do: "#{name} (#{domain})", else: name
  end

  defp name("chat:" <> id), do: Repo.get!(Agent, id).name
  defp name("worker:" <> ref), do: with(%{title: title} <- Workers.get(ref), do: title) || ref

  defp name("thread:" <> id) do
    thread = Repo.get!(Thread, id)
    Threads.label(thread, Repo.get!(Agent, thread.agent_id).name)
  end

  @doc "Ends the program of a terminal and closes its row."
  @spec close(Terminal.t()) :: :ok | {:error, term()}
  def close(%Terminal{} = terminal) do
    with {:ok, backend} <- backend(terminal),
         :ok <- backend.close(terminal.backend_ref) do
      closed(terminal.id, nil)

      # The Hub can hear first that the killed program got a signal. They ended it, so it did not fail.
      Repo.update_all(from(t in Terminal, where: t.id == ^terminal.id),
        set: [last_exit_code: nil]
      )

      changed(key(terminal))
    end
  end

  @doc """
  Ends the open terminals of a conversation that is over: its worker was stopped or lost its
  worktree, or its agent was archived. One that cannot be ended now stays in the list.
  """
  @spec end_all(key()) :: :ok
  def end_all(key) do
    for terminal <- list(key), {:error, why} <- [close(terminal)] do
      Logger.warning("A terminal of #{key} did not end: #{inspect(why)}")
    end

    :ok
  end

  @doc "Whether the backend of a terminal can show it in an app of its own (`open_native/1`)."
  @spec native?(Terminal.t()) :: boolean()
  def native?(%Terminal{} = terminal) do
    with {:ok, backend} <- backend(terminal) do
      Code.ensure_loaded?(backend) and function_exported?(backend, :open_native, 1)
    else
      {:error, :unavailable} -> false
    end
  end

  @doc """
  Shows a terminal in the app of its backend. `:no_app` says that the app is not open or not
  connected to this machine. Ask `native?/1` first.
  """
  @spec open_native(Terminal.t()) :: :ok | {:error, :no_app | :gone | :unavailable | String.t()}
  def open_native(%Terminal{} = terminal) do
    with {:ok, backend} <- backend(terminal), do: backend.open_native(terminal.backend_ref)
  end

  @doc "Notes that the program of the terminal `id` ended with `code`. The first note counts."
  @spec closed(Ecto.UUID.t(), integer() | nil) :: :ok
  def closed(id, code) do
    open = from t in Terminal, where: t.id == ^id and is_nil(t.closed_at), select: t
    set = [closed_at: DateTime.utc_now(), last_exit_code: code]
    {_count, ended} = Repo.update_all(open, set: set)
    Enum.each(ended, &changed(key(&1)))
    if ended != [], do: Ontic.Holds.end_terminal(id), else: :ok
  end

  @doc """
  Notes that a password or another secret may have been typed in the terminal `id`. Nothing
  takes it back, and no agent types there again (`Ontic.Terminals.Policy`).
  """
  @spec taint(Ecto.UUID.t()) :: :ok
  def taint(id) do
    clean = from t in Terminal, where: t.id == ^id and not t.tainted_after_auth, select: t
    {_count, marked} = Repo.update_all(clean, set: [tainted_after_auth: true])
    Enum.each(marked, &changed(key(&1)))
  end

  @doc "The module of the backend that a terminal runs on."
  @spec backend(Terminal.t()) :: {:ok, module()} | {:error, :unavailable}
  def backend(%Terminal{backend: name}) do
    case List.keyfind(backends(), name, 0) do
      {_name, module} -> {:ok, module}
      nil -> {:error, :unavailable}
    end
  end

  defp usable do
    %{backend: preferred} = Ontic.Compat.HostDefaults.terminals()
    backends = Enum.sort_by(backends(), fn {name, _module} -> name != preferred end)

    Enum.find_value(backends, {:error, :unavailable}, fn {name, module} ->
      case module.available?() || start(module) do
        ready when ready in [true, :ok] -> {:ok, name, module}
        :none -> nil
        {:error, why} -> {:error, {:stopped, why}}
      end
    end)
  end

  defp start(module),
    do: if(function_exported?(module, :start, 0), do: module.start(), else: :none)

  defp backends, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :backends, [])
end
