defmodule OnticWeb.LinkedEvals do
  @moduledoc """
  The experiments of a linked machine, to read (ontic.studio.linked).

  `OnticWeb.Peer.StudioController` answers with `answer/2`, and `read/3` asks it from the other
  side when the owner opens a page of it. A page crosses whole, as `OnticWeb.Studio.Pages` reads
  it, so both machines draw the same. Two that shape it in another way say so (`@shape`).

  A link for one domain sees the experiments on agents of that domain and none without an agent. A
  project of the other domain that the owner opened to it stays shut here. A judge on a login of
  the other domain and why a run on such a login stopped stay home too. Nothing is started, stopped
  or changed over it.
  """
  alias Ontic.{Agents, Domains, Instances, Repo}
  alias Ontic.Evals.Experiments
  alias Ontic.Projects.Project
  alias OnticWeb.LinkedAsk
  alias OnticWeb.Peer.Scope
  alias OnticWeb.Studio.Pages

  import Ecto.Query, only: [from: 2]

  @path "/peer/v1/operator/experiments"
  @gone "That is not there any more."

  # Raise it when a page of the Studio reads another shape than before. The test of
  # `OnticWeb.Studio.Source` that names every key says when.
  @shape 1

  @actions %{"index" => :index, "show" => :show, "pair" => :pair}

  ## The machine that answers

  @doc "The page `params` name, as a link for `domains` may see it."
  @spec answer(map(), [:work | :personal]) :: {:ok, map()} | {:error, String.t()}
  def answer(params, domains) do
    seen = seen(Enum.uniq(domains))

    with action when action != nil <- @actions[params["page"]],
         true <- action == :index or sees?(seen, params["id"]),
         %{} = page <- Pages.read(action, params) do
      {:ok, %{"shape" => @shape, "page" => page |> to_read(seen) |> pack()}}
    else
      _none -> {:error, @gone}
    end
  end

  # The experiments that a link may see, each with whether its login is of the link's domain.
  defp seen([_work, _personal]), do: :all
  defp seen([]), do: %{only: nil, own: %{}}

  defp seen([only]) do
    listed = Experiments.list(limit: 500)
    shut = Repo.all(from p in Project, where: p.domain != ^only, select: p.id)
    ids = for %{agent_id: "" <> _ = id} <- listed, uniq: true, do: id
    its = for id <- ids, Scope.agent_domain(Agents.get(id)) == only, do: id

    own =
      for %{agent_id: agent, project_id: project} = experiment <- listed,
          agent in its and project not in shut,
          into: %{},
          do: {experiment.id, Domains.domain_of({experiment.harness, experiment.profile}) == only}

    %{only: only, own: own}
  end

  defp sees?(:all, _id), do: true
  defp sees?(%{own: own}, id), do: is_map_key(own, id)

  # What waits for the owner's answer or a machine is asked on this machine alone.
  defp to_read(%{experiments: experiments, trends: trends}, seen) do
    %{
      experiments: for(one <- experiments, sees?(seen, one.id), do: unnamed(one, seen)),
      trends: Enum.filter(trends, fn trend -> Enum.all?(trend.points, &sees?(seen, &1.id)) end)
    }
  end

  defp to_read(%{experiment: experiment} = page, seen) do
    next = with {step, _takes} <- experiment[:next], do: {step, nil}
    experiment = Map.merge(experiment, %{next: next, asks: nil, machines: []})
    judged(%{page | experiment: unnamed(experiment, seen)}, seen)
  end

  # Why a run stopped can name the login it was on.
  defp unnamed(experiment, :all), do: experiment

  defp unnamed(experiment, %{own: own}),
    do: if(own[experiment.id], do: experiment, else: %{experiment | reason: nil})

  defp judged(%{judges: judges} = page, %{only: only}),
    do: %{page | judges: Enum.filter(judges, &(&1.domain == only))}

  defp judged(page, _seen), do: page

  # Terms keep the tuples and atoms that the page is made of.
  defp pack(page), do: page |> :erlang.term_to_binary([:compressed]) |> Base.encode64()

  ## The machine that asks

  @doc "Every linked machine, with nil when it can be asked now, else why its experiments are not here."
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines, do: LinkedAsk.machines("experiments", "experiments", "experiments")

  @doc "One page of the machine `name`, or why there is none."
  @spec read(String.t(), Pages.action(), map()) :: {:ok, map()} | {:error, String.t()}
  def read(name, action, params) do
    asked =
      params |> Map.take(~w(id task n left right)) |> Map.put("page", action) |> Map.to_list()

    with {^name, nil} <- List.keyfind(machines(), name, 0),
         {:ok, body} <- LinkedAsk.get(name, @path, asked),
         {:ok, page} <- unpack(body) do
      {:ok, page}
    else
      {:error, :other} -> {:error, "#{name} runs another version of Ontic. Update both."}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, "experiments")}
      {^name, why} -> {:error, why}
      nil -> {:error, "#{name} is not linked to #{Instances.name()}."}
    end
  end

  # Only terms without code and with atoms that this Ontic knows.
  defp unpack(%{"shape" => @shape, "page" => page}) when is_binary(page) do
    with {:ok, terms} <- Base.decode64(page),
         %{} = page <- Plug.Crypto.non_executable_binary_to_term(terms, [:safe]),
         do: {:ok, page},
         else: (_other -> {:error, :other})
  rescue
    ArgumentError -> {:error, :other}
  end

  defp unpack(_other), do: {:error, :other}

  @doc "The address of the Studio's pages about `machine`, or about this one for nil."
  @spec base(String.t() | nil) :: String.t()
  def base(nil), do: "/evals"
  def base(machine), do: "/instances/#{machine}/evals"
end
