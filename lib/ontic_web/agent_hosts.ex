defmodule OnticWeb.AgentHosts do
  @moduledoc """
  The machines that an agent here can have as its Host (ontic.agents.host), for its own page and
  for the sheets of a linked machine (ontic.agents.linked_host).

  A link for one domain knows this machine and itself. Any other one is "another machine" there:
  the agent keeps it, and nobody can pick it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Instances, Repo}
  alias Ontic.Fleet.Copies.Retire
  alias Ontic.Projects.Instance

  @other "another machine"
  # No machine has a name with a space.
  @kept "kept host"

  @type only :: :work | :personal | nil

  @doc "The names of the machines known here, this one first, with `saved` among them and no retired one."
  @spec names(String.t() | nil) :: [String.t()]
  def names(saved) do
    known =
      Repo.all(from i in Instance, order_by: [desc: i.self, asc: i.name], select: i.name)

    linked = Enum.map(Ontic.Fleet.Store.list(), & &1.name)
    retired = Enum.map(Retire.all(), & &1.name)

    ([Instances.name() | known] ++
       linked ++ Ontic.Instances.Config.host().known_hosts())
    |> Enum.reject(&(&1 in retired))
    |> Enum.concat([saved])
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.uniq()
  end

  @doc "What a sheet on the machine `asker` picks from, over a link that serves `only` one domain."
  @spec json(String.t() | nil, only(), String.t() | nil) :: map()
  def json(saved, only, asker) do
    names = offered(saved, only, asker)
    hidden? = saved != nil and saved not in names

    options =
      [%{"value" => "", "label" => "Any host"}] ++
        for(name <- names, do: %{"value" => name, "label" => name}) ++
        if(hidden?, do: [%{"value" => @kept, "label" => String.capitalize(@other)}], else: [])

    %{
      "host" => if(hidden?, do: @kept, else: saved || ""),
      "hosts" => %{"options" => options, "here" => Instances.name()}
    }
  end

  @doc "The name of the Host `saved` as that link may read it, or nil without one."
  @spec shown(String.t() | nil, only(), String.t() | nil) :: String.t() | nil
  def shown(nil, _only, _asker), do: nil

  def shown(saved, only, asker),
    do: if(saved in offered(saved, only, asker), do: saved, else: @other)

  @doc "What `params` make of the Host `saved`, as attributes of a version. An older page sends none."
  @spec picked(map(), String.t() | nil, only(), String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def picked(%{"host" => ""}, _saved, _only, _asker), do: {:ok, %{default_instance: nil}}
  def picked(%{"host" => @kept}, _saved, _only, _asker), do: {:ok, %{}}

  def picked(%{"host" => name}, saved, only, asker) do
    if name in offered(saved, only, asker),
      do: {:ok, %{default_instance: name}},
      else: {:error, "Nothing saved. #{Instances.name()} offers no such Host. Pick another."}
  end

  def picked(_older, _saved, _only, _asker), do: {:ok, %{}}

  defp offered(saved, nil, _asker), do: names(saved)
  defp offered(_saved, _only, asker), do: Enum.uniq([Instances.name() | List.wrap(asker)])
end
