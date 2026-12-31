defmodule Ontic.Threads.There do
  @moduledoc """
  Which machine can take a thread (ontic.web.threads.req.place_button), for the place menu
  and for a card that moves one (`Ontic.Cards.Act.MoveThread`).
  """
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Instances

  @typedoc """
  A machine as a thread could go on there. `project` is the thread's project as it is called
  there. `why` says why it cannot go, and with `asks?` that machine may get the project first
  (`Ontic.Projects.AddThere`). `connects?` is one that only connects to this machine.
  """
  @type machine :: %{
          name: String.t(),
          connects?: boolean(),
          why: String.t() | nil,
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
  def machines(own, project, domain) do
    projects = if project, do: Remote.same_project(own, project.slug), else: %{}

    peers =
      for peer <- Store.list(),
          connects? <- [Instances.connects?(peer)],
          connects? or Store.opens?(peer),
          do: {peer.name, connects?, if(not connects?, do: closed(peer, domain))}

    shut = for {name, connects?, why} <- peers, connects? or why != nil, do: name

    for {name, connects?, why} <- [{Instances.name(), false, nil} | peers] do
      there = if project, do: Map.get(projects, name, :older), else: {:ok, nil}
      why = if name != own and not connects?, do: why || refused(there, project)

      %{
        name: name,
        connects?: connects?,
        why: why,
        add: nil,
        notes: [],
        asks?: why != nil and there == :none and name not in shut,
        takes?: name != own and not connects? and why == nil,
        project: with({:ok, project} <- there, do: project, else: (_none -> nil))
      }
    end
    |> Enum.sort_by(&(&1.name != own))
  end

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
