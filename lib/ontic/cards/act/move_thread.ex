defmodule Ontic.Cards.Act.MoveThread do
  @moduledoc """
  The owner's tap on a card moves a thread to a linked machine with its conversation, as a pick
  in the menu under its message field does (`Ontic.Threads.Away`, `Ontic.Jobs.ThreadAway`). An
  agent may offer it for its own thread, and the lead of a project for the threads of that project.

  The id of the move is made with the offer, so `stand/2` finds this move in the thread's `away`
  and never another one.

  A machine that only connects to this one fetches the thread itself, since it alone reaches
  both. Then the owner has to tap the card there (`tapped/2`). Its job asks here whether the
  answer stands and has begun (`Ontic.Jobs.ThreadAway`), and this machine asks it for nothing.
  When that job is not heard for a minute before the thread left, the card is open again, so no
  move begins long after the tap.
  """
  @behaviour Ontic.Cards.Act

  alias Ontic.{Instances, Projects, Repo, Threads}
  alias Ontic.Cards.Act
  alias Ontic.Fleet.Remote
  alias Ontic.Jobs.ThreadAway
  alias Ontic.Projects.Clones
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
         {:ok, machine, project, add} <- way(thread, name) do
      act = %{
        "do" => "move_thread",
        "thread" => thread.id,
        "machine" => name,
        "project" => project && project.name,
        "move" => ThreadAway.id(),
        "there" => machine.connects?,
        "adds" => adds(add),
        "doing" => "Moving #{called(thread, own)} to #{name}"
      }

      act = Map.put(act, "line", line(thread, own, act, add))

      {:ok,
       if(act["there"],
         do: Act.tap_at(act, "Tap this on #{name}, which fetches the thread."),
         else: act
       )}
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

  # By the menu's rules (`Ontic.Threads.There`).
  defp way(thread, name) do
    project = project(thread)
    There.way(Instances.name(), project, domain(thread), name, fn -> source(project) end)
  end

  defp domain(thread), do: to_string(Threads.domain(thread))

  defp project(%Thread{project_id: nil}), do: nil
  defp project(%Thread{project_id: id}), do: Projects.get(id, as: :owner)

  defp source(project) do
    with %{} = source <- Clones.source(project),
         do: %{"url" => source.url, "bytes" => source.bytes}
  end

  defp free(%Thread{away: %{"state" => state, "instance" => there}})
       when state in ~w(waiting moving),
       do: {:error, "It is moving to #{there} already."}

  defp free(%Thread{away: %{"state" => "gone", "instance" => there}}),
    do: {:error, "It moved to #{there} already."}

  defp free(%Thread{away: %{"state" => "kept", "instance" => there}}),
    do: {:error, "It is kept from #{there} and can only be read."}

  defp free(_thread), do: :ok

  # Asks no other machine, since a tap waits for it. `start/1` asks.
  @impl Act
  def check(act) do
    with %Thread{} = thread <- Threads.get(act["thread"]) || {:error, @changed},
         :ok <- free(thread),
         project = project(thread),
         {:ok, machine} <- There.find(Instances.name(), project, domain(thread), act["machine"]) do
      goes = if machine.lacks?, do: project, else: machine.project

      same? =
        (goes && goes.name) == act["project"] and machine.connects? == (act["there"] == true)

      if same?, do: :ok, else: {:error, @changed}
    end
  end

  # Only that machine says `runs`, with a tap of its own on this card.
  @impl Act
  def tapped(%{"there" => true, "machine" => name}, answer) do
    if answer["by"] == "peer:" <> name and is_binary(answer["runs"]),
      do: :ok,
      else: {:error, "Open this card on #{name} and tap it there."}
  end

  def tapped(_act, _answer), do: :ok

  @impl Act
  def start(%{"there" => true} = act) do
    with :ok <- check(act),
         to = to(act, act["adds"]) |> Map.put(:fetched?, true),
         {:ok, _thread} <- Away.leave(Threads.get(act["thread"]), to),
         do: :ok
  end

  def start(act) do
    with :ok <- check(act),
         thread = Threads.get(act["thread"]),
         {:ok, _machine, project, add} <- way(thread, act["machine"]),
         {:ok, _job} <- leave(thread, act, project, add),
         do: :ok
  end

  # Both or none, so no thread waits for a job that is not there.
  defp leave(thread, act, project, add) do
    Repo.transact(fn ->
      with {:ok, _thread} <- Away.leave(thread, to(act, adds(add))) do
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

  defp to(act, adds),
    do: %{move: act["move"], instance: act["machine"], project: act["project"], adds: adds}

  defp adds(nil), do: nil
  defp adds({:can, _how}), do: "project"
  defp adds({:clone, _how}), do: "repo"

  @impl Act
  def stand(%{"move" => move, "machine" => name} = act, _answer) do
    case Threads.get(act["thread"]) do
      %Thread{away: %{"move" => ^move, "state" => "gone", "slug" => slug}} ->
        {:done, "It runs on #{name} now.", Remote.thread_path(name, slug)}

      %Thread{away: %{"move" => ^move, "state" => "failed", "words" => words}} ->
        {:error, "The thread stays here. #{words}"}

      %Thread{away: %{"move" => ^move, "state" => state}} = thread
      when state in ~w(waiting moving) ->
        words = "#{name} went away before the move began."

        if act["there"] && Away.silent?(thread.away) && Away.give_up(thread, words),
          do: {:error, "The thread stays here. #{words}"},
          else: :going

      _taken_back ->
        {:error, "The move was taken back. The thread is still here."}
    end
  end
end
