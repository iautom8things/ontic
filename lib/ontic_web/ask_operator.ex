defmodule OnticWeb.AskOperator do
  @moduledoc """
  The Operator (`Ontic.Operator`) as the one that `OnticWeb.AskSheet` asks: about a whole
  page, about a worker that runs and so cannot answer, and where nobody else is left.

  Its session starts when the window opens, so the answer comes sooner. A session that got no
  question ends with the window.
  """
  alias Ontic.{Operator, Repo, Runtime, Workers}
  alias Ontic.Fleet.Remote
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker
  alias OnticWeb.ThreadLive.Thread

  @doc "The Operator here or on the linked `machine`, as the window keeps a receiver, or nil."
  @spec receiver(String.t() | nil) :: map() | nil
  def receiver(machine \\ nil)

  def receiver(nil) do
    with %{name: name, slug: slug} <- Operator.agent(), do: %{"name" => name, "slug" => slug}
  end

  # Its snapshot does not say which agent is its Operator. One that has both slugs kept the
  # new one for an agent of the owner's, and the Operator is at the old one.
  def receiver(machine) do
    agents = for agent <- Remote.agents(), agent.instance == machine, do: agent

    Enum.find_value(Enum.reverse(Operator.slugs()), fn slug ->
      with %{name: name} <- Enum.find(agents, &(&1.slug == slug)),
           do: %{"name" => name, "slug" => slug, "instance" => machine}
    end)
  end

  @doc """
  The Operator for a question to the worker `ref`, while that runs, with a `note` that says so.
  Nil for a worker that can answer for itself, and where the machine names no Operator.
  """
  @spec for_worker(map() | nil) :: map() | nil
  def for_worker(%{"ref" => ref} = worker) when is_binary(ref) do
    machine = worker["instance"]

    with true <- running?(ref, machine), %{} = to <- receiver(machine) do
      # copy: agent
      Map.put(
        to,
        "note",
        "This worker runs now and may not be able to answer, so the question comes to you. " <>
          "Read its last output before you answer. Its thread is #{ref}."
      )
    else
      _none -> nil
    end
  end

  def for_worker(_none), do: nil

  defp running?(ref, nil) do
    with %Worker{session_id: "" <> _ = id} <- Workers.get(ref),
         %Session{status: status} <- Repo.get(Session, id),
         do: status in [:starting, :running],
         else: (_none -> false)
  end

  defp running?(ref, machine) do
    Enum.any?(
      Remote.workers(),
      &(&1.instance == machine and &1.ref == ref and &1.state in ~w(starting running))
    )
  end

  @doc """
  Starts the session of the Operator here for the calling page, and answers the process that
  minds it, or nil for any other receiver. A linked machine starts its own at the send.
  """
  @spec wake(map()) :: pid() | nil
  def wake(%{"instance" => machine}) when is_binary(machine), do: nil

  def wake(%{"slug" => slug}) do
    if slug in Operator.slugs() do
      page = self()

      {:ok, pid} =
        Task.Supervisor.start_child(__MODULE__.Tasks, fn -> mind(Process.monitor(page), slug) end)

      pid
    end
  end

  def wake(_nobody), do: nil

  @doc "The question goes out, so the session stays."
  @spec keep(pid() | nil) :: term()
  def keep(pid), do: pid && send(pid, :asked)

  @doc "The window closed. A session that nobody asked ends."
  @spec drop(pid() | nil) :: term()
  def drop(pid), do: pid && send(pid, :closed)

  # The one of the window before can still be on its way out, and then this one waits for it.
  defp ran_before(key) do
    id = Runtime.lookup(key)
    pid = id && Runtime.whereis(id)

    if pid && match?(%Session{status: status} when status != :ended, Repo.get(Session, id)) do
      id
    else
      ref = pid && Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, _pid, _why} -> :none
      after
        if(ref, do: 5_000, else: 0) -> :none
      end
    end
  end

  # A session that ran before the window opened is not this window's to end.
  defp mind(page, slug) do
    with true <- slug == Operator.slug(),
         %Thread{} = thread <- Thread.load(slug),
         :none <- ran_before(thread.key),
         {:ok, id} <- Thread.wake(thread) do
      receive do
        :asked -> :ok
        :closed -> Runtime.end_unused(id)
        {:DOWN, ^page, :process, _pid, _why} -> Runtime.end_unused(id)
      end
    end
  end
end
