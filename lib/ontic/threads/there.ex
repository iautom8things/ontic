defmodule Ontic.Threads.There do
  @moduledoc """
  Which machine can take a thread (ontic.web.threads.req.place_button), for the place menu
  and for a card that moves one (`Ontic.Cards.Act.MoveThread`).
  """
  alias Ontic.Fleet.{Asked, Line, Protocol, Remote, Store}
  alias Ontic.Instances
  alias Ontic.Projects.AddThere

  @typedoc """
  A machine as a thread could go on there. `project` is the thread's project as it is called
  there. `why` says why it cannot go, and with `asks?` that machine may get the project first
  (`Ontic.Projects.AddThere`). `connects?` is one that only connects to this machine, which can
  fetch the thread itself. `barred` and `lacks?` say of every machine what `why` and `asks?` say
  of one that this machine reaches.
  """
  @type machine :: %{
          name: String.t(),
          connects?: boolean(),
          why: String.t() | nil,
          barred: String.t() | nil,
          lacks?: boolean(),
          add: Ontic.Projects.AddThere.how() | nil,
          notes: [String.t()],
          asks?: boolean(),
          takes?: boolean(),
          project: %{slug: String.t(), name: String.t()} | nil
        }

  @doc """
  Every linked machine, `own` of the thread first, for a thread of `domain` in `project`, nil for
  none. One that only connects to this machine cannot take it: a move goes over a link that
  this machine opens.
  """
  @spec machines(String.t(), map() | nil, String.t()) :: [machine()]
  def machines(own, project, domain), do: machines(own, project, domain, Store.list())

  defp machines(own, project, domain, linked) do
    projects = if project, do: Remote.same_project(own, project.slug, linked), else: %{}

    peers =
      for peer <- linked,
          connects? <- [Instances.connects?(peer)],
          connects? or Store.opens?(peer),
          do: {peer.name, connects?, closed(peer, domain)}

    for {name, connects?, closed} <- [{Instances.name(), false, nil} | peers] do
      there = if project, do: Map.get(projects, name, :older), else: {:ok, nil}
      barred = if name != own, do: closed || refused(there, project)
      why = if not connects?, do: barred
      lacks? = barred != nil and closed == nil and there == :none

      %{
        name: name,
        connects?: connects?,
        why: why,
        barred: barred,
        lacks?: lacks?,
        add: nil,
        notes: [],
        asks?: lacks? and not connects?,
        takes?: name != own and not connects? and why == nil,
        project: with({:ok, project} <- there, do: project, else: (_none -> nil))
      }
    end
    |> Enum.sort_by(&(&1.name != own))
  end

  @doc """
  The machine `to` as a thread of `from` could go on there, or why it cannot. One that only
  connects to this machine has to know how to fetch it, and is asked what it has when its
  snapshot is not read (`Ontic.Fleet.Asked`).
  """
  @spec find(String.t(), map() | nil, String.t(), String.t()) ::
          {:ok, machine()} | {:error, String.t()}
  def find(from, project, domain, to) do
    linked =
      for peer <- Store.list(), do: if(peer.name == to, do: asked(peer, domain), else: peer)

    machines = machines(from, project, domain, linked)
    peer = Enum.find(linked, &(&1.name == to))

    case Enum.find(machines, &(&1.name == to)) do
      nil ->
        {:error, "#{to}: no such machine. There are #{Enum.map_join(machines, ", ", & &1.name)}."}

      %{name: ^from} ->
        {:error, "It runs on #{from} already."}

      %{connects?: true} when is_map_key(peer, :refused) ->
        {:error, peer.refused}

      %{connects?: true} when peer.snapshot == %{} ->
        {:error, "#{to} needs a newer Ontic for that."}

      %{barred: why, lacks?: false} when is_binary(why) ->
        {:error, "#{to}: #{why}."}

      %{connects?: true} = machine ->
        if Protocol.knows?(peer, :card_move),
          do: {:ok, machine},
          else: {:error, "#{to} needs a newer Ontic for that."}

      machine ->
        {:ok, machine}
    end
  end

  @doc """
  `find/4` with the project that the thread goes on in there, nil for none, and how that machine
  gets it first when it lacks it. `source` answers where the repository is cloned from, or nil.
  It asks the other machine, so call it beside a page.
  """
  @spec way(String.t(), map() | nil, String.t(), String.t(), (-> map() | nil)) ::
          {:ok, machine(), map() | nil, {:can | :clone, AddThere.how()} | nil}
          | {:error, String.t()}
  def way(from, project, domain, to, source) do
    with {:ok, %{lacks?: true} = machine} <- find(from, project, domain, to) do
      case add(machine, from, project, source) do
        {:cannot, why} -> {:error, "#{to} does not have #{project.name}. #{why}"}
        add -> {:ok, machine, project, add}
      end
    else
      {:ok, machine} -> {:ok, machine, machine.project, nil}
      error -> error
    end
  end

  # Whether it could add the project is no question on the stream it holds open.
  defp add(%{connects?: true, name: name} = machine, from, project, source) do
    if Line.answers?(name, "reads") == false,
      do: {:cannot, "Add it there first."},
      else: add(%{machine | connects?: false}, from, project, source)
  end

  defp add(%{name: name}, from, project, source),
    do: AddThere.offer(from, project.slug, name, source.())

  defp asked(peer, "" <> _ = domain) when domain in ~w(work personal),
    do: Asked.peer(peer, String.to_existing_atom(domain))

  defp asked(peer, _unsaid), do: peer

  defp closed(peer, domain) do
    cond do
      Remote.down?(peer) -> "Cannot be reached now"
      domain in ["" | Enum.map(peer.allowed_domains, &to_string/1)] -> nil
      true -> "Takes no #{domain} threads"
    end
  end

  defp refused({:ok, _project}, _own), do: nil
  defp refused(:none, own), do: "Does not have #{own.name}"
  defp refused(:older, _own), do: "Needs a newer Ontic to say which projects it has"
  defp refused(:unknown, own), do: "Ontic could not read which repo #{own.name} is of"
end
