defmodule Ontic.Cards.Act.MoveThread do
  @moduledoc """
  The owner's tap on a card moves a thread to a linked machine with its conversation, as a pick
  in the menu under its message field does (`Ontic.Threads.Away`, `Ontic.Jobs.ThreadAway`). An
  agent may offer it for its own thread, and the lead of a project for the threads of that project.

  The id of the move is made with the offer, so `stand/1` finds this move in the thread's `away`
  and never another one.
  """
  @behaviour Ontic.Cards.Act

  alias Ontic.{Instances, Projects, Repo, Threads}
  alias Ontic.Cards.Act
  alias Ontic.Fleet.Remote
  alias Ontic.Jobs.ThreadAway
  alias Ontic.Projects.{AddThere, Clones}
  alias Ontic.Threads.{Away, There, Thread}
  alias OnticWeb.ThreadLive.PlaceAct

  @no_thread "There is no such thread on this machine. Name it by its id in thread."
  @changed "The thread or its project changed since this card. Ask the agent for a new one."

  @impl Act
  def offer(args, ctx) do
    own = ctx.session.thread_id
    thread = with id when is_binary(id) <- given(args["thread"]) || own, do: Threads.get(id)

    with {:ok, thread} <- mine(thread, own, ctx),
         {:ok, name} <- one(args["machines"]),
         :ok <- free(thread),
         {:ok, project, add} <- there(thread, name) do
      act = %{
        "do" => "move_thread",
        "thread" => thread.id,
        "machine" => name,
        "project" => project && project.name,
        "move" => ThreadAway.id(),
        "doing" => "Moving #{called(thread, own)} to #{name}"
      }

      {:ok, Map.put(act, "line", line(thread, own, act, add))}
    end
  end

  defp given(id) when is_binary(id), do: if(String.trim(id) != "", do: String.trim(id))
  defp given(_none), do: nil

  # A thread that the session may not see is one that is not there.
  defp mine(%Thread{} = thread, own, ctx) do
    cond do
      match?({:agent, :work}, ctx.scope) and Threads.domain(thread) != :work ->
        {:error, @no_thread}

      thread.id == own or (Act.leads?(ctx) and thread.project_id == ctx.session.project_id) ->
        {:ok, thread}

      true ->
        {:error,
         "An agent can offer to move its own thread, and the lead of a project the threads of it."}
    end
  end

  defp mine(_none, _own, _ctx), do: {:error, @no_thread}

  defp one([name]) when is_binary(name), do: {:ok, name}
  defp one(_other), do: {:error, "Name the one machine it goes to in machines."}

  defp called(%Thread{id: id}, id), do: "this thread"
  defp called(thread, _own), do: "“#{thread.title || "Untitled"}”"

  defp line(thread, own, act, add) do
    into = if act["project"], do: ", into #{act["project"]} there", else: ""

    [
      "Ontic moves #{called(thread, own)} from #{Instances.name()} to #{act["machine"]}#{into}.",
      added(add, act),
      PlaceAct.away(thread),
      "Its agent stops here once its turn is over and goes on there.",
      "Work that is not committed or not pushed stays here."
      | PlaceAct.changes(thread, act["project"])
    ]
    |> Enum.concat(["You can move it back."])
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp added(nil, _act), do: nil
  defp added({:can, _how}, act), do: "It adds #{act["project"]} there first."

  defp added({:clone, how}, act) do
    size = Clones.size(how["clone"]["clone_bytes"])
    "It clones the repo there first (#{size}) and adds #{act["project"]}."
  end

  # The menu's rules (`Ontic.Threads.There`): the project there, and how that machine gets it
  # when it does not have it.
  defp there(thread, name) do
    project = project(thread)

    case machine(thread, project, name) do
      {:ok, %{asks?: true}} ->
        with {kind, how} when kind in [:can, :clone] <- add(project, name),
             do: {:ok, project, {kind, how}},
             else: ({:cannot, why} -> {:error, "#{name} does not have #{project.name}. #{why}"})

      {:ok, machine} ->
        {:ok, machine.project, nil}

      error ->
        error
    end
  end

  defp machine(thread, project, name) do
    here = Instances.name()
    machines = There.machines(here, project, to_string(Threads.domain(thread)))

    case Enum.find(machines, &(&1.name == name)) do
      %{name: ^here} ->
        {:error, "It runs on #{here} already."}

      %{connects?: true} ->
        {:error, "#{name} only connects to this machine. Move it from the Ontic of #{name}."}

      %{why: why, asks?: false} when is_binary(why) ->
        {:error, "#{name}: #{why}."}

      %{} = machine ->
        {:ok, machine}

      nil ->
        {:error,
         "#{name}: no such machine. There are #{Enum.map_join(machines, ", ", & &1.name)}."}
    end
  end

  defp project(%Thread{project_id: nil}), do: nil
  defp project(%Thread{project_id: id}), do: Projects.get(id, as: :owner)

  defp add(project, name) do
    source =
      with %{} = source <- Clones.source(project),
           do: %{"url" => source.url, "bytes" => source.bytes}

    AddThere.offer(Instances.name(), project.slug, name, source)
  end

  defp free(%Thread{away: %{"state" => state, "instance" => there}})
       when state in ~w(waiting moving),
       do: {:error, "It is moving to #{there} already."}

  defp free(%Thread{away: %{"state" => "gone", "instance" => there}}),
    do: {:error, "It moved to #{there} already."}

  defp free(_thread), do: :ok

  # Asks no other machine, since a tap waits for it. `start/1` asks.
  @impl Act
  def check(act) do
    with %Thread{} = thread <- Threads.get(act["thread"]) || {:error, @changed},
         :ok <- free(thread),
         project = project(thread),
         {:ok, machine} <- machine(thread, project, act["machine"]) do
      goes = if machine.asks?, do: project, else: machine.project
      if (goes && goes.name) == act["project"], do: :ok, else: {:error, @changed}
    end
  end

  @impl Act
  def start(act) do
    with :ok <- check(act),
         thread = Threads.get(act["thread"]),
         {:ok, project, add} <- there(thread, act["machine"]),
         {:ok, _job} <- leave(thread, act, project, add),
         do: :ok
  end

  # Both or none, so no thread waits for a job that is not there.
  defp leave(thread, act, project, add) do
    to = %{
      move: act["move"],
      instance: act["machine"],
      project: act["project"],
      adds: adds(add)
    }

    Repo.transact(fn ->
      with {:ok, _thread} <- Away.leave(thread, to) do
        ThreadAway.start(%{
          move: act["move"],
          slug: thread.id,
          from: nil,
          to: act["machine"],
          project: if(add == nil, do: project && project.slug),
          add: with({_kind, how} <- add, do: how)
        })
      end
    end)
  end

  defp adds(nil), do: nil
  defp adds({:can, _how}), do: "project"
  defp adds({:clone, _how}), do: "repo"

  @impl Act
  def stand(%{"move" => move, "machine" => name} = act) do
    case Threads.get(act["thread"]) do
      %Thread{away: %{"move" => ^move, "state" => "gone", "slug" => slug}} ->
        {:done, "It runs on #{name} now.", Remote.thread_path(name, slug)}

      %Thread{away: %{"move" => ^move, "state" => "failed", "words" => words}} ->
        {:error, "The thread stays here. #{words}"}

      %Thread{away: %{"move" => ^move, "state" => state}} when state in ~w(waiting moving) ->
        :going

      _taken_back ->
        {:error, "The move was taken back. The thread is still here."}
    end
  end
end
