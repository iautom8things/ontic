defmodule Ontic.Memory.Linked do
  @moduledoc """
  Recall across linked machines (ontic.decision.linked_recall). `beside/5` asks them
  while this machine searches (ontic.ontology.req.recall_beside), and `answer/4` is what
  this machine tells one that asks (ontic.ontology.req.linked_recall).

  An answer only reads. The project is found here, by its repository, or by its slug when
  neither side has one. A question without a match ends there: it never searches
  other projects. The answer holds at most 3 sentences, and only when they fit.

  Facts of a project travel between linked machines (ontic.decision.fact_sync), so an
  answer names the fact of each sentence, and `beside/5` leaves out those that this
  machine holds.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.{AgentRpc, Outbox}
  alias Ontic.{Instances, Memory, Repo}
  alias Ontic.Ontology.Fact
  alias Ontic.Projects.{Project, Repository}

  require Logger

  @limit 3
  @budget_ms 1_000
  @question_max 500
  @sentence_max 1_200
  @receive_ms 900
  @refused_max 200

  @typedoc "What one linked machine has to say, as sentences of its own, and whether it has more."
  @type block :: %{
          required(:machine) => String.t(),
          required(:sentences) => [String.t()],
          optional(:more) => true
        }

  @doc """
  Runs `search` here and asks the linked machines `question` about `project` at the same
  time. Answers what `search` did, a block for each machine that has something, and one
  sentence that names the machines without an answer, or nil. A sentence whose fact this
  machine holds in the project is left out, also when it ended here or was merged into
  another.

  Only machines linked for `domain` are asked, and only when it is the project's own.
  The search here is never cut short. A machine has a second from the start, and nobody
  waits longer for it. `from` is the agent that asks, as `Ontic.Fleet.AgentRpc` takes it.
  """
  @spec beside((-> result), Project.t() | nil, String.t(), :work | :personal, map()) ::
          {result, [block()], String.t() | nil}
        when result: term()
  def beside(search, project, question, domain, from) do
    until = now() + @budget_ms

    asked =
      for peer <- peers(project, domain), do: {peer.name, ask(peer, project, question, from)}

    result = search.()

    answers =
      asked
      |> Enum.map(&elem(&1, 1))
      |> Task.yield_many(timeout: max(until - now(), 0), on_timeout: :kill_task)
      |> Enum.zip_with(asked, fn {_task, answer}, {name, _} -> {name, heard(answer)} end)

    {result, blocks(answers, project),
     missing(for {name, why} when is_binary(why) <- answers, do: "#{name} #{why}")}
  end

  defp blocks(answers, project) do
    heard = for {name, {[_ | _] = said, more?}} <- answers, do: {name, said, more?}
    held = held(for({_name, said, _more?} <- heard, {id, _text} <- said, do: id), project)

    for {name, said, more?} <- heard,
        [_ | _] = new <- [for({id, text} <- said, id not in held, do: text)] do
      block = %{machine: name, sentences: new}
      if more?, do: Map.put(block, :more, true), else: block
    end
  end

  # By id, because a fact whose ref was taken here has another one. An older Ontic
  # names no facts, and another machine may send anything in place of an id.
  defp held(ids, project) do
    case for id <- ids, {:ok, id} <- [Ecto.UUID.cast(id)], do: id do
      [] ->
        []

      ids ->
        Repo.all(
          from f in Fact, where: f.project_id == ^project.id and f.id in ^ids, select: f.id
        )
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp peers(%Project{domain: domain}, domain) do
    case Instances.read_peers() do
      {:ok, %{peers: peers}} ->
        for %{name: name} = peer <- peers,
            domain in peer.allowed_domains,
            {:ok, peer} <- [AgentRpc.peer(name)],
            do: peer

      {:error, _why} ->
        []
    end
  end

  defp peers(_project, _domain), do: []

  # The machine is asked on a link that is open already, so one that sleeps costs nothing.
  defp ask(peer, project, question, from) do
    Task.Supervisor.async_nolink(Ontic.Search.Tasks, fn ->
      case Repository.of(project) do
        {:ok, key} -> request(peer, project, %{question: question, repo: key}, from)
        :none -> request(peer, project, %{question: question, slug: project.slug}, from)
        :unknown -> :unknown
      end
    end)
  end

  defp request(peer, project, params, from) do
    params = %{params | question: String.slice(params.question, 0, @question_max)}
    opts = [open_only: true, receive_ms: @receive_ms]
    AgentRpc.request(peer, project.domain, :get, "/recall", params, from, opts)
  end

  # Sentences with the ids of their facts, or in words why there are none. Another
  # machine wrote what comes back, so it is held to the same limits here.
  defp heard({:ok, {:ok, %{"answered" => true, "sentences" => said} = answer}})
       when is_list(said) do
    ids = if is_list(answer["ids"]), do: answer["ids"], else: []

    said =
      for {text, at} <- said |> Enum.take(@limit) |> Enum.with_index(),
          is_binary(text),
          do: {Enum.at(ids, at), text |> plain() |> unnamed() |> short()}

    {said, answer["more"] == true}
  end

  defp heard({:ok, {:cross_domain, _domain}}), do: {[], false}
  defp heard({:ok, {:error, :offline}}), do: "is offline"
  defp heard({:ok, {:error, :outdated}}), do: "runs an older Ontic that cannot be asked"
  defp heard({:ok, :unknown}), do: "was not asked, because this project's repository is not known"

  defp heard({:ok, {:error, why}}) when is_binary(why),
    do: "gave no answer (#{String.slice(why, 0, @refused_max)})"

  defp heard({:exit, _reason}), do: "could not be asked"
  defp heard(_late), do: "did not answer in time"

  defp missing([]), do: nil
  defp missing(why), do: "Linked machines may remember more: #{Enum.join(why, ", ")}."

  @typedoc """
  `answered` is false when the search took too long or failed, `match` says whether
  this machine has the project, `more` that it knows more than it tells. `ids` names the fact of each sentence, in their order.
  """
  @type answer :: %{String.t() => boolean() | [String.t()]}

  @doc """
  Answers `params` (`question`, and `repo` or `slug`) for an agent on `peer` that
  reads `domain`. The caller has checked that the machine may ask at all. It takes a
  second at most and never raises. `:budget_ms` is for tests.
  """
  @spec answer(String.t(), :work | :personal, map(), keyword()) :: answer()
  def answer(peer, domain, params, opts \\ []) do
    task =
      Task.Supervisor.async_nolink(Ontic.Search.Tasks, fn -> read(peer, domain, params) end)

    case Task.yield(task, opts[:budget_ms] || @budget_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} ->
        answer

      late_or_failed ->
        Logger.warning("A linked machine's recall got no answer: #{why(late_or_failed)}")
        said(false, false, [])
    end
  end

  # The reason can hold the question, so the log names only what kind it was.
  defp why(nil), do: "it took too long"
  defp why({:exit, _reason}), do: "it failed"

  defp read(peer, domain, params) do
    with question when is_binary(question) <- params["question"],
         {_from, domains} <- Outbox.pull_policy(peer),
         true <- domain in domains,
         %Project{} = project <- project(params, domain) do
      question = String.slice(question, 0, @question_max)

      # One more than it tells, to say whether there is more.
      case Memory.recall(question, as: {:agent, domain}, project: project, limit: @limit + 1) do
        {:fits, lines} ->
          true |> said(true, Enum.take(lines, @limit)) |> Map.put("more", length(lines) > @limit)

        {:near, _lines} ->
          said(true, true, [])
      end
    else
      _no_match -> said(true, false, [])
    end
  end

  defp said(answered?, match?, lines) do
    %{
      "answered" => answered?,
      "match" => match?,
      "sentences" => Enum.map(lines, &sentence/1),
      "ids" => Enum.map(lines, & &1.id)
    }
  end

  # Only an open project of the asked domain counts. The one that stands for a
  # repository here is the one ontic.agents.project_repository names.
  defp project(%{"repo" => key}, domain) when is_binary(key) do
    if Repository.shared?(key), do: holder(open(domain), key)
  end

  defp project(%{"slug" => slug}, domain) when is_binary(slug) do
    with %Project{} = project <- Enum.find(open(domain), &(&1.slug == slug)),
         :none <- Repository.of(project),
         do: project,
         else: (_ -> nil)
  end

  defp project(_params, _domain), do: nil

  defp holder(projects, key) do
    case Enum.find(projects, &(&1.repo_key == key)) do
      nil ->
        found = Repository.all(Enum.filter(projects, &is_binary(&1.workdir)))
        Enum.find(projects, &(found[&1.id] == {:ok, key}))

      tracked ->
        tracked
    end
  end

  defp open(domain),
    do: Repo.all(from p in Project, where: p.domain == ^domain and is_nil(p.archived_at))

  # A ref opens nothing on the machine that asked, so it loses its brackets.
  defp sentence(line), do: line |> marked() |> short()

  defp marked(line) do
    text = line |> Memory.text() |> plain()
    if line.confirmed?, do: text, else: text <> " Not confirmed."
  end

  @doc "A line whole, as an agent on another machine reads it: without its ref, and whether it is confirmed."
  @spec told(Memory.line()) :: String.t()
  def told(line), do: line |> marked() |> unnamed()

  defp plain(text), do: String.replace(text, ~r/\[{2}(f-\w+)\]{2}/, "\\1")

  # The ref it ends on could be that of another fact here, so an agent never reads it.
  defp unnamed(text),
    do: String.replace(text, ~r/ f-(?:[0-9a-z]){7}(?=( Not confirmed\.)?\z)/, "")

  defp short(text) do
    if String.length(text) > @sentence_max,
      do: String.slice(text, 0, @sentence_max - 6) <> " [cut]",
      else: text
  end
end
