defmodule OnticWeb.LinkedEvals do
  @moduledoc """
  The experiments of a linked machine, to read (ontic.studio.linked) and to run
  (ontic.studio.linked_runs).

  `OnticWeb.Peer.StudioController` answers with `answer/2`, and `read/3` asks it from the other
  side when the owner opens a page of it. A page crosses whole, as `OnticWeb.Studio.Pages` reads
  it, so both machines draw the same. Two that shape it in another way say so (`@shape`).

  A link for one domain sees the experiments on agents of that domain and none without an agent. A
  project of the other domain that the owner opened to it stays shut here. A judge on a login of
  the other domain and why a run on such a login stopped stay home too.

  Runs spend a login of that machine, so only a link that sees the whole machine starts or stops
  them (`run/2`). The page of an experiment then says which login: its `acts`. Those of a pair name
  the login of each judge, and who is asked now (`OnticWeb.LinkedJudges`).
  """
  alias Ontic.{Agents, Domains, Instances, Repo}
  alias Ontic.Evals.Experiments
  alias Ontic.Fleet.Store
  alias Ontic.Projects.Project
  alias OnticWeb.{LinkedAsk, LinkedJudges}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.Studio.Pages

  import Ecto.Query, only: [from: 2]

  @path "/peer/v1/operator/experiments"
  @gone "That is not there any more."

  @steps %{"start" => :start, "confirm" => :confirm, "continue" => :continue, "stop" => :stop}

  # Raise it when a page of the Studio reads another shape than before. The test of
  # `OnticWeb.Studio.Source` that names every key says when.
  @shape 1

  @actions %{"index" => :index, "show" => :show, "pair" => :pair}

  ## The machine that answers

  @doc """
  The page `params` name, as a link for `domains` may see it. The page new is where a change to
  the text of an `agent` starts (`OnticWeb.Studio.Source.start_from/1`), for a link that sees the
  whole machine. The page judges is what the judges of a pair say, for such a link too.
  """
  @spec answer(map(), [:work | :personal], boolean()) :: {:ok, map()} | {:error, String.t()}
  def answer(params, domains, whole? \\ true)

  def answer(%{"page" => "new"} = params, domains, whole?) do
    with true <- whole? and Scope.sees_all?(domains),
         slug when is_binary(slug) <- params["agent"],
         %{} = from <- Pages.source().start_from(slug) do
      {:ok, %{"shape" => @shape, "page" => pack(from)}}
    else
      _none -> {:error, @gone}
    end
  end

  def answer(%{"page" => "judges"} = params, domains, whole?) do
    with true <- whole? and Scope.sees_all?(domains),
         %{judges: [_ | _]} = page <- Pages.read(:pair, params) do
      {:ok, judges(page)}
    else
      _none -> {:error, @gone}
    end
  end

  def answer(params, domains, whole?) do
    seen = seen(Enum.uniq(domains))
    whole? = whole? and Scope.sees_all?(domains)

    with action when action != nil <- @actions[params["page"]],
         true <- action == :index or sees?(seen, params["id"]),
         %{} = page <- Pages.read(action, params) do
      page = if whole? and action == :show, do: page, else: to_read(page)
      answer = %{"shape" => @shape, "page" => page |> narrowed(seen) |> pack()}

      acts = if whole?, do: acts(page)
      {:ok, if(acts, do: Map.put(answer, "acts", acts), else: answer)}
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

  defp judges(page),
    do: %{"shape" => @shape, "page" => pack(Map.take(page, [:judges])), "acts" => acts(page)}

  # The login that its runs spend, or the one of each judge.
  defp acts(%{judges: [_ | _], experiment: %{id: id}, task: task, n: n}) do
    %{asking: asking, refusal: refusal} = LinkedJudges.state({id, task.id, n})
    %{"logins" => Pages.source().judge_logins(id), "asking" => asking, "refusal" => refusal}
  end

  defp acts(%{judges: []}), do: nil
  defp acts(%{experiment: %{id: id}}), do: %{"login" => Pages.source().login(id)}
  defp acts(_index), do: nil

  # What waits for the owner's answer or a machine is only for a link that can give it.
  defp to_read(%{experiment: experiment} = page) do
    next = with {step, _takes} <- experiment[:next], do: {step, nil}
    %{page | experiment: Map.merge(experiment, %{next: next, asks: nil, machines: []})}
  end

  defp to_read(page), do: page

  defp narrowed(%{experiments: experiments, trends: trends}, seen) do
    %{
      experiments: for(one <- experiments, sees?(seen, one.id), do: unnamed(one, seen)),
      trends: Enum.filter(trends, fn trend -> Enum.all?(trend.points, &sees?(seen, &1.id)) end)
    }
  end

  defp narrowed(%{experiment: experiment} = page, seen),
    do: judged(%{page | experiment: unnamed(experiment, seen)}, seen)

  # Why a run stopped can name the login it was on.
  defp unnamed(experiment, :all), do: experiment

  defp unnamed(experiment, %{own: own}),
    do: if(own[experiment.id], do: experiment, else: %{experiment | reason: nil})

  defp judged(%{judges: judges} = page, %{only: only}),
    do: %{page | judges: Enum.filter(judges, &(&1.domain == only))}

  defp judged(page, _seen), do: page

  # Terms keep the tuples and atoms that the page is made of.
  defp pack(page), do: page |> :erlang.term_to_binary([:compressed]) |> Base.encode64()

  @doc """
  What the owner asked for on a linked machine: `ask` is step, with the `step` of the page and the
  answer `protected`, or place, with the machine `name` for the runs. `on` is where the page said
  they run. A step fits one status alone, so one that comes twice starts nothing more. Answers the
  page of the experiment after it.

  A change to the text of an `agent` there has three more: plan, with the texts `today` and
  `text` and the `task`, which answers the `id` of the plan, and add_folder with a `path` and
  remove_folder with a `folder`, which answer the page new.

  The ask judges starts judges on a pair and answers the page judges: `who` is all, or the key of
  one that takes its test, and `logins` those that the page showed for them.
  """
  @spec run(map(), [:work | :personal]) :: {:ok, map()} | {:error, String.t()}
  def run(%{"agent" => slug} = params, domains) when is_binary(slug) do
    if Pages.source().start_from(slug), do: draft(params, domains), else: {:error, @gone}
  end

  def run(%{"ask" => "judges", "id" => id, "who" => who} = params, domains)
      when is_binary(id) and is_binary(who) do
    with true <- Scope.sees_all?(domains),
         %{judges: [_ | _]} = page <- Pages.read(:pair, params),
         {:ok, ask} <- judging(who, page, params["logins"]),
         :ok <- LinkedJudges.start({id, page.task.id, page.n}, who, ask) do
      {:ok, judges(page)}
    else
      {:error, why} -> {:error, why}
      _none -> {:error, @gone}
    end
  end

  def run(%{"id" => id} = params, domains) when is_binary(id) do
    with true <- sees?(seen(Enum.uniq(domains)), id),
         %{} = experiment <- Pages.source().experiment(id),
         :ok <- take(params, experiment) do
      answer(%{"page" => "show", "id" => id}, domains)
    else
      {:error, why} -> {:error, why}
      _none -> {:error, @gone}
    end
  end

  def run(_params, _domains), do: {:error, "Name an experiment, and what to do."}

  # What the tap starts, while the judges and their logins are those that the page showed.
  defp judging(who, %{judges: judges, experiment: %{id: id}, task: task, n: n}, shown) do
    source = Pages.source()

    case {asked(judges, who), logins(judges, who, source.judge_logins(id))} do
      {[_ | _], ^shown} when who == "all" -> {:ok, fn -> source.ask(id, task.id, n) end}
      {[_one], ^shown} -> {:ok, fn -> source.examine(id, who) end}
      _changed -> {:error, "The judges there changed meanwhile. Look at them again."}
    end
  end

  @doc "The `judges` that a tap for `who` asks: all that passed their test, or one that did not."
  @spec asked([map()], String.t()) :: [map()]
  def asked(judges, "all"), do: Enum.filter(judges, & &1.passed)
  def asked(judges, key), do: Enum.filter(judges, &(&1.key == key and not &1.passed))

  @doc "The login of each judge that a tap for `who` asks."
  @spec logins([map()], String.t(), %{String.t() => String.t()}) :: [String.t() | nil]
  def logins(judges, who, logins), do: for(judge <- asked(judges, who), do: logins[judge.key])

  defp draft(%{"ask" => "plan", "today" => today, "text" => text, "task" => task} = params, _)
       when is_binary(today) and is_binary(text) and is_binary(task) do
    with {:ok, id} <-
           Pages.source().plan(params["agent"], %{today: today, text: text, task: task}),
         do: {:ok, %{"id" => id}}
  end

  defp draft(%{"ask" => "add_folder", "agent" => slug, "path" => "" <> _ = path}, domains) do
    with {:ok, task} <- Pages.source().add_folder(slug, path),
         {:ok, page} <- answer(%{"page" => "new", "agent" => slug}, domains),
         do: {:ok, Map.put(page, "task", task)}
  end

  defp draft(%{"ask" => "remove_folder", "agent" => slug, "folder" => "" <> _ = id}, domains) do
    :ok = Pages.source().remove_folder(slug, id)
    answer(%{"page" => "new", "agent" => slug}, domains)
  end

  defp draft(_params, _domains), do: {:error, "Name a change, and what to do."}

  # A stop spends nothing, so it goes through wherever the runs are.
  defp take(%{"ask" => "step", "step" => "stop"}, %{id: id}),
    do: Pages.source().step(id, :stop, nil)

  defp take(params, %{machine: machine, id: id}) do
    case params do
      %{"on" => on} when on != machine ->
        {:error, "Its runs go to another machine now. Look at it again."}

      %{"ask" => "step", "step" => step} when is_map_key(@steps, step) ->
        protected = if is_boolean(params["protected"]), do: params["protected"]
        Pages.source().step(id, @steps[step], protected)

      %{"ask" => "place", "name" => "" <> _ = name} ->
        Pages.source().place(id, name)

      _other ->
        {:error, "Name an experiment, and what to do."}
    end
  end

  ## The machine that asks

  @doc "Every linked machine, with nil when it can be asked now, else why its experiments are not here."
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines, do: LinkedAsk.machines("experiments", "experiments", "experiments")

  @doc "Whether the machine `name` lets this one try a change on its agents."
  @spec changes?(String.t()) :: boolean()
  def changes?(name),
    do: get_in(Store.get(name) || %{}, [:snapshot, "capabilities", "eval_changes"]) == true

  @doc "One page of the machine `name`, or why there is none."
  @spec read(String.t(), Pages.action() | :new | :judges, map()) ::
          {:ok, map()} | {:error, String.t()}
  def read(name, action, params) do
    asked =
      params
      |> Map.take(~w(id task n left right agent))
      |> Map.put("page", action)
      |> Map.to_list()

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
  defp unpack(%{"shape" => @shape, "page" => page} = body) when is_binary(page) do
    with {:ok, terms} <- Base.decode64(page),
         %{} = page <- Plug.Crypto.non_executable_binary_to_term(terms, [:safe]),
         do: {:ok, Map.merge(page, may(body))},
         else: (_other -> {:error, :other})
  rescue
    ArgumentError -> {:error, :other}
  end

  defp unpack(_other), do: {:error, :other}

  # An older Ontic, and one that shows a part of it, leave its runs to that machine.
  defp may(%{"acts" => %{"login" => "" <> _ = login}}), do: %{acts: %{login: login}}

  defp may(%{"acts" => %{"logins" => %{} = logins} = acts}) do
    logins = for {"" <> _ = key, "" <> _ = login} <- logins, into: %{}, do: {key, login}
    word = &with("" <> _ = word <- acts[&1], do: word, else: (_none -> nil))
    %{acts: %{logins: logins, asking: word.("asking"), refusal: word.("refusal")}}
  end

  defp may(_body), do: %{}

  @doc "Sends what the owner asked for to the machine `name`, once. Answers the page after it."
  @spec act(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def act(name, params) do
    with {:ok, body} <- LinkedAsk.post(name, @path, params, wait: :long),
         {:ok, page} <- unpack(body) do
      {:ok, page}
    else
      {:error, :other} -> {:error, LinkedAsk.undone(name, :late)}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  @doc """
  Sends one step of a change to the text of an agent on the machine `name`, once. Answers what
  `run/2` does: the `id` of a plan, or the page `from` with the `task` to pick.
  """
  @spec change(String.t(), map()) ::
          {:ok, String.t()} | {:ok, map(), String.t() | nil} | {:error, String.t()}
  def change(name, params) do
    case LinkedAsk.post(name, @path, params, wait: :long) do
      {:ok, %{"id" => "" <> _ = id}} ->
        {:ok, id}

      {:ok, body} ->
        with {:ok, from} <- unpack(body),
             do: {:ok, from, body["task"]},
             else: (_other -> {:error, LinkedAsk.undone(name, :late)})

      {:error, why} ->
        {:error, LinkedAsk.undone(name, why)}
    end
  end

  @doc "The address of the Studio's pages about `machine`, or about this one for nil."
  @spec base(String.t() | nil) :: String.t()
  def base(nil), do: "/evals"
  def base(machine), do: "/instances/#{machine}/evals"

  @doc "Where a change to the text of the agent `slug` on `machine`, or here for nil, is written."
  @spec new_path(String.t() | nil, String.t()) :: String.t()
  def new_path(machine, slug), do: "#{base(machine)}/new?agent=#{URI.encode_www_form(slug)}"
end
