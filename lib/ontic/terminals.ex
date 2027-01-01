defmodule Ontic.Terminals do
  @moduledoc """
  The terminals of a thread (ontic.terminals). A backend keeps the program and its screen
  (`Ontic.Terminals.Backend`), a row says whose it is (`Ontic.Terminals.Terminal`), and a Hub
  brings it to everybody who watches (`Ontic.Terminals.Hub`).

  `config :ontic, Ontic.Terminals, backends: [{"name", Module}]` lists the backends, the one to
  prefer first. `{"terminals": {"backend": "tmux"}}` in a host's `host.json` puts another one first.
  A terminal stays on the backend that made it.
  """
  import Ecto.Query

  alias Ontic.Repo
  alias Ontic.Terminals.Terminal
  alias Ontic.Threads.Thread

  @size {80, 24}

  @typedoc """
  What a new terminal needs beside its thread: who opened it, and the folder it starts in.
  `:launch` is the owner's shell unless it names a program.
  """
  @type attrs :: %{
          required(:origin) => :human | :run_in_terminal | :agent,
          required(:cwd) => String.t(),
          optional(:title) => String.t(),
          optional(:launch) => :shell | {:command, [String.t(), ...]}
        }

  @doc "The open terminals of a thread, the oldest first."
  @spec list(Ecto.UUID.t()) :: [Terminal.t()]
  def list(thread_id) do
    Repo.all(
      from t in Terminal,
        where: t.thread_id == ^thread_id and is_nil(t.closed_at),
        order_by: [asc: t.inserted_at]
    )
  end

  @doc "The open terminal `id`, or nil."
  @spec get(Ecto.UUID.t()) :: Terminal.t() | nil
  def get(id), do: Repo.one(from t in Terminal, where: t.id == ^id and is_nil(t.closed_at))

  @doc """
  Opens a terminal in `thread`, whose domain is `domain`, on the first backend that can be used
  here. `:unavailable` says that there is none.
  """
  @spec create(Thread.t(), :work | :personal, attrs()) ::
          {:ok, Terminal.t()} | {:error, :unavailable | term()}
  def create(%Thread{} = thread, domain, attrs) do
    id = Ecto.UUID.generate(version: 7)

    spec = %{
      idempotency_key: id,
      domain: domain,
      title: attrs[:title],
      cwd: attrs.cwd,
      launch: Map.get(attrs, :launch, :shell),
      size: @size
    }

    with {:ok, name, backend} <- usable(),
         {:ok, ref} <- backend.create(spec) do
      row = %{
        id: id,
        thread_id: thread.id,
        project_id: thread.project_id,
        domain: domain,
        backend: name,
        backend_ref: ref,
        origin: attrs.origin,
        title: attrs[:title],
        cwd: attrs.cwd
      }

      # A program without a row would run on with nobody who knows of it.
      with {:error, _} = error <- row |> Terminal.new() |> Repo.insert() do
        backend.close(ref)
        error
      end
    end
  end

  @doc "Ends the program of a terminal and closes its row."
  @spec close(Terminal.t()) :: :ok | {:error, term()}
  def close(%Terminal{} = terminal) do
    with {:ok, backend} <- backend(terminal),
         :ok <- backend.close(terminal.backend_ref),
         do: closed(terminal.id, nil)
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
    open = from t in Terminal, where: t.id == ^id and is_nil(t.closed_at)
    Repo.update_all(open, set: [closed_at: DateTime.utc_now(), last_exit_code: code])
    :ok
  end

  @doc """
  Notes that a password or another secret may have been typed in the terminal `id`. Nothing
  takes it back, and no agent types there again (`Ontic.Terminals.Policy`).
  """
  @spec taint(Ecto.UUID.t()) :: :ok
  def taint(id) do
    Repo.update_all(from(t in Terminal, where: t.id == ^id), set: [tainted_after_auth: true])
    :ok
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
      if module.available?(), do: {:ok, name, module}
    end)
  end

  defp backends, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :backends, [])
end
