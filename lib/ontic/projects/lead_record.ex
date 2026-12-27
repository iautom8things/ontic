defmodule Ontic.Projects.LeadRecord do
  @moduledoc """
  Which of the owner's machines leads a project (ontic.agents.lead_record).

  Each machine has its own database, so two of them can each have a lead for one
  project. A private git repository is the referee. host.json names it as
  `lead_records`, and without that key nothing here runs or shows.

  A project is its code repository (`Ontic.Projects.Repository`), so its record is the branch `lead/<repo key>`. A
  commit on it holds lead.json (machine, address, time and a new id for each move) and
  the handovers that came in for that move. A change is one push of a child of the commit
  that was read. Git takes it only if nobody pushed in between, so two machines that
  press the button at the same moment get one lead.

  `sync/0` runs every five minutes with `Ontic.Jobs.SharedSync`. A machine that finds another
  name in the record asks its own lead to stop planning and to write a handover file,
  and pushes that file. The machine that leads gives a new handover to its lead. When the
  repository cannot be reached, the last record that was read counts. Nothing refuses work
  that the owner starts by hand.
  """
  require Logger

  alias Ontic.{Instances, Paths, Projects, Repo, Secrets}
  alias Ontic.Agents.Presence
  alias Ontic.Bw.GitEnv
  alias Ontic.Instances.Config
  alias Ontic.Ops.Cmd
  alias Ontic.Projects.{Lead, Project, Repository}
  alias Ontic.Watches.Deliver

  @topic "lead_records"
  @key ~r{\A[\w-][\w.-]*(/[\w-][\w.-]*)+\z}
  @handover_max 40_000

  @type t :: %{
          sha: String.t(),
          move: String.t(),
          id: String.t(),
          machine: String.t(),
          url: String.t() | nil,
          at: DateTime.t(),
          from: String.t() | nil,
          handovers: %{String.t() => String.t()}
        }

  @doc "The pubsub topic that says a record was read or changed."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc """
  Where the project is led, as last read: `:off` when this machine uses no records or the
  project has no shared repository, `:none` without a record.
  """
  @spec place(Project.t()) :: :off | :none | {:here, t()} | {:elsewhere, t()}
  def place(%Project{} = project) do
    key = url() && Repository.resolve(project).repo_key

    cond do
      not usable?(key) -> :off
      record = records()[key] -> {if(mine?(record), do: :here, else: :elsewhere), record}
      true -> :none
    end
  end

  @doc """
  Which machine leads the project with `repo_key`, as its lead's row says it: `:here`,
  another machine's name, or nil when no record says.
  """
  @spec leader(String.t() | nil) :: :here | String.t() | nil
  def leader(repo_key) do
    case place(%Project{repo_key: repo_key}) do
      {:here, _record} -> :here
      {:elsewhere, record} -> record.machine
      _none -> nil
    end
  end

  @doc "Whether this machine keeps lead records."
  @spec on?() :: boolean()
  def on?, do: url() != nil

  @doc "Whether `key` names a repository every machine can share, not a folder of this one."
  @spec shared?(String.t() | nil) :: boolean()
  def shared?(key), do: is_binary(key) and key =~ @key

  @doc "The machine that leads project `id` since after `set_at`, when that is not this one, else nil."
  @spec paused_by(String.t() | nil, DateTime.t()) :: String.t() | nil
  def paused_by(nil, _set_at), do: nil

  def paused_by(id, set_at) do
    with url when is_binary(url) <- url(),
         %Project{} = project <- Repo.get(Project, id),
         {:elsewhere, record} <- place(project),
         :lt <- DateTime.compare(set_at, record.at) do
      record.machine
    else
      _ -> nil
    end
  end

  @doc "Reads the records from the shared repository."
  @spec refresh() :: :ok | {:error, :offline}
  def refresh, do: if(url(), do: locked(&fetch/0), else: :ok)

  @doc """
  Makes this machine lead `project`. `seen` is the `move` the owner saw, nil for no record, and
  a record that names another move by now answers `{:error, :changed}`. `address` is where the
  owner's browser reaches this machine.
  """
  @spec move(Project.t(), String.t() | nil, String.t() | nil) ::
          :ok | {:error, :changed | :offline | term()}
  def move(%Project{} = project, seen, address) do
    project = Repository.resolve(project)

    if usable?(project.repo_key) do
      with {:ok, _agent} <- Lead.ensure(:owner, project),
           %{} = chat <- Lead.chat(Repo.get!(Project, project.id)) || {:error, :no_lead_thread},
           :ok <- locked(fn -> take(project.repo_key, seen, web_chat(address, chat), 3) end) do
        # A lead that could not be told is told by the next sync.
        locked(fn -> follow(project) end)
        :ok
      end
    else
      {:error, :off}
    end
  end

  @doc """
  Makes `thread`, with the conversation it holds, the lead of its project, on this machine
  (ontic.agents.lead_chat). With lead records this machine leads the project from then on, too.
  The conversation that led here before is told to stop. When the record cannot change, nothing
  does.
  """
  @spec lead_with(Ontic.Threads.Thread.t(), String.t() | nil) ::
          :ok | {:error, :changed | :offline | term()}
  def lead_with(%{id: id, project_id: project_id}, address) when is_binary(project_id) do
    project = Repo.get!(Project, project_id)
    before = Lead.chat(project)

    with {:ok, project} <- Projects.update(:owner, project, %{lead_thread_id: id}) do
      case take_with(project, address) do
        :ok ->
          if before && before.target != {:thread, id}, do: step_aside(before, project)
          Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, :lead})
          :ok

        error ->
          back = before && match?({:thread, _}, before.target) && before.slug
          {:ok, _} = Projects.update(:owner, project, %{lead_thread_id: back || nil})
          error
      end
    end
  end

  # The owner points at the thread that leads, so whatever the record says now is replaced.
  defp take_with(project, address) do
    if usable?(Repository.resolve(project).repo_key) do
      with :ok <- refresh() do
        seen =
          case place(project) do
            {_where, record} -> record.move
            _none -> nil
          end

        move(project, seen, address)
      end
    else
      :ok
    end
  end

  defp step_aside(chat, project) do
    if Deliver.newest(chat.target) do
      text =
        "#{project.name} is led in the thread \"#{Lead.chat(project).name}\" from now on, not in " <>
          "this conversation. Stop planning: start no work on your own, and let running workers " <>
          "finish. Cancel your watches and routines for it."

      tell(chat, Ecto.UUID.generate(), "aside", text)
    end
  end

  @doc "Reads the records and does what they ask of this machine's leads."
  @spec sync() :: :ok
  def sync do
    if url() do
      locked(fn ->
        fetch()

        for key <- Map.keys(records()),
            %Project{} = project <- [Repository.project(key)],
            do: follow(project)
      end)
    end

    :ok
  end

  ## The record

  defp take(_key, _seen, _url, 0), do: {:error, :offline}

  defp take(key, seen, url, tries) do
    with :ok <- fetch() do
      old = records()[key]

      if (old && old.move) == seen do
        move = Ecto.UUID.generate()

        lead = %{
          move: move,
          id: me(),
          machine: Instances.name(),
          url: url,
          at: DateTime.to_iso8601(DateTime.utc_now()),
          from: old && old.machine
        }

        # A handover that came in since the read makes git refuse the push, so read again.
        with {:error, _refused} <- push(key, old, %{"lead.json" => Jason.encode!(lead)}) do
          _ = fetch()

          case records()[key] do
            %{move: ^move} -> :ok
            _other -> take(key, seen, url, tries - 1)
          end
        end
      else
        {:error, :changed}
      end
    end
  end

  # Commits the files as the only content and pushes them on top of what was read.
  defp push(key, old, files) do
    parent = if old, do: ["-p", old.sha], else: []

    with {:ok, tree} <- tree(files),
         {:ok, sha} <- git(["commit-tree", tree, "-m", "Lead of #{key}" | parent]),
         {:ok, _} <- git(["push", "--quiet", url(), "#{sha}:refs/heads/lead/#{key}"]),
         {:ok, _} <- git(["update-ref", shared(key), sha]) do
      load()
    else
      error -> {:error, error}
    end
  end

  defp tree(files) do
    lines =
      Enum.reduce_while(files, {:ok, []}, fn {name, text}, {:ok, lines} ->
        case git(["hash-object", "-w", "--stdin"], text) do
          {:ok, blob} -> {:cont, {:ok, ["100644 blob #{blob}\t#{name}\n" | lines]}}
          error -> {:halt, error}
        end
      end)

    with {:ok, lines} <- lines, do: git(["mktree"], IO.iodata_to_binary(lines))
  end

  defp fetch do
    with :ok <- prepare(),
         {:ok, _} <-
           git(
             ["fetch", "--quiet", "--prune", "--no-tags", url()] ++
               ["+refs/heads/lead/*:refs/shared/*"]
           ) do
      load()
    else
      _error -> {:error, :offline}
    end
  end

  defp prepare do
    if File.dir?(Path.join(dir(), "objects")),
      do: :ok,
      else: with({:ok, _} <- git(["init", "--quiet", "--bare", dir()]), do: :ok)
  end

  defp records do
    case :persistent_term.get({__MODULE__, dir()}, nil) do
      nil ->
        load()
        :persistent_term.get({__MODULE__, dir()}, %{})

      records ->
        records
    end
  end

  defp load do
    old = :persistent_term.get({__MODULE__, dir()}, nil)

    records =
      with true <- File.dir?(dir()),
           {:ok, out} <- git(["for-each-ref", "--format=%(refname)", "refs/shared/"]) do
        for "refs/shared/" <> key = ref <- String.split(out, "\n", trim: true),
            record = read(ref),
            into: %{},
            do: {key, record}
      else
        _ -> %{}
      end

    if records != old do
      :persistent_term.put({__MODULE__, dir()}, records)
      Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), :lead_records)
      # The leads' rows say who leads, here and on every linked machine.
      Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, :lead_records})
    end

    :ok
  end

  # A record this build cannot read counts as none.
  defp read(ref) do
    with {:ok, sha} <- git(["rev-parse", "--verify", "--quiet", ref]),
         {:ok, body} <- git(["show", sha <> ":lead.json"]),
         {:ok, %{"move" => move, "id" => id, "machine" => machine, "at" => at} = json} <-
           Jason.decode(body),
         {:ok, at, _} <- DateTime.from_iso8601(at),
         {:ok, names} <- git(["ls-tree", "--name-only", sha]) do
      handovers =
        for name <- String.split(names, "\n", trim: true),
            Path.extname(name) == ".md",
            {:ok, text} <- [git(["show", sha <> ":" <> name])],
            into: %{},
            do: {Path.rootname(name), text}

      %{
        sha: sha,
        move: move,
        id: id,
        machine: machine,
        url: web(json["url"]),
        at: at,
        from: json["from"],
        handovers: handovers
      }
    else
      _ -> nil
    end
  end

  ## What a record asks of this machine's lead

  # refs/told/<key> is the last record this machine acted on.
  defp follow(project) do
    record = records()[project.repo_key]
    told = read(told(project.repo_key))
    lead = Lead.chat(project)

    cond do
      record == nil or lead == nil -> :ok
      mine?(record) -> lead_here(project, lead, record, told)
      true -> lead_elsewhere(project, lead, record, told)
    end
  end

  defp lead_here(project, lead, record, told) do
    new? = told == nil or told.move != record.move
    seen = if new?, do: [], else: Map.keys(told.handovers)

    texts =
      if(new?, do: [{"start", started(project, record)}], else: []) ++
        for {machine, text} <- Map.drop(record.handovers, seen),
            do: {machine, "The handover for #{project.name} from #{machine}:\n\n#{text}"}

    if Enum.all?(texts, fn {what, text} -> tell(lead, record, what, text) end),
      do: mark(project, record)
  end

  defp lead_elsewhere(project, lead, record, told) do
    # A lead that never had a chat has nothing to stop or hand over.
    stop? =
      (told == nil or mine?(told)) and
        (told != nil or Deliver.newest(lead.target) != nil)

    if not stop? or tell(lead, record, "stop", stopped(project, record)),
      do: mark(project, record)

    hand_over(project, lead, record)
  end

  defp hand_over(project, lead, record) do
    file = handover_file(project, record)
    name = String.replace(Instances.name(), ~r/[^\w.-]/, "-")

    with false <- Map.has_key?(record.handovers, name),
         {:ok, text} <- File.read(file),
         text = String.slice(text, 0, @handover_max),
         true <- String.trim(text) != "",
         :clean <- Secrets.screen(text) do
      files = Map.new(record.handovers, fn {machine, old} -> {machine <> ".md", old} end)
      {:ok, lead_json} = git(["show", record.sha <> ":lead.json"])

      # A refused push is tried again by the next sync.
      push(
        project.repo_key,
        record,
        Map.merge(files, %{"lead.json" => lead_json, (name <> ".md") => text})
      )
    else
      {:found, _findings} ->
        File.rename(file, file <> ".refused")

        tell(
          lead,
          record,
          "secret",
          "Ontic did not send your handover, because it looks like it holds a secret. " <>
            "It is now #{file}.refused. Write it again to #{file} without the secret."
        )

      _nothing_to_send ->
        :ok
    end
  end

  defp started(project, record) do
    before =
      if record.from && record.from != record.machine,
        do:
          "#{record.from} led it before. Its handover is missing so far. It comes to this chat " <>
            "when #{record.from} is online, so do not wait for it.",
        else: "If another machine led it too, its handover comes to this chat later."

    "You lead #{project.name} on #{record.machine} from now on, in this conversation, and no " <>
      "other machine does. " <>
      before <>
      " Start from the ticket board, and check what is in progress there before you start work."
  end

  defp stopped(project, record) do
    "#{project.name} is led on #{record.machine} from now on. Stop planning: start no work on " <>
      "your own, and let running workers finish. Your watches and routines from before are " <>
      "paused. Write a handover of at most one page to #{handover_file(project, record)}: " <>
      "what is in progress and where, what waits on the owner, what comes next, and what is not " <>
      "on the board. No secrets. Ontic sends it to the new lead. When the owner asks for work " <>
      "here, do it, and say that the lead on #{record.machine} does not know about it."
  end

  defp tell(lead, %{move: move}, what, text), do: tell(lead, move, what, text)

  defp tell(lead, move, what, text) do
    id = "lead-#{move}-#{what}"

    case Deliver.to_target(lead.target, text, %{via: "lead.move"}, id) do
      :ok ->
        true

      {:error, reason} ->
        Logger.warning("#{lead.slug} was not told about its lead record: #{inspect(reason)}")
        false
    end
  end

  defp mark(project, record), do: git(["update-ref", told(project.repo_key), record.sha])

  defp handover_file(project, record),
    do:
      Path.join(
        Paths.shared_dir(Project.folder(project)),
        "handover-#{String.slice(record.move, 0, 8)}.md"
      )

  ## Small things

  defp url, do: Config.host().lead_records()
  defp usable?(key), do: shared?(key) and url() != nil
  defp me, do: Instances.local!().id
  defp mine?(record), do: record.id == me()
  defp dir, do: Path.join(Paths.state_dir(), "lead-records.git")
  defp shared(key), do: "refs/shared/" <> key
  defp told(key), do: "refs/told/" <> key

  defp web_chat(nil, _chat), do: nil
  defp web_chat(address, chat), do: address <> "/chat/" <> chat.slug

  defp web("http" <> _ = url), do: if(url =~ ~r{\Ahttps?://}, do: url)
  defp web(_url), do: nil

  defp locked(fun), do: :global.trans({{__MODULE__, dir()}, self()}, fun, [node()])

  defp git([command | _] = args, input \\ nil) do
    seconds = if command in ["fetch", "push"], do: 20, else: 5
    args = if command == "init", do: args, else: ["--git-dir", dir() | args]

    opts =
      [
        timeout: to_timeout(second: seconds),
        separate_stderr?: true,
        env: GitEnv.for_exec() ++ identity()
      ] ++
        if(input, do: [input: input], else: [])

    case Cmd.run_group(System.find_executable("git") || "git", args, opts) do
      {:ok, {{out, _}, 0}} -> {:ok, String.trim_trailing(out, "\n")}
      {:ok, {{_, _}, code}} -> {:error, code}
      {:error, reason} -> {:error, reason}
    end
  end

  defp identity do
    for role <- ["AUTHOR", "COMMITTER"],
        {key, value} <- [{"NAME", "Ontic"}, {"EMAIL", "ontic@localhost"}],
        do: {"GIT_#{role}_#{key}", value}
  end
end
