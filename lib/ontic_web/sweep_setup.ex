defmodule OnticWeb.SweepSetup do
  @moduledoc """
  What /evals/sweeps/:agent shows of an agent before its timed sweep is set up
  (ontic.evals_sweeps.page), and what Save does.

  Each function takes a machine, nil for this one. For a linked machine
  (ontic.evals_sweeps.linked) `OnticWeb.Peer.StudioController` answers with what it does here. A
  sweep spends a login of that machine each time, so only a link that sees the whole machine has it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Repo, Schedules, Stamp}
  alias Ontic.Evals.{Experiments, Suite, Sweeps}
  alias Ontic.Fleet.Store
  alias OnticWeb.Components.Marks
  alias OnticWeb.LinkedAsk

  @path "/peer/v1/operator/experiments/sweep"
  @times [{"0 3 * * 1", "Every Monday at "}, {"0 3 * * *", "Every day at "}]
  @changed "This agent or its sweep changed since. Look at it again."

  @typedoc """
  The agent with the `parts` of its instructions. `marked` are the digests of those that a sweep
  may try without, `cron` and `when` its time once it is set up, else nil, and `times` those to
  pick. `estimate` is what one change takes on the tasks in `folder`, and `problem` why that folder
  proves nothing. `login` is the one the runs spend, and `seen` the version of all this.
  """
  @type t :: %{
          slug: String.t(),
          name: String.t(),
          login: String.t(),
          parts: [%{digest: String.t(), text: String.t()}],
          marked: [String.t()],
          cron: String.t() | nil,
          when: String.t() | nil,
          times: [%{value: String.t(), label: String.t()}],
          folder: String.t(),
          estimate: Experiments.estimate() | nil,
          problem: String.t() | nil,
          seen: String.t()
        }

  @doc "The setup of the agent `slug` with the tasks in `folder`, or in the last one for nil."
  @spec read(String.t() | nil, String.t(), String.t() | nil) ::
          {:ok, t()} | {:error, :no_agent | String.t()}
  def read(machine, slug, folder \\ nil)

  def read(nil, slug, folder) do
    case Agents.get(slug) do
      %{kind: :chat} = agent -> {:ok, setup(agent, Sweeps.of_agent(agent.id), folder)}
      _none -> {:error, :no_agent}
    end
  end

  def read(name, slug, folder) do
    params = [agent: slug] ++ if(folder, do: [folder: folder], else: [])

    case LinkedAsk.get(name, @path, params, wait: :long) do
      {:ok, json} -> known(name, json)
      {:error, why} -> {:error, LinkedAsk.unread(name, why, "sweeps")}
    end
  end

  defp setup(agent, sweep, folder) do
    version = Agents.current_version(agent)
    parts = version.instructions |> Sweeps.parts() |> Enum.uniq_by(& &1.digest)
    routine = sweep && Schedules.get(sweep.schedule_id)
    there = MapSet.new(parts, & &1.digest)
    folder = if sweep, do: sweep.suite.folder, else: folder || last_folder()
    {estimate, problem} = takes(agent, folder)

    %{
      slug: agent.slug,
      name: agent.name,
      login: "#{Marks.harness_text(version.harness)} #{version.profile}",
      parts: for(part <- parts, do: Map.take(part, [:digest, :text])),
      marked: for(digest <- (sweep && sweep.parts) || [], digest in there, do: digest),
      cron: routine && routine.cron,
      when: routine && Schedules.Cadence.phrase(routine.cron),
      times:
        for(
          {value, label} <- @times,
          do: %{value: value, label: label <> Stamp.wall("03:00")}
        ),
      folder: folder,
      estimate: estimate,
      problem: problem,
      seen: seen(agent, sweep)
    }
  end

  defp last_folder do
    Repo.one(from s in Suite, order_by: [desc: s.inserted_at], limit: 1, select: s.folder) || ""
  end

  # What the folder holds and what one change takes there.
  defp takes(_agent, ""), do: {nil, nil}

  defp takes(agent, folder) do
    with {:ok, suite} <- Experiments.suite(folder),
         :ok <- Sweeps.complete(suite) do
      {Sweeps.estimate(agent, suite), nil}
    else
      {:error, reason} -> {nil, Sweeps.why(reason)}
    end
  end

  defp seen(agent, nil), do: "v#{agent.version}"
  defp seen(agent, sweep), do: "v#{agent.version} " <> DateTime.to_iso8601(sweep.updated_at)

  @doc """
  Marks the `parts` of the sweep that the agent has, or sets one up with the tasks in `folder` at
  the time `cron`. `seen` is the version that the page showed.
  """
  @spec save(String.t() | nil, String.t(), %{
          parts: [String.t()],
          folder: String.t(),
          cron: String.t(),
          seen: String.t()
        }) :: :ok | {:error, String.t()}
  def save(nil, slug, %{parts: [_ | _] = parts, folder: folder, cron: cron, seen: seen}) do
    with %{kind: :chat} = agent <- Agents.get(slug),
         sweep = Sweeps.of_agent(agent.id),
         ^seen <- seen(agent, sweep),
         {:ok, _sweep} <- put(agent, sweep, parts, folder, cron) do
      :ok
    else
      {:error, {:refused, words}} -> {:error, words}
      {:error, reason} -> {:error, Sweeps.why(reason)}
      _changed -> {:error, @changed}
    end
  end

  def save(nil, _slug, _nothing), do: {:error, "Mark a part first."}

  def save(name, slug, setup) do
    case LinkedAsk.post(name, @path, Map.put(setup, :agent, slug), wait: :long) do
      {:ok, _done} -> :ok
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  defp put(_agent, %{} = sweep, parts, _folder, _cron), do: Sweeps.mark(sweep, parts)

  defp put(agent, nil, parts, folder, cron) do
    Sweeps.create(%{
      name: "Sweep of #{agent.name}",
      agent_id: agent.id,
      folder: folder,
      parts: parts,
      cron: cron
    })
  end

  ## The machine that answers

  @doc "What `read/3` tells a linked machine about the `agent` in `params`, as JSON-ready maps."
  @spec answer(map()) :: {:ok, map()} | {:error, String.t()}
  def answer(%{"agent" => slug} = params) when is_binary(slug) do
    folder = with folder when not is_binary(folder) <- params["folder"], do: nil
    with {:error, :no_agent} <- read(nil, slug, folder), do: gone()
  end

  def answer(_params), do: gone()

  @doc "The Save of the owner on a linked machine."
  @spec tap(map()) :: {:ok, map()} | {:error, String.t()}
  def tap(%{
        "agent" => slug,
        "parts" => parts,
        "folder" => folder,
        "cron" => cron,
        "seen" => seen
      })
      when is_binary(slug) and is_list(parts) and is_binary(folder) and is_binary(cron) and
             is_binary(seen) do
    setup = %{parts: Enum.filter(parts, &is_binary/1), folder: folder, cron: cron, seen: seen}
    with :ok <- save(nil, slug, setup), do: {:ok, %{}}
  end

  def tap(_params), do: gone()

  defp gone, do: {:error, "That is not there any more."}

  ## The machine that asks

  @doc "Whether the machine `name` lets this one set up a sweep of its agents."
  @spec shown?(String.t()) :: boolean()
  def shown?(name),
    do: get_in(Store.get(name) || %{}, [:snapshot, "capabilities", "eval_sweeps"]) == true

  @doc "Where the sweep of the agent `slug` on `machine`, or here for nil, is set up."
  @spec path(String.t() | nil, String.t()) :: String.t()
  def path(nil, slug), do: "/evals/sweeps/#{slug}"
  def path(machine, slug), do: "/instances/#{machine}/evals/sweeps/#{slug}"

  # A setup that this Ontic can read whole, and no part of another one.
  defp known(
         _machine,
         %{"slug" => "" <> _ = slug, "name" => "" <> _ = name, "seen" => "" <> _ = seen} = json
       ) do
    {:ok,
     %{
       slug: slug,
       name: name,
       seen: seen,
       login: word(json["login"]) || "its login",
       parts:
         for(
           %{"digest" => "" <> _ = digest, "text" => "" <> _ = text} <- List.wrap(json["parts"]),
           do: %{digest: digest, text: text}
         ),
       marked: for("" <> _ = digest <- List.wrap(json["marked"]), do: digest),
       cron: word(json["cron"]),
       when: word(json["when"]),
       times:
         for(
           %{"value" => "" <> _ = value, "label" => "" <> _ = label} <- List.wrap(json["times"]),
           do: %{value: value, label: label}
         ),
       folder: word(json["folder"]) || "",
       estimate: estimate(json["estimate"]),
       problem: word(json["problem"])
     }}
  end

  defp known(machine, _other),
    do: {:error, "#{machine} runs another version of Ontic. Update both."}

  defp estimate(%{"runs" => runs, "known_cases" => known} = json)
       when is_integer(runs) and is_integer(known) do
    number = fn n -> if is_integer(n), do: n end

    %{
      runs: runs,
      known_cases: known,
      later: 0,
      no_second: false,
      minutes: number.(json["minutes"]),
      tokens: number.(json["tokens"]),
      rough: json["rough"] == true
    }
  end

  defp estimate(_none), do: nil

  defp word("" <> _ = word) when word != "", do: word
  defp word(_none), do: nil
end
