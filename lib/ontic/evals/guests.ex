defmodule Ontic.Evals.Guests do
  @moduledoc """
  The trials that linked machines run here (ontic.evals.runs_elsewhere), the side that runs them.
  `Ontic.Evals.Elsewhere` is the side that asks.

  A start names its trial. The row is written before anything runs, so the same start again
  answers what became of it. The task never comes over the link, since its checks can be shell
  commands: this machine takes it from a copy of its own, by its digest. The text that is tried,
  the context and the grants do come, and what Ontic would send here has to have the digest that
  the other machine planned.

  Every call says which machine asks and under the key of which domain. It reaches the rows of
  that machine and that domain alone.

  A result is screened for secrets before it is offered (`Ontic.Evals.Carried`). It goes once the
  other machine says that it has it, else after 14 days or when the link is removed.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Domains, Instances, Logins, Ops, Paths, Repo, Runtime}
  alias Ontic.Evals.{Carried, Experiments, Folder, FolderPath, Guest, Room, Sides}
  alias Ontic.Evals.{Suite, TaskFile, Trial, TrialRun}
  alias Ontic.Jobs.EvalGuest
  alias Ontic.Workers.Admission

  @keep_days 14
  @most_minutes 60

  @typedoc "The machine that asks and the domain of its key."
  @type from :: {String.t(), Domains.domain()}

  ## What a linked machine asks

  @doc """
  Takes the trial that `params` describe, or says why not. The answer's `admission` is accepted,
  existing, busy or ineligible, as for a worker (`Ontic.Workers.Admission`).
  """
  @spec start(from(), map()) :: {:ok, map()} | {:error, String.t()}
  def start(from, params) do
    with {:ok, start} <- cast(params) do
      case Repo.get(Guest, start.id) do
        nil -> admit(from, start)
        guest -> existing(from, guest)
      end
    end
  end

  @doc """
  Whether this machine would take the runs that `params` describe although nobody named it, for
  `Ontic.Evals.Auto` over there. The answer reads as for `start/2`, and nothing starts. As for a
  worker, the owner turns such work on here for each link (`Ontic.Workers.Admission`).
  """
  @spec room(from(), map()) :: {:ok, map()} | {:error, String.t()}
  def room({peer, domain}, params) do
    with {:ok, start} <- cast(params) do
      with :ok <- Admission.allowed({:owner, "peer:" <> peer}, "spread"),
           {:ok, _path, _profile} <- fits(start, domain) do
        busy =
          if(busy?(), do: no_place()) || Admission.busy([place: "spread"], false)

        {:ok, if(busy, do: %{admission: "busy", message: busy}, else: %{admission: "accepted"})}
      else
        {:error, why} -> {:ok, %{admission: "ineligible", message: why}}
      end
    end
  end

  defp fits(start, domain) do
    with :ok <- walled(start.harness),
         {:ok, path} <- copy(start.task),
         {:ok, profile} <- login(start, domain),
         :ok <- alike(start, profile),
         do: {:ok, path, profile}
  end

  defp existing({peer, domain}, %Guest{peer: peer, domain: domain, state: state}),
    do: {:ok, %{admission: "existing", state: state}}

  defp existing(_from, _another), do: {:error, "This run is not known here."}

  defp admit({peer, domain} = from, start) do
    with {:ok, path, profile} <- fits(start, domain) do
      locked(fn ->
        case Repo.get(Guest, start.id) do
          nil -> take(peer, domain, start, path, profile)
          guest -> existing(from, guest)
        end
      end)
    else
      {:error, why} -> {:ok, %{admission: "ineligible", message: why}}
    end
  end

  defp take(peer, domain, start, path, profile) do
    if busy?() do
      {:ok, %{admission: "busy", message: no_place()}}
    else
      folder = folder(start.id)
      File.mkdir_p!(folder)
      File.cp!(path, Path.join(folder, "task.md"))
      kept = Map.put(start, :profile, profile)
      File.write!(Path.join(folder, "start.json"), Jason.encode!(kept))

      Repo.insert!(%Guest{
        id: start.id,
        peer: peer,
        domain: domain,
        experiment_id: start.experiment_id
      })

      Oban.insert!(EvalGuest.new(%{"id" => start.id}))
      {:ok, %{admission: "accepted", state: :accepted}}
    end
  end

  defp no_place, do: "#{Instances.name()} has no free place for a run."

  defp busy?, do: Ops.Quiet.draining?() or free_places() <= 0

  @doc "How many more runs start here at once. Those of this machine and of the others share the places."
  @spec free_places() :: integer()
  def free_places do
    name = Instances.name()
    guests = Repo.aggregate(from(g in Guest, where: g.state in [:accepted, :running]), :count)

    own =
      Repo.aggregate(from(t in Trial, where: t.status == :running and t.machine == ^name), :count)

    Experiments.at_once() - guests - own
  end

  defp cast(params) do
    with {:ok, id} <- Ontic.UUID.cast_text(params["id"]),
         {:ok, experiment_id} <- Ontic.UUID.cast_text(params["experiment_id"]),
         harness when harness != nil <- harness(params["harness"]),
         %{"task" => "" <> _ = task, "digest" => "" <> _ = digest} <- params,
         %{"text" => text, "context" => context} when is_binary(text) and is_binary(context) <-
           params,
         %{"tools" => tools, "autonomy" => %{} = autonomy} when is_list(tools) <- params,
         true <- Enum.all?(tools, &is_binary/1),
         minutes when is_integer(minutes) and minutes > 0 <- params["minutes"] do
      {:ok,
       %{
         id: id,
         experiment_id: experiment_id,
         harness: harness,
         task: task,
         digest: digest,
         text: text,
         context: context,
         tools: tools,
         autonomy: autonomy,
         minutes: min(minutes, @most_minutes),
         model: word(params["model"]),
         effort: word(params["effort"]),
         profile: word(params["profile"]),
         account: word(params["account"])
       }}
    else
      _missing -> {:error, "Ontic could not read this run."}
    end
  end

  @harnesses ~w(claude codex antigravity grok)a

  defp harness(name), do: Enum.find(@harnesses, &(to_string(&1) == name))
  defp word("" <> _ = word), do: word
  defp word(_none), do: nil

  # A program that cannot start without its tools needs the wall of a clean room.
  defp walled(:claude), do: :ok
  defp walled(_harness), do: {:error, "A clean room does not run for another machine yet."}

  defp copy(digest) do
    added = Repo.all(from f in Folder, select: f.path)
    suites = Repo.all(from s in Suite, distinct: true, select: s.folder)

    path =
      [FolderPath.example() | added ++ suites]
      |> Enum.uniq()
      |> Stream.flat_map(&Path.wildcard(Path.join(&1, "*.md")))
      |> Enum.find(&match?({:ok, ^digest}, digest(&1)))

    with "" <> _ <- path,
         {:ok, %{needs: needs}} <- TaskFile.read(path),
         false <- "fence" in needs do
      {:ok, path}
    else
      true -> {:error, "A clean room does not run for another machine yet."}
      _none -> {:error, "#{Instances.name()} has no copy of this task. Add its folder there."}
    end
  end

  defp digest(path), do: with({:ok, text} <- File.read(path), do: {:ok, Room.digest(text)})

  # The login of the same account, else the one of that name. Neither may be of the other domain.
  defp login(%{harness: harness} = start, domain) do
    named = start.profile && {harness, start.profile}

    login =
      Enum.find([Logins.of_account(start.account, harness), named], fn login ->
        login != nil and Domains.domain_of(login) == domain
      end)

    with {_harness, profile} <- login,
         :ok <- Admission.login(%{harness: harness, profile: profile}, "named") do
      {:ok, profile}
    else
      nil ->
        {:error, "#{Instances.name()} has no #{Ontic.Harness.label(harness)} login for this run."}

      error ->
        error
    end
  end

  defp alike(start, profile) do
    if start |> version(profile) |> Sides.sent(nil, start.context) |> Sides.digest() ==
         start.digest,
       do: :ok,
       else:
         {:error,
          "#{Instances.name()} would send something else. Both machines need the same Ontic."}
  end

  # The plain agent stands in for the one that is tried, which is never saved here.
  defp version(start, profile) do
    %{
      Agents.current_version(plain())
      | harness: start.harness,
        profile: profile,
        model: start.model,
        instructions: start.text,
        tools: start.tools,
        autonomy: start.autonomy,
        builtin_tools: false
    }
  end

  defp plain, do: Agents.get(Ontic.Threads.plain_slug())

  @doc "What became of the trial `id`, with its result once it ended."
  @spec status(from(), String.t()) :: map()
  def status(from, id) do
    case own(from, id) do
      nil ->
        %{state: "unknown"}

      %Guest{state: :ended} = guest ->
        %{state: :ended, result: guest.result, carried: carried(guest.id)}

      guest ->
        %{state: guest.state}
    end
  end

  defp carried(id) do
    with {:ok, text} <- File.read(Path.join(folder(id), "carried.json")),
         {:ok, %{} = carried} <- Jason.decode(text) do
      carried
    else
      _none -> nil
    end
  end

  @doc "The other machine has the result of `id`, so it goes."
  @spec taken(from(), String.t()) :: :ok
  def taken(from, id) do
    with %Guest{state: :ended} = guest <- own(from, id) do
      guest |> Ecto.Changeset.change(state: :taken, result: nil) |> Repo.update!()
      File.rm_rf!(folder(id))
    end

    :ok
  end

  @doc "Stops the trials `ids` of an experiment. One that was not asked for yet never runs."
  @spec stop(from(), String.t(), [String.t()]) :: :ok
  def stop({peer, domain} = from, experiment_id, ids) do
    running =
      locked(fn ->
        for id <- ids, {:ok, id} <- [Ontic.UUID.cast_text(id)] do
          case Repo.get(Guest, id) do
            nil ->
              Repo.insert!(%Guest{
                id: id,
                peer: peer,
                domain: domain,
                experiment_id: experiment_id,
                state: :stopped
              })

              nil

            %Guest{state: :accepted} = guest ->
              if own(from, id), do: stopped!(guest)

            %Guest{state: :running, session_id: session} ->
              if own(from, id), do: session

            _over ->
              nil
          end
        end
      end)

    for "" <> _ = session <- running, do: Runtime.end_session(session, :ended_by_owner)
    :ok
  end

  defp stopped!(guest) do
    guest |> Ecto.Changeset.change(state: :stopped) |> Repo.update!()
    File.rm_rf!(folder(guest.id))
    nil
  end

  defp own({peer, domain}, id) do
    with {:ok, id} <- Ontic.UUID.cast_text(id),
         do: Repo.get_by(Guest, id: id, peer: peer, domain: domain),
         else: (_none -> nil)
  end

  ## The run

  @doc "The trials that run here now for other machines."
  @spec running() :: [Ecto.UUID.t()]
  def running, do: Repo.all(from g in Guest, where: g.state == :running, select: g.id)

  @doc "Runs the trial `id`, or puts it off while Ontic updates."
  @spec perform(String.t()) :: :ok | {:snooze, pos_integer()}
  def perform(id) do
    case :global.register_name({__MODULE__, id}, self()) do
      :yes ->
        try do
          Guest |> Repo.get(id) |> run()
        after
          :global.unregister_name({__MODULE__, id})
        end

      # An earlier attempt still runs it.
      :no ->
        :ok
    end
  end

  defp run(%Guest{state: :accepted} = guest) do
    folder = folder(guest.id)
    start = folder |> Path.join("start.json") |> File.read!() |> Jason.decode!()
    {:ok, task} = TaskFile.read(Path.join(folder, "task.md"))

    plan = %{
      id: guest.id,
      task: task,
      agent: plain(),
      walled?: false,
      minutes: start["minutes"],
      kept: Path.join(folder, "kept"),
      opts: [
        kind: :eval,
        project: nil,
        harness: harness(start["harness"]),
        profile: start["profile"],
        model: start["model"],
        effort: start["effort"],
        instructions: start["text"],
        context: start["context"],
        tools: start["tools"],
        autonomy: start["autonomy"],
        stand_ins: task.stand_ins
      ]
    }

    case TrialRun.run(plan, &begin(guest, &1)) do
      {:over, result} -> over(Repo.reload(guest), result)
      :gone -> :ok
      snooze -> snooze
    end
  end

  # A restart cut it off, and a trial is never resumed.
  defp run(%Guest{state: :running} = guest),
    do: over(guest, TrialRun.nothing(:host_restarted, guest.session_id))

  defp run(_over_or_gone), do: :ok

  defp begin(guest, session_id) do
    accepted = from g in Guest, where: g.id == ^guest.id and g.state == :accepted

    case Repo.update_all(accepted,
           set: [state: :running, session_id: session_id, updated_at: DateTime.utc_now()]
         ) do
      {1, _} -> :ok
      {0, _} -> :gone
    end
  end

  # The link was removed while it ran.
  defp over(nil, _result), do: :ok

  defp over(guest, result) do
    folder = folder(guest.id)
    kept = Path.join(folder, "kept")
    carried = kept |> Carried.pack() |> Map.put("unanswered", unanswered(guest.session_id))
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "carried.json"), Jason.encode!(carried))
    for name <- ["kept", "start.json", "task.md"], do: File.rm_rf!(Path.join(folder, name))

    # Only marks: the names of the checks can be commands, and the other machine has them.
    marks =
      result.ran
      |> Map.merge(Map.take(result, [:reason, :reset_at, :held, :came_up]))
      |> Map.put(:duration_ms, DateTime.diff(DateTime.utc_now(), guest.updated_at, :millisecond))

    guest |> Ecto.Changeset.change(state: :ended, result: stringified(marks)) |> Repo.update!()
    :ok
  end

  defp stringified(marks), do: marks |> Jason.encode!() |> Jason.decode!()

  defp unanswered(nil), do: []
  defp unanswered(id), do: Ontic.Evals.StandIns.unanswered([id])

  ## The end of what is kept

  @doc """
  At `now`, forgets what is older than 14 days, a run that nobody ends, and everything of a machine that is no longer
  linked, whose trials end. A peers.json that cannot be read forgets nothing.
  """
  @spec sweep(DateTime.t()) :: :ok
  def sweep(now \\ DateTime.utc_now()) do
    old = DateTime.add(now, -@keep_days, :day)
    # A run takes an hour at most, so one this old has nobody who runs it and only holds a place.
    lost = DateTime.add(now, -1, :day)

    forget(
      Repo.all(
        from g in Guest,
          where:
            g.updated_at < ^old or (g.state in [:accepted, :running] and g.updated_at < ^lost)
      )
    )

    with true <- Repo.exists?(Guest),
         {:ok, %{peers: peers, refused: []}} <- Instances.read_peers() do
      names = Enum.map(peers, & &1.name)
      forget(Repo.all(from g in Guest, where: g.peer not in ^names))
    end

    :ok
  end

  defp forget(guests) do
    for guest <- guests do
      Repo.delete_all(from g in Guest, where: g.id == ^guest.id)

      if guest.state == :running and guest.session_id,
        do: Runtime.end_session(guest.session_id, :ended_by_owner)

      File.rm_rf!(folder(guest.id))
    end
  end

  defp folder(id), do: Path.join([Paths.state_dir(), "evals", "guests", id])

  defp locked(fun) do
    :global.trans({__MODULE__, self()}, fn ->
      {:ok, result} = Repo.transaction(fun)
      result
    end)
  end
end
