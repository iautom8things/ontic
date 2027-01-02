defmodule OnticWeb.TerminalList do
  @moduledoc """
  The terminals of every conversation, here and on the linked machines, as /terminals and Cmd K
  list them (ontic.terminals.page_all).

  `here/1` reads this machine and asks the backend of each open terminal how it stands.
  `OnticWeb.Peer.TerminalsController` answers another machine with `answer/1`, and `there/1` asks
  from the other side. A row is the same map from both.
  """
  import Ecto.Query, only: [from: 2, subquery: 1]

  alias Ontic.{Holds, Repo, Terminals, Threads}
  alias Ontic.Agents.Agent
  alias Ontic.Fleet.{Protocol, Remote, Shown}
  alias Ontic.Projects.Project
  alias Ontic.Terminals.{Hub, Policy, Terminal}
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker
  alias OnticWeb.{DomainFocus, LinkedAsk}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive

  @path "/peer/v1/operator/terminals"
  @what "terminals"
  # A backend that hangs costs its row the state and not the page its list.
  @facts_ms 3_000
  # The page asks again every 5 seconds, so an answer has to come before that.
  @wait_ms 4_000

  @typedoc """
  How a terminal stands, the first of these that holds: it ended, a password is asked, a command
  waits for the owner, its shell is idle, an agent types there, a program runs. `:silent` is one
  whose backend does not say.
  """
  @type state :: :ended | :password | :command | :idle | :agent | :running | :silent

  @type row :: %{
          id: Ecto.UUID.t(),
          instance: String.t() | nil,
          slug: String.t(),
          title: String.t(),
          who: String.t(),
          domain: :work | :personal,
          access: :private | :read | :type,
          app: String.t(),
          native?: boolean(),
          folder: String.t() | nil,
          program: String.t() | nil,
          state: state(),
          code: integer() | nil,
          ended_at: DateTime.t() | nil
        }

  @states ~w(ended password command idle agent running silent)a

  @groups [
    {"Needs you", [:password, :command]},
    {"Running", [:running, :agent]},
    {"Idle", [:idle]},
    {"Not answering", [:silent]}
  ]

  @doc "The sections of the open terminals with the states in each, in order."
  @spec groups() :: [{String.t(), [state()]}]
  def groups, do: @groups

  @doc "Whether the terminal waits for the owner."
  @spec waits?(row()) :: boolean()
  def waits?(%{state: state}), do: state in [:password, :command]

  @doc "How many of `rows` are open, and how many of those wait for the owner."
  @spec counts([row()]) :: {non_neg_integer(), non_neg_integer()}
  def counts(rows),
    do: {Enum.count(rows, &(&1.state != :ended)), Enum.count(rows, &waits?/1)}

  @doc "What tells the row from any other, as a part of an id. A machine's name can hold a dot."
  @spec key(row()) :: String.t()
  def key(%{instance: instance, id: id}),
    do: String.replace(instance || "here", ~r/[^\w-]/, "_") <> "-" <> id

  @doc "The lamp of a row: its kind and its words, as the workbench says them."
  @spec lamp(row()) :: {String.t(), String.t()}
  def lamp(%{state: :ended, code: code}) when code in [0, nil],
    do: {"quiet", if(code, do: "Ended · Exit 0", else: "Ended")}

  def lamp(%{state: :ended, code: code}), do: {"stuck", "Ended · Exit #{code}"}
  def lamp(%{state: :password}), do: {"turn", "Needs password"}
  def lamp(%{state: :command}), do: {"turn", "Command waits"}
  def lamp(%{state: :idle}), do: {"quiet", "Idle"}
  def lamp(%{state: :agent}), do: {"live", "Agent typing"}
  def lamp(%{state: :running}), do: {"live", "Running"}
  def lamp(%{state: :silent}), do: {"quiet", "No answer"}

  @doc "What a search of the terminals looks in."
  @spec words(row()) :: String.t()
  def words(row) do
    [row.title, row.folder, row.program, row.who, row.instance || Ontic.Instances.name()]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  @doc "The page of the terminal's conversation with that terminal open. One that left its list has none."
  @spec path(row()) :: String.t()
  def path(%{state: :ended, code: code} = row) when code in [0, nil], do: chat(row)
  def path(row), do: chat(row) <> "?" <> URI.encode_query(terminal: row.id)

  @doc "The window of its own of a terminal."
  @spec window(row()) :: String.t()
  def window(row), do: chat(row) <> "/terminal/" <> row.id

  defp chat(%{instance: nil, slug: slug}), do: "/chat/" <> URI.encode(slug)
  defp chat(%{instance: instance, slug: slug}), do: Remote.thread_path(instance, slug)

  @doc "Whether the shell of the terminal stands idle now, asked anew, so ending it ends no work."
  @spec idle?(row()) :: boolean()
  def idle?(%{instance: nil, id: id}) do
    with %Terminal{} = terminal <- Terminals.get(id),
         {:ok, facts} <- Terminals.facts(terminal) do
      state(terminal, facts, Holds.asking_terminals()) == :idle
    else
      _ended -> true
    end
  end

  def idle?(%{instance: instance, id: id}) do
    case there(instance) do
      {:ok, rows} -> Enum.all?(rows, &(&1.id != id or &1.state in [:idle, :ended]))
      {:error, _why} -> false
    end
  end

  @doc "Ends the terminal, or takes one that ended out of the list."
  @spec close(row()) :: :ok | {:error, term()}
  def close(%{instance: nil, id: id}) do
    case Repo.get(Terminal, id) do
      nil -> :ok
      %{closed_at: nil} = terminal -> Terminals.close(terminal)
      ended -> Terminals.forget(ended)
    end
  end

  def close(%{instance: instance, slug: slug, id: id}) do
    with {:error, :no_such_terminal} <- Terminals.Linked.close(instance, slug, id), do: :ok
  end

  @doc "Shows the terminal in the app of its backend."
  @spec open_native(row()) :: :ok | {:error, term()}
  def open_native(%{instance: nil, id: id}) do
    case Terminals.get(id) do
      nil -> {:error, :gone}
      terminal -> Terminals.open_native(terminal)
    end
  end

  def open_native(%{instance: instance, slug: slug, id: id}),
    do: Terminals.Linked.open_native(instance, slug, id)

  ## This machine

  @doc "The terminals here that show under `focus`."
  @spec here(DomainFocus.focus()) :: [row()]
  def here(focus \\ :all) do
    asked = Holds.asking_terminals()

    read()
    |> Enum.filter(fn {terminal, project, _slug, _who} ->
      domain = if project, do: project.domain, else: terminal.domain

      DomainFocus.matches?(
        DomainFocus.project_domain(domain, project && project.space_id, focus),
        focus
      )
    end)
    |> rows(asked)
  end

  defp read do
    Repo.all(
      from t in subquery(Terminals.recent()),
        left_join: th in Thread,
        on: th.id == t.thread_id,
        left_join: a in Agent,
        on: a.id == t.agent_id or a.id == th.agent_id,
        left_join: w in Worker,
        on: w.ticket_ref == t.ticket_ref,
        left_join: p in Project,
        on: p.id == t.project_id,
        order_by: t.inserted_at,
        select: {t, th, a, w, p}
    )
    |> Enum.map(fn {terminal, thread, agent, worker, project} ->
      {slug, name} = conversation(terminal, thread, agent, worker)
      # A chat goes by its agent's name, which says its project already.
      who = if project && !terminal.agent_id, do: project.name <> " · " <> name, else: name
      {terminal, project, slug, who}
    end)
  end

  defp conversation(%{thread_id: "" <> _ = id}, thread, agent, _worker),
    do:
      {id,
       if(thread, do: Threads.label(thread, (agent && agent.name) || "Thread"), else: "Thread")}

  defp conversation(%{agent_id: "" <> _ = id}, _thread, agent, _worker),
    do: if(agent, do: {agent.slug, agent.name}, else: {id, "Chat"})

  defp conversation(%{ticket_ref: ref}, _thread, _agent, worker),
    do: {ref, (worker && worker.title) || ref}

  defp rows(read, asked) do
    read
    |> Task.async_stream(fn {terminal, _project, _slug, _who} -> stands(terminal, asked) end,
      max_concurrency: 8,
      timeout: @facts_ms,
      on_timeout: :kill_task
    )
    |> Enum.zip_with(read, fn
      {:ok, stands}, one -> row(one, stands)
      {:exit, _timeout}, one -> row(one, %{state: :silent})
    end)
  end

  defp row({terminal, _project, slug, who}, stands) do
    Map.merge(
      %{
        id: terminal.id,
        instance: nil,
        slug: slug,
        title: terminal.title || "shell",
        who: who,
        domain: terminal.domain,
        access: terminal.access,
        app: Terminals.app(terminal) || terminal.backend,
        native?: is_nil(terminal.closed_at) and Terminals.native?(terminal),
        folder: terminal.cwd,
        program: nil,
        code: terminal.last_exit_code,
        ended_at: terminal.closed_at
      },
      stands
    )
  end

  defp stands(%Terminal{closed_at: %{}}, _asked), do: %{state: :ended}

  defp stands(terminal, asked) do
    case Terminals.facts(terminal) do
      {:ok, facts} ->
        known =
          for {key, "" <> _ = text} <- [folder: facts.cwd, program: facts.foreground],
              do: {key, text}

        Map.new([{:state, state(terminal, facts, asked)} | known])

      # Its program ended while nobody watched.
      {:error, :gone} ->
        %{state: :ended, native?: false, ended_at: DateTime.utc_now()}

      {:error, _unavailable} ->
        %{state: :silent}
    end
  end

  defp state(%{id: id} = terminal, facts, asked) do
    cond do
      password?(facts) -> :password
      id in asked or Hub.around(id).proposal != nil -> :command
      facts.idle_shell? == true -> :idle
      facts.idle_shell? == :unknown -> :silent
      terminal.access == :type and not terminal.tainted_after_auth -> :agent
      true -> :running
    end
  end

  # A backend that cannot tell counts as hidden for an agent, and calls nobody here.
  defp password?(%{canonical?: canonical, echo?: echo} = facts),
    do: :unknown not in [canonical, echo] and Policy.hidden?(facts)

  ## The machine that answers

  @doc "What the link of `conn` gets: the terminals of the threads it may open."
  @spec answer(Plug.Conn.t()) :: [map()]
  def answer(conn) do
    asked = Holds.asking_terminals()

    read()
    |> Enum.filter(fn {terminal, _project, slug, _who} ->
      Scope.terminal?(conn, terminal) and reaches?(conn, slug)
    end)
    |> rows(asked)
    |> Enum.map(&Map.delete(&1, :instance))
  end

  # As each request on one thread asks (`OnticWeb.Peer.Scope`).
  defp reaches?(conn, slug) do
    case conn.assigns.peer_domains do
      [] -> false
      _served -> Scope.one(conn) == nil or Scope.still?(conn, ThreadLive.Thread.load(slug))
    end
  end

  ## The machine the owner looks from

  @doc "Every linked machine, with nil when it lists its terminals now, else why not."
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines, do: LinkedAsk.machines(@what, &(not Protocol.knows?(&1, :terminal_list)))

  @doc "The terminals of the linked machine `name`, or why they are not shown."
  @spec there(String.t()) :: {:ok, [row()]} | {:error, String.t()}
  def there(name) do
    case LinkedAsk.get(name, @path, [], wait: @wait_ms) do
      {:ok, %{"terminals" => sent}} when is_list(sent) ->
        served = with %{allowed_domains: domains} <- Shown.get(name), do: domains, else: (_ -> [])
        {:ok, for(json <- sent, row = heard(name, json), row.domain in served, do: row)}

      {:ok, _other} ->
        {:error, "#{name} answered in a way Ontic could not read."}

      {:error, {:refused, _why}} ->
        {:error,
         "#{name} does not allow terminals for this machine, so its terminals are not shown."}

      {:error, why} ->
        {:error, LinkedAsk.unread(name, why, @what)}
    end
  end

  defp heard(name, %{"id" => id, "slug" => "" <> _ = slug} = json) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         domain when domain != nil <- word(json["domain"], [:work, :personal]) do
      %{
        id: id,
        instance: name,
        slug: slug,
        title: text(json["title"]) || "shell",
        who: text(json["who"]) || slug,
        domain: domain,
        access: word(json["access"], [:private, :read, :type]) || :private,
        app: text(json["app"]) || "terminal",
        native?: json["native?"] == true,
        folder: text(json["folder"]),
        program: text(json["program"]),
        # A newer Ontic can know a state that this one does not.
        state: word(json["state"], @states) || :silent,
        code: if(is_integer(json["code"]), do: json["code"]),
        ended_at: time(json["ended_at"])
      }
    else
      _not_read -> nil
    end
  end

  defp heard(_name, _unknown), do: nil

  defp word(sent, words), do: Enum.find(words, &(to_string(&1) == sent))
  defp text("" <> _ = text) when text != "", do: text
  defp text(_none), do: nil

  defp time("" <> _ = at),
    do: with({:ok, at, _offset} <- DateTime.from_iso8601(at), do: at, else: (_ -> nil))

  defp time(_none), do: nil
end
