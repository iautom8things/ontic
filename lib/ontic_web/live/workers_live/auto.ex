defmodule OnticWeb.WorkersLive.Auto do
  @moduledoc """
  Starts a worker from the New worker sheet with Auto picked
  (ontic.workers.setup_auto). `Ontic.Fleet.Scheduler` says which machine to ask, the
  one with the most room first and this one among them. A linked machine takes it
  only when its own link to this one lets work come by itself, and may say busy;
  then the next is asked.

  One that does not answer ends it, since the worker may run there. The page keeps
  that machine and the start's id (`t:sent/0`), so the same start goes there again
  and runs once.

  With `host` in the plan the owner left the Host saved for workers picked
  (ontic.workers.host). Then only that machine is asked, with `place` host, and what it
  does not take starts here with the reason in `stayed`.
  """

  alias Ontic.Fleet.{Remote, Scheduler}
  alias Ontic.Fleet.Scheduler.Picks
  alias Ontic.Workers.{Host, Machines}
  alias OnticWeb.WorkerCards

  @typedoc """
  A start with no answer: the machine it went to, what was asked and the request
  itself, its id in it. It goes again as it was, since that machine may still be away
  and then cannot be asked about the ticket.
  """
  @type sent :: %{machine: String.t(), asked: term(), body: map()}

  @typedoc """
  `facts` is what `Scheduler.stays/1` reads and the `:domain` of the work, `body`
  makes the request for a linked machine or nil when it cannot run there, `here`
  starts on this one, `asked` tells two starts apart and `sent` is the last one
  with no answer. `host` is the Host for workers, or nil for Auto.
  """
  @type plan :: %{
          facts: map(),
          body: (String.t() -> map() | nil),
          here: (-> {:ok, map()} | {:error, String.t()}),
          asked: term(),
          sent: sent() | nil,
          host: String.t() | nil
        }

  @doc "Answers as a start on this machine does, or with the start that got no answer."
  @spec start(plan()) :: {:ok, map()} | {:error, String.t()} | {:unanswered, sent(), String.t()}
  def start(%{sent: %{asked: asked, machine: machine, body: body}, asked: asked} = plan) do
    case send_to(machine, body, asked) do
      {:next, _why} -> choose(plan)
      # A refusal now says nothing about the first try, which may run.
      {:refused, why} -> {:unanswered, plan.sent, why}
      answer -> answer
    end
  end

  def start(plan), do: choose(plan)

  defp choose(%{host: "" <> _ = host, facts: facts} = plan) do
    why = Scheduler.stays(facts) || Host.away(host, facts[:domain], :page)
    asked = if why, do: {:next, why}, else: ask(host, Ecto.UUID.generate(), plan, "host")

    with {:next, why} <- asked,
         {:ok, started} <- plan.here.(),
         do: {:ok, Map.put(started, :stayed, Host.stayed(host, why))}
  end

  defp choose(%{facts: facts} = plan) do
    id = Ecto.UUID.generate()
    here = Machines.here()
    linked = if facts[:domain], do: Machines.linked(facts.domain, :page), else: []
    start = %{work: :heavy, how: :spread, stays: Scheduler.stays(facts)}

    id
    |> Picks.choose(here, linked, start)
    # This machine is always one of them, and its answer ends it.
    |> Enum.reduce_while(nil, fn {name, _why}, _none ->
      Picks.asks(id, name)

      case if(name == here.name, do: plan.here.(), else: ask(name, id, plan, "spread")) do
        {:next, _why} -> {:cont, nil}
        answer -> {:halt, answer}
      end
    end)
    |> tap(fn
      {:ok, _started} -> Picks.placed(id)
      {:error, _why} -> Picks.drop(id)
      _unanswered -> :ok
    end)
  end

  # :next says that nothing runs there for this start.
  defp ask(name, id, plan, place) do
    with %{} = body <- plan.body.(name),
         body = Map.merge(body, %{"place" => place, "start_id" => id}),
         {:refused, why} <- send_to(name, body, plan.asked) do
      {:next, why}
    else
      nil -> {:next, "#{name} does not have this work's repo and login."}
      answer -> answer
    end
  end

  defp send_to(name, body, asked) do
    case Remote.operate_worker(name, :start, body) do
      {:ok, %{"admission" => no} = answer} when no in ["busy", "ineligible"] ->
        {:next, answer["message"] || "#{name} gave no reason."}

      {:ok, answer} ->
        {:ok, started(answer, name)}

      {:error, reason} when reason in [:timeout, :offline] ->
        {:unanswered, %{machine: name, asked: asked, body: body},
         "#{name} did not answer, so the worker may have started there. Start worker asks #{name} again and never starts a second one."}

      {:error, reason} ->
        {:refused, WorkerCards.peer_error(reason, name)}
    end
  end

  defp started(answer, name) do
    ref = answer["ticket"]

    message =
      if answer["admission"] == "accepted",
        do: "Started a worker on #{ref} on #{name}.",
        else: answer["message"] || "#{ref} already has a worker on #{name}."

    %{ticket: ref, status: answer["status"], message: message, on: name}
    |> Map.merge(if answer["instance"], do: %{instance: answer["instance"]}, else: %{})
  end
end
