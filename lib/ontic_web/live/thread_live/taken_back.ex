defmodule OnticWeb.ThreadLive.TakenBack do
  @moduledoc """
  The words that a Cancel or an Edit takes back from a linked machine, until a page has them
  (ontic.web.threads.req.linked_late_answers).

  That machine drops the message as it answers, so the answer holds the only copy. Each tap has
  one process here that outlives its page. The page says when it `heard/3` the answer. When it
  goes away before that, or gives up (`alone/3`), this process asks the same again. That machine
  answers one tap the same way for 10 minutes. The words then wait in their thread as a message
  that was not sent (`OnticWeb.ThreadLive.Kept`), until the owner takes them into the field.
  """
  alias Ontic.Fleet.Remote
  alias Ontic.Runtime
  alias OnticWeb.ThreadLive.Kept

  @registry Ontic.Runtime.Registry
  @asks_for 10 * 60 * 1_000

  @typedoc "What one tap asks that machine."
  @type ask :: (-> {:ok, map()} | {:error, term()})

  @doc "Follows the tap `id` of the calling page in the thread `place`, once."
  @spec watch({String.t(), String.t()}, String.t(), ask(), pos_integer()) :: :ok
  def watch({instance, slug} = place, id, ask, pause) do
    page = self()
    name = name(Remote.key(instance, slug), id)

    if Registry.lookup(@registry, name) == [] do
      {:ok, pid} =
        Task.Supervisor.start_child(__MODULE__, fn ->
          {:ok, _} = Registry.register(@registry, name, nil)
          ref = Process.monitor(page)
          send(page, {name, :watched})
          wait(ref, place, ask, pause)
        end)

      ref = Process.monitor(pid)

      receive do
        {^name, :watched} -> Process.demonitor(ref, [:flush])
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end
    end

    :ok
  end

  @doc "The page has the answer to the tap `id` in the thread `key`."
  @spec heard(String.t(), String.t()) :: :ok
  def heard(key, id), do: tell(key, id, :heard)

  @doc "The page asks no more."
  @spec alone(String.t(), String.t()) :: :ok
  def alone(key, id), do: tell(key, id, :alone)

  defp tell(key, id, word) do
    for {pid, _} <- Registry.lookup(@registry, name(key, id)), do: send(pid, word)
    :ok
  end

  defp name(key, id), do: Runtime.registry_key({:taken_back, key, id})

  defp wait(ref, place, ask, pause) do
    receive do
      :heard -> :ok
      :alone -> ask(place, ask, pause, now() + @asks_for)
      {:DOWN, ^ref, :process, _page, _reason} -> ask(place, ask, pause, now() + @asks_for)
    end
  end

  defp ask(place, ask, pause, until) do
    case ask.() do
      {:ok, %{"text" => text}} when is_binary(text) ->
        text = Ontic.Threads.Asked.words(text)
        Kept.keep(place, Ecto.UUID.generate(), text, [], closed: "You took it back.")

      {:error, reason} when reason in [:offline, :timeout, :updating] ->
        if now() < until do
          Process.sleep(pause)
          ask(place, ask, pause, until)
        end

      _gone_or_refused ->
        :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
