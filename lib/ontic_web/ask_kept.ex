defmodule OnticWeb.AskKept do
  @moduledoc """
  One sent question of the ask window, apart from the page it was asked on
  (ontic.web.shell.req.ask_kept).

  A process for each question sends it and follows its answer (`OnticWeb.AskAnswer`). A page
  that watches gets what was said so far and then `{:ask_told, id, told}` for each change, so
  the window and the pill (`OnticWeb.AskPill`) show the same answer on whatever page they are.
  It ends a minute after the last page left. The thread has the question and the answer, so
  after that, or after a restart, `watch/2` reads them from there. What broke off, or
  waits for a machine out of reach, is read again while a page watches, every few seconds for a
  minute and then every half minute.

  When a linked machine answers again, its questions are read at once.

  For a question about a pull request it follows the checks too (`OnticWeb.AskChecks`), from
  the first page that hands them over.
  """
  use GenServer, restart: :temporary

  alias Ontic.Fleet.Peer
  alias OnticWeb.{AskAnswer, AskChecks}

  @registry __MODULE__.Registry
  @supervisor __MODULE__.Supervisor

  @alone_ms :timer.minutes(1)
  # A break is often short, so the first reads come soon.
  @soon_ms 500
  @again_ms :timer.seconds(5)
  @later_ms :timer.seconds(30)
  @soon_reads 12

  @typedoc """
  `{:sent, to, words}`, `{:refused, to, words}`, `{:answer, answer}`, `:failed` when the send
  broke off, `{:away, why}` when its thread cannot be read now, or `{:checks, now}`.
  """
  @type told :: tuple() | :failed

  @typedoc "The question's words and when it went out, by which its thread is searched."
  @type asked :: AskAnswer.asked()

  @doc "The processes this module runs in."
  @spec children() :: [Supervisor.child_spec() | tuple()]
  def children do
    [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @supervisor, strategy: :one_for_one}
    ]
  end

  @doc "Runs `send` with a function that tells each step of question `id`, and watches it."
  @spec start(String.t(), asked(), ((told() -> term()) -> term())) :: [told()]
  def start(id, asked, send) when is_function(send, 1), do: join(id, asked, send)

  @doc """
  Watches question `id`, whose owner is `to`, and answers what was told so far. With `checks`
  it follows those of that pull request too.
  """
  @spec watch(String.t(), asked(), map(), AskChecks.target() | nil) :: [told()]
  def watch(id, asked, to, checks \\ nil), do: join(id, asked, to, checks)

  @doc "Whether an answer has ended."
  @spec over?(map() | nil) :: boolean()
  def over?(%{state: state}), do: state in [:done, :stopped]
  def over?(_none), do: false

  @doc "The thread of `to`, as `OnticWeb.AskAnswer` takes it."
  @spec place(map()) :: String.t() | {String.t(), String.t()} | nil
  def place(%{"instance" => instance, "slug" => slug}) when is_binary(instance),
    do: {instance, slug}

  def place(%{"slug" => slug}), do: slug
  def place(_to), do: nil

  defp join(id, asked, from, checks \\ nil) do
    callers = [self() | Process.get(:"$callers", [])]
    name = {:via, Registry, {@registry, id}}

    case DynamicSupervisor.start_child(
           @supervisor,
           {__MODULE__, {name, id, asked, from, callers}}
         ) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
    |> GenServer.call({:watch, self(), from, checks})
  catch
    # It ended just now, and the next watch starts another.
    :exit, _ended -> []
  end

  def start_link({name, _id, _asked, _from, _callers} = arg),
    do: GenServer.start_link(__MODULE__, arg, name: name)

  @impl GenServer
  def init({_name, id, asked, from, callers}) do
    Process.flag(:trap_exit, true)
    Process.put(:"$callers", callers)

    state = %{
      id: id,
      asked: asked,
      to: nil,
      said: nil,
      answer: nil,
      away: nil,
      checks: nil,
      now: nil,
      reads: 0,
      waits?: false,
      linked?: false,
      pages: %{},
      timer: nil,
      task: nil
    }

    {:ok, state, {:continue, from}}
  end

  @impl GenServer
  def handle_continue(send, state) when is_function(send), do: {:noreply, run(state, send)}
  def handle_continue(to, state), do: {:noreply, read(%{state | to: to})}

  @impl GenServer
  def handle_call({:watch, page, from, checks}, _from, state) do
    state = state |> once_more(from) |> follow(checks) |> look() |> watched(page)
    {:reply, Enum.filter([state.said, state.answer, state.away, state.now], & &1), state}
  end

  @impl GenServer
  def handle_info({:told, told}, state), do: {:noreply, tell(state, told)}
  def handle_info(:follows, state), do: {:noreply, %{state | reads: 1}}

  def handle_info({:pr_watch, _target}, state), do: {:noreply, look(state)}

  def handle_info({:fleet_changed, _name, :load}, state), do: {:noreply, state}

  def handle_info({:fleet_changed, name, kind}, state) do
    state = if state.checks["instance"] == name, do: look(state), else: state
    back? = kind == :status and state.to["instance"] == name and state.away != nil
    # Its machine came or went. It can take a message or show the answer in a moment.
    if back? and state.task == nil and state.pages != %{} and not ended?(state),
      do: {:noreply, read(%{state | reads: 0})},
      else: {:noreply, state}
  end

  def handle_info({:EXIT, task, reason}, %{task: task} = state) do
    state = %{state | task: nil}

    cond do
      reason != :normal and state.said == nil and state.to == nil ->
        {:noreply, tell(state, :failed)}

      ended?(state) ->
        {:noreply, state}

      true ->
        {:noreply, later(state)}
    end
  end

  def handle_info({:DOWN, _ref, :process, page, _reason}, state) do
    state = %{state | pages: Map.delete(state.pages, page)}
    if state.pages == %{}, do: Process.send_after(self(), :alone, @alone_ms)
    {:noreply, state}
  end

  # A message still on its way goes out first.
  def handle_info(:alone, %{pages: pages, to: nil} = state) when pages == %{} do
    Process.send_after(self(), :alone, @alone_ms)
    {:noreply, state}
  end

  def handle_info(:alone, %{pages: pages} = state) when pages == %{},
    do: {:stop, :shutdown, state}

  # Nobody looks, so the read waits for the next page.
  def handle_info(:again, %{pages: pages} = state) when pages == %{},
    do: {:noreply, %{state | waits?: true}}

  def handle_info(:again, %{task: nil} = state), do: {:noreply, read(state)}
  def handle_info(_other, state), do: {:noreply, state}

  defp watched(%{pages: pages} = state, page) when is_map_key(pages, page), do: state
  defp watched(state, page), do: put_in(state.pages[page], Process.monitor(page))

  defp follow(%{checks: nil} = state, %{} = checks) do
    for topic <- AskChecks.topics(checks), do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic)
    %{state | checks: checks}
  end

  defp follow(state, _checks), do: state

  defp look(%{checks: nil} = state), do: state

  defp look(state) do
    now = {:checks, AskChecks.read(state.checks)}
    if now == state.now, do: state, else: tell(state, now)
  end

  # They pressed Send again after a refusal. The message id is the same.
  defp once_more(%{said: said, task: nil} = state, send)
       when is_function(send) and (said == :failed or elem(said, 0) == :refused),
       do: run(%{state | said: nil}, send)

  defp once_more(%{waits?: true, task: nil} = state, _from), do: read(%{state | waits?: false})
  defp once_more(state, _from), do: state

  defp ended?(%{said: {:refused, _to, _words}}), do: true
  defp ended?(%{said: :failed}), do: true
  defp ended?(%{away: {:away, :gone}}), do: true
  defp ended?(%{answer: {:answer, answer}}), do: over?(answer)
  defp ended?(_state), do: false

  defp later(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    timer = Process.send_after(self(), :again, pause(state.reads))
    %{state | reads: state.reads + 1, timer: timer}
  end

  defp pause(0), do: @soon_ms
  defp pause(reads) when reads < @soon_reads, do: @again_ms
  defp pause(_reads), do: @later_ms

  defp read(%{to: to, id: id, asked: asked} = state) do
    if place = place(to) do
      state = linked(state, place)
      server = self()
      run(state, &again(&1, server, state.reads, {place, id, asked}))
    else
      # A restart came before a new thread took it, so there is no place to look for it.
      tell(state, {:away, :unsent})
    end
  end

  defp linked(%{linked?: false} = state, {_instance, _slug}) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
    %{state | linked?: true}
  end

  defp linked(state, _place), do: state

  defp again(tell, server, reads, {place, id, asked}) do
    case AskAnswer.again(place, id, asked) do
      {:ended, answer} ->
        tell.({:answer, answer})

      {:open, feed} ->
        send(server, :follows)
        AskAnswer.follow(feed, id, &tell.({:answer, &1}))

      # After a restart its turn comes back in a moment, or never.
      {:still, _answer} when reads >= @soon_reads ->
        tell.({:away, :unsent})

      {:still, answer} ->
        tell.({:answer, answer})

      {:error, why} ->
        tell.({:away, why})
    end
  end

  defp run(state, work) do
    server = self()
    {:ok, task} = Task.start_link(fn -> work.(&send(server, {:told, &1})) end)
    %{state | task: task}
  end

  defp tell(state, told) do
    for {page, _ref} <- state.pages, do: send(page, {:ask_told, state.id, told})
    keep(state, told)
  end

  defp keep(state, {:sent, to, _words} = told), do: %{state | said: told, to: to}
  defp keep(state, {:refused, to, _words} = told), do: %{state | said: told, to: to}
  defp keep(state, :failed), do: %{state | said: :failed, to: %{}}
  defp keep(state, {:away, _why} = told), do: %{state | away: told}
  defp keep(state, {:checks, _now} = told), do: %{state | now: told}
  defp keep(state, answer), do: %{state | answer: answer, away: nil}
end
