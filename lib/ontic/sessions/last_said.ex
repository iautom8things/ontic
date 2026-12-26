defmodule Ontic.Sessions.LastSaid do
  @moduledoc """
  The first line of what each session's agent last said, for the thread rows
  (ontic.web.shell.req.last_said). It lives in memory only, since the database
  keeps no message text (ontic.decision.pointers_not_copies).

  A live session puts the line of each message it finishes (`heard/2`). The
  rows are read again at most once every 15 seconds for that, whatever number
  of agents talk. For a session this boot has not heard, `get/1` answers nil
  and has its transcript's end read in the background, one file at a time.
  """
  use GenServer

  alias Ontic.Agents.Presence
  alias Ontic.Sessions.Session

  @table __MODULE__
  @max 160
  @tell_ms 15_000

  @doc "Creates the table. It outlives the reader, so a page never misses it."
  @spec init() :: :ok
  def init do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    :ok
  end

  @doc "Starts the reader. With `read: false` it opens no transcript."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Keeps the line of a message `session`'s agent finished."
  @spec heard(Session.t(), String.t()) :: :ok
  def heard(%{id: id, kind: kind}, text) when kind in [:chat, :worker] do
    if line = line(text) do
      :ets.insert(@table, {id, line})
      GenServer.cast(__MODULE__, :tell)
    end

    :ok
  end

  def heard(_session, _text), do: :ok

  @doc "The line, or nil while none is known."
  @spec get(Session.t()) :: String.t() | nil
  def get(%Session{id: id, pointer: pointer} = session) do
    case :ets.lookup(@table, id) do
      [{^id, line}] ->
        line

      [] ->
        if is_map(pointer), do: GenServer.cast(__MODULE__, {:read, session})
        nil
    end
  end

  @doc "The first line of `text` that says something, without Markdown, at most #{@max} characters."
  @spec line(String.t()) :: String.t() | nil
  def line(text) do
    text
    |> String.replace(~r/^```.*?(^```|\z)/ms, "")
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      line =
        line
        |> String.replace(~r/^[\s#>*+|-]+|\*\*|`/, "")
        |> String.replace(~r/\[([^\]]+)\]\([^)]*\)/, "\\1")
        # A cited fact is a chip in the thread, and only an id here.
        |> String.replace(~r/\s*\[\[f-\w+\]\]/, "")
        |> String.trim()

      if line =~ ~r/[\p{L}\p{N}]/u, do: String.slice(line, 0, @max)
    end)
  end

  @impl GenServer
  def init(opts), do: {:ok, %{read?: Keyword.get(opts, :read, true), timer: nil}}

  @impl GenServer
  def handle_cast({:read, _session}, %{read?: false} = state), do: {:noreply, state}

  def handle_cast({:read, session}, state) do
    # A message heard since then wins, and so does an earlier read.
    if :ets.member(@table, session.id) do
      {:noreply, state}
    else
      line = read(session)
      :ets.insert_new(@table, {session.id, line})
      {:noreply, if(line, do: arm(state), else: state)}
    end
  end

  def handle_cast(:tell, state), do: {:noreply, arm(state)}

  @impl GenServer
  def handle_info(:tell, state) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, :said})
    {:noreply, %{state | timer: nil}}
  end

  defp arm(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :tell, @tell_ms)}

  defp arm(state), do: state

  # A transcript that cannot be read leaves its row without the line.
  defp read(session) do
    %{messages: messages} = OnticWeb.ThreadLive.Thread.window(session, nil, nil)

    messages
    |> Enum.reverse()
    |> Enum.find_value(&(&1.role == :assistant and is_binary(&1.text) and line(&1.text))) || nil
  rescue
    _error -> nil
  catch
    :exit, _reason -> nil
  end
end
