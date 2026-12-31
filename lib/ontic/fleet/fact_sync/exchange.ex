defmodule Ontic.Fleet.FactSync.Exchange do
  @moduledoc """
  One run of the fact sync with one linked machine (ontic.platform.fact_sync). The machine
  that opened the link does both directions, since the other one may not be able to connect.

    1. It asks which domains the other side shares and goes on with those that both do. So no
       project of a domain that one link leaves out is named there.
    2. It sends the identity and one digest of each project here. A project whose digests are
       equal is done, so a run with nothing new costs two small requests.
    3. For the others both sides compare 256 digests, then the marks of the facts in the
       buckets that differ (`Ontic.Ontology.Sync`).
    4. It fetches each fact whose mark differs or that is missing here and merges it. Then it
       pushes each one that still differs or is missing there. Both go in small batches with a
       pause after each.
    5. The merges of two things go beside the facts, all of a project in one request, when
       their digests differ (`Ontic.Ontology.Sync.Things`). A machine that does not name such a
       digest is on an older Ontic and gets none. What is not one any more is taken apart
       before the facts, and what became one is merged after them, on each side by itself.
    6. It compares again, as a link can point at a fact that came later. It stops when both
       sides are equal, or when a pass changed nothing.

  What still differs then stays home on one side. `settled` keeps the two digests, so
  that the same difference is not worked through again, and the other machine is told. Each
  comparison also carries how many facts stay home on each side, by reason.

  Nothing is remembered about how far a run came. One that breaks off starts from the digests
  the next time and finds only what is missing. The first time a machine takes in facts it
  waits for its backup (`Ontic.Fleet.FactSync.backup/0`), and the run comes back later.

  Each batch asks again whether the link has the project's domain and whether that machine may
  ask here (`Ontic.Fleet.FactSync.allowed?/2`). The other side checks the same.
  """
  alias Ontic.Fleet.{Answer, FactSync, Peer, Store}
  alias Ontic.Fleet.FactSync.Match
  alias Ontic.Instances
  alias Ontic.Ontology.Sync
  alias Ontic.Ontology.Sync.Things

  @batch 300
  @passes 4
  @push_bytes 4_000_000
  @pause_ms 100

  @typedoc "What a run did for one project."
  @type outcome :: %{
          state: :same | :held | :apart,
          reason: Match.reason() | nil,
          taken: non_neg_integer(),
          sent: non_neg_integer(),
          held: FactSync.held()
        }

  @typedoc """
  The two digests that a run could not bring together, by project, and what stayed home then
  for a reason that no database keeps.
  """
  @type settled :: %{
          String.t() => {String.t(), String.t(), FactSync.held()},
          {:things, String.t()} => {String.t(), String.t()}
        }

  @doc "Runs with the machine `name`. Answers what became of each project, by its id."
  @spec run(String.t(), settled()) ::
          {:ok, %{String.t() => outcome()}, settled()}
          | {:error, :skipped | :busy | :no_backup | String.t()}
  def run(name, settled \\ %{}) do
    with %{status: :online} = peer <- Store.get(name),
         true <- Store.opens?(peer),
         true <- FactSync.takes?(peer),
         [_ | _] = domains <- FactSync.domains(name) do
      here = domains |> both(name) |> Match.here()

      {ready, apart} =
        here
        |> Enum.map(&{&1, Match.own(&1, here)})
        |> Enum.split_with(&match?({_entry, :ok}, &1))

      apart = Map.new(apart, fn {entry, {:error, why}} -> {entry.project.id, apart(why)} end)
      compared(name, Enum.map(ready, &elem(&1, 0)), apart, settled)
    else
      _off_older_or_not_shared -> {:error, :skipped}
    end
  catch
    {:stop, :closed} -> {:ok, closed(name), settled}
    {:stop, why} -> {:error, why}
  end

  # Asked in each run, as the owner can change the link there at any time. A machine that does
  # not say it is on an older Ontic, and gets no project named.
  defp both(domains, name) do
    case ask(name, "compare", %{projects: []}) do
      %{"domains" => theirs} when is_list(theirs) ->
        Enum.filter(domains, &(to_string(&1) in theirs))

      _older ->
        throw({:stop, :skipped})
    end
  end

  # The other machine does not let this one read there.
  defp closed(name) do
    for %{project: project} <- Match.here(FactSync.domains(name)),
        into: %{},
        do: {project.id, apart(:closed_there)}
  end

  defp compared(_name, [], outcomes, settled), do: {:ok, outcomes, settled}

  defp compared(name, entries, outcomes, settled) do
    {outcomes, settled} =
      for {entry, answer} <- compare(name, entries, settled), reduce: {outcomes, settled} do
        {outcomes, settled} ->
          id = entry.project.id
          {entry, answer, settled} = things(name, entry, answer, settled)
          {outcome, pair} = project(name, entry, answer, settled[id])
          settled = if pair, do: Map.put(settled, id, pair), else: Map.delete(settled, id)
          if outcome.state != :apart, do: Things.settle(entry.project)
          {Map.put(outcomes, id, outcome), settled}
      end

    {:ok, outcomes, settled}
  end

  # Both sides hold the same merges after this, but for one with a secret in a name.
  defp things(name, %{things: ours} = entry, %{"things" => theirs} = answer, settled)
       when ours != theirs do
    %{project: %{id: id} = project, identity: identity} = entry

    if settled[{:things, id}] == {ours, theirs} do
      {entry, answer, settled}
    else
      backed_up!()
      sent = ask(name, "things", %{project: identity, things: Things.states(project)})

      with {:error, why} <- Things.take(project, sent["things"]), do: throw({:stop, why})
      pause()

      # What was taken apart changed the facts.
      case compare(name, [entry], %{}) do
        [{%{things: ours} = entry, %{"things" => theirs} = answer}] when ours != theirs ->
          {entry, answer, Map.put(settled, {:things, id}, {ours, theirs})}

        [{entry, answer}] ->
          {entry, answer, Map.delete(settled, {:things, id})}
      end
    end
  end

  defp things(_name, entry, answer, settled), do: {entry, answer, settled}

  defp compare(name, entries, settled) do
    entries =
      for %{project: project} = entry <- entries do
        Map.merge(entry, %{
          things: Things.digest(project),
          digest: FactSync.digest(project, name),
          held: FactSync.at_home(project, name)
        })
      end

    sent =
      for entry <- entries do
        {ours, theirs, rest} = settled[entry.project.id] || {nil, nil, %{}}

        Map.merge(entry.identity, %{
          "digest" => entry.digest,
          "things" => entry.things,
          "settled" => [ours, theirs],
          "held" => FactSync.held(entry.held, rest)
        })
      end

    case ask(name, "compare", %{projects: sent}) do
      %{"projects" => answers} when length(answers) == length(entries) ->
        Enum.zip(entries, answers)

      _unreadable ->
        throw({:stop, "#{name} sent an answer Ontic could not read."})
    end
  end

  defp project(_name, _entry, %{"reason" => why}, _settled), do: {apart(Match.heard(why)), nil}

  defp project(name, %{digest: ours} = entry, %{"digest" => theirs} = answer, settled) do
    none = %{state: :same, reason: nil, taken: 0, sent: 0, held: known(entry, answer)}

    case settled do
      _any when ours == theirs -> {none, nil}
      {^ours, ^theirs, rest} -> {%{none | state: :held} |> held(rest), settled}
      _another -> pass(name, entry, {ours, theirs}, none, 1)
    end
  end

  # What both databases say.
  defp known(entry, answer), do: FactSync.held(entry.held, answer["held"] || %{})

  defp pass(name, entry, before, outcome, n) do
    outcome = exchange(name, entry, outcome)

    case compare(name, [entry], %{}) do
      [{_entry, %{"reason" => why}}] ->
        {%{outcome | state: :apart, reason: Match.heard(why)}, nil}

      [{%{digest: same} = entry, %{"digest" => same} = answer}] ->
        {%{outcome | held: known(entry, answer)}, nil}

      [{%{digest: ours} = entry, %{"digest" => theirs} = answer}]
      when {ours, theirs} == before or n == @passes ->
        known = known(entry, answer)
        settled = {ours, theirs, Map.drop(outcome.held, Map.keys(known))}
        # So that the other machine knows it too.
        compare(name, [entry], %{entry.project.id => settled})
        {%{outcome | state: :held, held: Map.merge(outcome.held, known)}, settled}

      [{%{digest: ours}, %{"digest" => theirs}}] ->
        pass(name, entry, {ours, theirs}, outcome, n + 1)
    end
  end

  defp apart(why), do: %{state: :apart, reason: why, taken: 0, sent: 0, held: %{}}

  defp exchange(name, %{project: project, identity: identity}, outcome) do
    theirs = ask(name, "digests", %{project: identity})["digests"]
    if not is_map(theirs), do: throw({:stop, "#{name} sent digests Ontic could not read."})
    ours = Sync.digests(project, name)

    # What a pass counts as held it counts anew, so only the last pass says it.
    outcome = %{outcome | held: %{}}

    buckets = differing(ours, theirs)

    # All at once, 60 bytes for a fact. Each change makes a machine read its marks anew, so
    # small parts would cost more than they save.
    theirs = ask(name, "ids", %{project: identity, buckets: buckets})["ids"]
    if not is_map(theirs), do: throw({:stop, "#{name} sent ids Ontic could not read."})

    fetched =
      theirs
      |> missing(Sync.ids(project, buckets, name))
      |> Enum.chunk_every(@batch)
      |> Enum.reduce(outcome, &fetch(name, project, identity, &1, &2))

    project
    |> Sync.ids(buckets, name)
    |> missing(theirs)
    |> Enum.chunk_every(@batch)
    |> Enum.reduce(fetched, &push(name, project, identity, &1, &2))
  end

  defp differing(ours, theirs) do
    for n <- 0..255, ours[n] != theirs[to_string(n)], do: n
  end

  # The ids of `marks` that the other side lacks or has in another state.
  defp missing(marks, others), do: for({id, mark} <- marks, others[id] != mark, do: id)

  # The answer can leave ids out to stay small. They are asked for again, as long as each
  # answer deals with some.
  defp fetch(_name, _project, _identity, [], outcome), do: outcome

  defp fetch(name, project, identity, ids, outcome) do
    backed_up!()
    answer = ask(name, "fetch", %{project: identity, ids: ids})

    case answer do
      %{"rows" => rows, "later" => later, "held" => held} when is_list(rows) and is_list(later) ->
        taken =
          if rows == [],
            do: %{new: 0, changed: 0, refused: %{}},
            else: import!(project, name, rows)

        pause()
        outcome = %{outcome | taken: outcome.taken + taken.new + taken.changed}
        outcome = outcome |> held(held) |> held(taken.refused)

        if length(later) < length(ids),
          do: fetch(name, project, identity, later, outcome),
          else: outcome

      _unreadable ->
        throw({:stop, "#{name} sent facts Ontic could not read."})
    end
  end

  defp import!(project, name, rows) do
    allowed!(name, project.domain)

    case Sync.import(project, name, rows) do
      {:ok, counts} -> counts
      {:error, why} -> throw({:stop, why})
    end
  end

  defp backed_up! do
    case FactSync.backup() do
      :ready -> :ok
      :busy -> throw({:stop, :busy})
      :failed -> throw({:stop, :no_backup})
    end
  end

  defp push(name, project, identity, ids, outcome) do
    allowed!(name, project.domain)
    %{rows: rows, held: held} = Sync.export(project, ids)

    for rows <- by_bytes(rows, @push_bytes), reduce: held(outcome, held) do
      outcome ->
        answer = ask(name, "push", %{project: identity, rows: rows})
        pause()

        %{outcome | sent: outcome.sent + (answer["new"] || 0) + (answer["changed"] || 0)}
        |> held(answer["refused"] || %{})
    end
  end

  defp held(outcome, more), do: %{outcome | held: FactSync.held(outcome.held, more)}

  @doc "`rows` in parts of at most `most` bytes as JSON. A larger row goes alone."
  @spec by_bytes([map()], pos_integer()) :: [[Jason.Fragment.t()]]
  def by_bytes(rows, most) do
    Enum.chunk_while(
      rows,
      {[], 0},
      fn row, {part, size} ->
        json = Jason.encode!(row)
        row = Jason.Fragment.new(json)
        bytes = byte_size(json)

        if part != [] and size + bytes > most,
          do: {:cont, Enum.reverse(part), {[row], bytes}},
          else: {:cont, {[row | part], size + bytes}}
      end,
      fn
        {[], _size} -> {:cont, []}
        {part, _size} -> {:cont, Enum.reverse(part), []}
      end
    )
  end

  # Over the stream channel, never the short one that carries the owner's approvals.
  defp ask(name, act, body) do
    for %{"domain" => domain} <- body[:projects] || [body.project],
        do: allowed!(name, String.to_existing_atom(domain))

    with {:ok, req} <- Peer.stream(name),
         {:ok, %Req.Response{status: 200, body: text}} <-
           Req.post(req, url: "/peer/v1/operator/facts/" <> act, json: body),
         {:ok, %{} = answer} <- Jason.decode(text) do
      answer
    else
      {:error, :offline} ->
        throw({:stop, "#{name} went offline."})

      {:ok, %Req.Response{status: 409}} ->
        throw({:stop, :busy})

      {:ok, %Req.Response{status: 403}} ->
        throw({:stop, :closed})

      {:ok, %Req.Response{} = response} ->
        throw({:stop, refusal(response, name)})

      {:error, %Jason.DecodeError{}} ->
        throw({:stop, "#{name} sent an answer Ontic could not read."})

      {:error, why} ->
        throw({:stop, "#{name} could not be read: #{Ontic.Reason.connection(why)}."})
    end
  end

  defp refusal(response, name) do
    case Jason.decode(response.body) do
      {:ok, %{"error" => text}} when is_binary(text) -> Answer.named(text, name)
      _none -> Answer.words(response)
    end
  end

  defp allowed!(name, domain) do
    if not FactSync.allowed?(name, domain),
      do: throw({:stop, "#{Instances.name()} no longer shares #{domain} facts with #{name}."})
  end

  defp pause, do: Process.sleep(FactSync.cfg(:pause_ms, @pause_ms))
end
