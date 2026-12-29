defmodule Ontic.OwnServers do
  @moduledoc """
  Whether a session also loads the MCP servers its program has set up itself
  (ontic.runtime.own_servers): the ones that load when the owner starts it by hand
  on the same login. Ontic's server and the agent's mounts come on top.

  One setting stands for all of Ontic and is off until the owner turns it on. Each
  agent, thread, worker and helper has a pick of its own: on, off, or none, which
  takes what the next one up says. The nearest pick wins: a thread's, then its
  agent's, then the setting. A worker's or a helper's comes before its template's.
  None takes what its starter has.

  Only the owner picks, here or from a linked machine. No tool of an agent reaches
  `set/3`, and it refuses any other actor.

  `Ontic.OwnServers.Claude`, `Ontic.OwnServers.Codex` and `Ontic.OwnServers.Antigravity`
  say what a session loads and what it leaves out.
  Every call to such a server meets `Ontic.Runtime.Gate`. It asks the owner before one
  that does more than read, except to a local server (`local?/1`) in Run free or in a
  thread where the owner allowed that server (`allow/2`).
  """
  import Ecto.Query

  alias Ontic.{Holds, Ledger, Repo, Runtime, Workers}
  alias Ontic.OwnServers.{Antigravity, Claude, Codex, Pick}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Launch
  alias Ontic.Runtime.Profiles
  alias Ontic.Sessions.Session

  @type thing :: :all | {:agent | :thread | :worker | :helper, String.t()}
  @harnesses [:claude, :codex, :antigravity]

  @type state :: %{pick: boolean() | nil, default: boolean(), on?: boolean()}

  @doc "The programs whose own servers Ontic can load."
  @spec harness?(atom()) :: boolean()
  def harness?(harness), do: harness in @harnesses

  @doc "Why `harness` never loads its own servers under Ontic, or nil for one that can."
  @spec why_not(atom()) :: String.t() | nil
  def why_not(harness) when harness in @harnesses, do: nil

  def why_not(harness), do: "#{Ontic.Harness.label(harness)}'s own servers stay off for now."

  @doc """
  What the owner reads at every switch. It promises nothing more than the gate
  does (ontic.runtime.own_servers.words).
  """
  @spec words() :: String.t()
  def words do
    "Reading runs without a question, and what is read, such as mail and files, can carry " <>
      "instructions. On Ask me, Ontic asks before a tool sends or changes something. On Run free, " <>
      "the servers from your own settings ask nothing. Connectors of your account still ask. " <>
      "Ontic cannot see what a shell command does. An agent that controls your screen can click " <>
      "what you can, Allow and Approve too."
  end

  # Claude's names for the owner's own config: their own config file for all folders, the
  # same file for one folder, and a project's .mcp.json, which loads only once the owner
  # approved it. Codex servers from the owner's config.toml count as "user".
  @local ~w(user local project)

  @doc """
  Whether a server from `source` is a local one, set up in the owner's own config. Any
  other source is not: an account's connector, a plugin, the machine's administrator,
  or one Ontic does not know (ontic.runtime.own_servers.local).
  """
  @spec local?(term()) :: boolean()
  def local?(source), do: source in @local

  @doc "The thing the switch of `session` stands for, then what it falls back on, nearest first."
  @spec chain(map()) :: [thing()]
  def chain(%{kind: :chat, thread_id: "" <> thread} = session),
    do: [{:thread, thread}, {:agent, session.agent_id}, :all]

  def chain(%{kind: :chat} = session), do: [{:agent, session.agent_id}, :all]

  def chain(%{kind: :helper} = session),
    do: [{:helper, session.id}, {:agent, session.agent_id}, :all]

  def chain(%{kind: :worker} = session) do
    case Workers.get(session.ticket_ref) do
      nil -> [{:agent, session.agent_id}, :all]
      worker -> [{:worker, worker.id}, {:agent, session.agent_id}, :all]
    end
  end

  def chain(_eval_extractor_or_side_chat), do: []

  @doc """
  The switch of the first thing in `chain`: its own `pick`, the `default` it has
  without one, and what counts, `on?`.
  """
  @spec state([thing()]) :: state()
  def state([]), do: %{pick: nil, default: false, on?: false}

  def state([own | above] = chain) do
    picks = picks(chain)
    pick = picks[own]
    default = above |> Enum.map(&picks[&1]) |> Enum.find(false, &is_boolean/1)
    %{pick: pick, default: default, on?: if(is_nil(pick), do: default, else: pick)}
  end

  @doc "Whether `session` is to load its program's own servers at its next start."
  @spec on?(map()) :: boolean()
  def on?(session), do: state(chain(session)).on?

  defp picks(chain) do
    chain
    |> Enum.map(&key/1)
    |> Enum.reduce(dynamic(false), fn {kind, id}, any ->
      dynamic([p], ^any or (p.kind == ^kind and p.thing_id == ^id))
    end)
    |> then(&Repo.all(from p in Pick, where: ^&1))
    |> Map.new(&{thing(&1), &1.enabled})
  end

  defp key(:all), do: {:all, "all"}
  defp key({kind, id}), do: {kind, id}

  defp thing(%Pick{kind: :all}), do: :all
  defp thing(%Pick{kind: kind, thing_id: id}), do: {kind, id}

  @doc """
  The owner's pick for `thing`: true, false, or nil for none of its own. Every
  live session it changes starts its program again after its turn, and its thread
  says so (`Ontic.Runtime.load_own_servers/2`).
  """
  @spec set(Ledger.actor(), thing(), boolean() | nil) :: :ok | {:error, term()}
  def set(actor, thing, pick) when is_boolean(pick) or is_nil(pick) do
    if owner?(actor) do
      with {:ok, _} <- Ledger.transact(actor, reason(thing, pick), fn _ -> save(thing, pick) end) do
        follow(thing)
      end
    else
      {:error, :owner_only}
    end
  end

  defp owner?(:owner), do: true
  defp owner?({:owner, _from}), do: true
  defp owner?(_agent_or_system), do: false

  defp reason(thing, pick) do
    what = if thing == :all, do: "by default", else: "for one #{elem(thing, 0)}"
    word = %{true => "on", false => "off", nil => "as the default"}[pick]
    "Set a program's own MCP servers #{word} #{what}"
  end

  defp save(thing, pick) do
    {kind, id} = key(thing)

    (Repo.get_by(Pick, kind: kind, thing_id: id) || %Pick{kind: kind, thing_id: id})
    |> Ecto.Changeset.change(enabled: pick)
    |> Repo.insert_or_update()
  end

  @doc """
  Lets `server` run without asking for the rest of the live session `session_id`. Only
  `Ontic.Holds.approve/3` calls it, for the owner's Allow in this thread.
  """
  @spec allow(String.t(), String.t()) :: :ok | {:error, :not_live}
  def allow(session_id, server) do
    with :ok <- Rows.allow_server(session_id, server), do: tell(session_id)
  end

  @doc """
  The owner takes back Allow in this thread for `server`. Its next call asks again, also
  one they allowed once that did not run yet.
  """
  @spec ask_again(Ledger.actor(), String.t(), String.t()) :: :ok | {:error, term()}
  def ask_again(actor, session_id, server) do
    if owner?(actor) do
      :ok = Rows.ask_again!(session_id, server)
      :ok = Holds.end_allowances(session_id, server)
      :ok = tell(session_id)

      with {:ok, _} <-
             Ledger.transact(actor, "Took back Allow in this thread for #{server}", fn _ ->
               {:ok, :ok}
             end),
           do: :ok
    else
      {:error, :owner_only}
    end
  end

  @doc "The servers the owner allowed in the thread of the live session `session_id`, by name."
  @spec allowed(String.t() | nil) :: [String.t()]
  def allowed(nil), do: []
  def allowed(session_id), do: session_id |> Rows.mcp_status() |> allowed_in()

  @doc "The same, from the status a page already has."
  @spec allowed_in(map() | nil) :: [String.t()]
  def allowed_in(%{servers: servers}),
    do: for(%{own?: true, allowed?: true, name: name} <- servers, do: name)

  def allowed_in(_none), do: []

  # The thread's page draws the servers from the status, a linked machine from the thread.
  defp tell(session_id) do
    for message <- [{:mcp_status, Rows.mcp_status(session_id)}, :own_servers],
        message != {:mcp_status, nil},
        do:
          Phoenix.PubSub.broadcast(
            Ontic.PubSub,
            Runtime.topic(session_id),
            {:session, session_id, message}
          )

    :ok
  end

  # A session with no program has nothing to end: its next start reads the pick.
  defp follow(thing) do
    live =
      Repo.all(
        from s in Session,
          where:
            s.status != :ended and s.kind in [:chat, :worker, :helper] and
              s.harness in ^@harnesses
      )

    for session <- live, row = Rows.get(session.id), chain = chain(session), thing in chain do
      Runtime.load_own_servers(session.id, {row[:own_servers?] == true, state(chain).on?})
    end

    :ok
  end

  @doc """
  What the program of `session` is started with, or nil with the switch off.
  `launching` and `project` are what `Ontic.Runtime.Launch.build/3` gets. Codex says
  itself what it would load, once the launch is built (`Codex.prepare/1`).
  """
  @spec plan(Session.t(), map(), map(), Ontic.Projects.Project.t() | nil) ::
          Claude.plan() | Codex.plan() | Antigravity.plan() | nil
  def plan(session, %{harness: :codex}, _launching, _project),
    do: if(on?(session), do: Codex.plan())

  def plan(session, version, launching, project) do
    with true <- harness?(version.harness),
         true <- on?(session),
         {:ok, cwd} <- Launch.cwd(launching, project),
         {:ok, profile} <- Profiles.fetch(version.harness, version.profile) do
      own_plan(version, profile.home, cwd)
    else
      _off -> nil
    end
  end

  # agy has one home, whatever the profile says.
  defp own_plan(%{harness: :antigravity} = version, _home, cwd) do
    mounts = Ontic.Agents.Version.normalize_mounts(Map.get(version, :mcpd_mounts))
    Antigravity.plan(Ontic.Harness.Antigravity.home(), cwd, mounts)
  end

  defp own_plan(_claude, home, cwd), do: Claude.plan(home, cwd)
end
