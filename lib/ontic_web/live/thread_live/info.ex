defmodule OnticWeb.ThreadLive.Info do
  @moduledoc """
  What the workbench says of the open thread itself (ontic.web.threads.req.thread_info): its
  tickets, its pull requests, what changed in its folder, and a few facts about it.

  Each reads where the Inspector and the diff read it, so there is one truth. For a linked thread
  the pull requests come from the last snapshot and the changes from the diff's own answer. Its
  machine adds the rest with `to_json/4`, and one on an older Ontic leaves that out.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Bw.Store
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Fleet.Tickets
  alias Ontic.Harness.Models
  alias Ontic.Logins
  alias Ontic.PrWatcher
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Lineage, Place}
  alias Ontic.Usage.Spend
  alias Ontic.Worktrees
  alias Ontic.Worktrees.Diff
  alias OnticWeb.Components.ThreadTrustComponents
  alias OnticWeb.{DiffDrawer, DomainFocus, PrWatchView, ThreadGuard}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.{Remote, RemoteDiff, Thread}

  @most 50
  @harnesses ~w(claude codex antigravity grok)a

  @type ticket :: %{
          id: String.t(),
          title: String.t(),
          status: String.t() | nil,
          path: String.t()
        }
  @type about :: %{
          harness: atom() | nil,
          model: String.t() | nil,
          profile: String.t() | nil,
          account: String.t() | nil,
          domain: :work | :personal | nil,
          folder: String.t() | nil,
          branch: String.t() | nil,
          began: DateTime.t() | nil,
          context: %{used: pos_integer(), window: pos_integer()} | nil,
          usage: Spend.t() | nil
        }
  @type t :: %{
          optional(:tickets) => [ticket()],
          optional(:about) => about() | nil,
          pulls: [map()]
        }

  @doc """
  Reads it for `place`, the thread's key here (`Ontic.Threads.Lineage`) or its machine and slug
  there. `thread` is what its page has of it. With no answer from there the tickets and the facts
  are not in it.
  """
  @spec read(String.t() | {String.t(), String.t()}, map(), Session.t() | nil, DomainFocus.focus()) ::
          t()
  def read({machine, slug}, thread, _session, focus) do
    pulls =
      for group <- PrWatchView.linked(machine, focus),
          Enum.any?(
            group.watchers,
            &("#{&1.watch.target_kind}:#{&1.watch.target_ref}" == thread[:watch])
          ),
          do: group

    case Fleet.get_info(machine, slug) do
      {:ok, json} ->
        %{
          tickets: tickets(json["tickets"], machine),
          pulls: titled(pulls, json["pulls"]),
          about: about(json["about"])
        }

      _older_or_away ->
        %{pulls: pulls}
    end
  end

  def read(key, thread, session, focus) do
    session = session || Remote.session(thread, nil)
    wall = DomainFocus.wall(focus)

    %{
      tickets: key |> own_tickets(only: wall) |> Enum.map(&Map.delete(&1, :board)),
      pulls: pulls(thread, focus),
      about: facts(key, thread, session, only: wall)
    }
  end

  @doc """
  How much changed in the thread's folder since its last commit, nil with no folder to read, or
  `:unread` when it gave no answer.
  """
  @spec changes(String.t() | {String.t(), String.t()}, map(), Session.t() | nil) ::
          map() | nil | :unread
  def changes({machine, slug}, thread, _session) do
    if "diff" in (thread[:takes] || []),
      do: machine |> RemoteDiff.files(slug, :uncommitted, Diff.max_files()) |> sums()
  end

  def changes(_key, thread, session) do
    if root = DiffDrawer.root(thread, session || Remote.session(thread, nil)),
      do: root |> Diff.files(:uncommitted) |> sums()
  end

  defp sums({:ok, %{files: files, more: more}}) do
    sum = fn field -> files |> Enum.map(&(Map.get(&1, field) || 0)) |> Enum.sum() end
    %{files: files, count: length(files) + more, added: sum.(:added), deleted: sum.(:deleted)}
  end

  defp sums(_failed), do: :unread

  # What is still open comes first. A handle that names no ticket of a board here, as a one-off
  # job's, is none.
  defp own_tickets(key, opts),
    do: key |> on_boards(opts) |> Enum.sort_by(&(&1.status == "closed"))

  defp on_boards(key, opts) do
    for ref <- Lineage.tickets(key, opts ++ [limit: @most]),
        {path, ticket} <- List.wrap(Store.find_by_id(ref, [])),
        board = Store.board(path),
        opts[:only] in [nil, :all, board.domain],
        do: %{
          id: ref,
          title: ticket["title"] || ref,
          status: ticket["status"],
          board: board.slug,
          path: "/tickets/#{board.slug}/#{ref}"
        }
  end

  defp pulls(thread, focus) do
    case ThreadGuard.watch_target(thread) do
      nil ->
        []

      target ->
        [target: target]
        |> PrWatcher.list()
        |> Enum.filter(&DomainFocus.matches?(&1.domain, focus))
        |> PrWatchView.group_for_surface(resolve_targets: false)
    end
  end

  defp facts(key, thread, session, opts) do
    cwd = Thread.cwd(thread, session)
    root = DiffDrawer.root(thread, session)
    runs = thread.runs || %{}
    began = began(thread, session)

    %{
      harness: runs[:harness],
      model: runs[:model] && Models.with_effort(runs[:model], session && session.effort),
      profile: runs[:profile],
      account: runs[:profile] && Logins.name({runs[:harness], runs[:profile]}),
      domain: runs[:profile] && runs[:domain],
      folder: cwd && Place.name(cwd),
      branch: root && Worktrees.branch(root),
      began: began,
      context: session && ThreadTrustComponents.context_usage(session) |> used(),
      usage: Spend.conversation(key, began, opts)
    }
  end

  defp used(%{used: used, window: window}), do: %{used: used, window: window}
  defp used(nil), do: nil

  @doc "When `thread` began."
  @spec began(map(), Session.t() | nil) :: DateTime.t() | nil
  def began(%{record: %{inserted_at: at}}, _session), do: at

  def began(%{agent: %{id: id}, kind: :chat}, _session) do
    Repo.one(
      from s in Session,
        where: s.agent_id == ^id and s.kind == :chat and is_nil(s.thread_id),
        select: min(s.inserted_at)
    )
  end

  def began(_thread, session), do: session && session.inserted_at

  ## Over a link

  @doc """
  What this machine says of `thread` to a link that serves `only` one domain, or all with nil. Of a
  thread that the owner opened to it (`Scope.reach/1`) it says the facts alone.
  """
  @spec to_json(String.t(), Thread.t(), Session.t() | nil, Scope.reach()) :: map()
  def to_json(key, thread, session, {:opened, only} = reach) do
    root = DiffDrawer.root(thread, session)
    about = key |> facts(thread, session, only: reach, linked: true) |> own_login(thread, only)
    reads? = root == nil or Scope.thread_folder?(thread, only, root)

    %{
      "tickets" => [],
      "pulls" => [],
      "about" => if(reads?, do: about, else: %{about | folder: nil, branch: nil})
    }
  end

  def to_json(key, thread, session, only) do
    tickets = key |> own_tickets(only: only || :all, linked: true)

    %{
      "tickets" => Enum.map(tickets, &Map.take(&1, [:id, :title, :status, :board])),
      # The snapshot has the rest of them, and leaves their titles out.
      "pulls" =>
        for(
          %{has_title?: true} = pull <- pulls(thread, only || :all),
          do: %{"repo" => pull.repo_slug, "number" => pull.pr_number, "title" => pull.title}
        ),
      "about" =>
        key
        |> facts(thread, session, only: only || :all, linked: true)
        |> own_login(thread, only)
        |> of_link(DiffDrawer.root(thread, session), only)
    }
  end

  # A link that serves one domain hears no login of the other one, as in the thread's header.
  defp own_login(facts, thread, only) do
    if Remote.own_login?(thread, only),
      do: facts,
      else: %{facts | profile: nil, account: nil, domain: nil}
  end

  # A thread of one domain can work in a folder that a project of the other one has.
  defp of_link(facts, root, only) do
    if root == nil or Scope.folder?(only, root),
      do: facts,
      else: %{facts | folder: nil, branch: nil}
  end

  defp titled(pulls, rows) when is_list(rows) do
    titles =
      for %{"repo" => repo, "number" => number, "title" => "" <> _ = title} <- rows,
          into: %{},
          do: {{repo, number}, title}

    for pull <- pulls do
      case titles[{pull.repo_slug, pull.pr_number}] do
        nil -> pull
        title -> %{pull | title: title, has_title?: true}
      end
    end
  end

  defp titled(pulls, _none), do: pulls

  defp tickets(rows, machine) when is_list(rows) do
    for %{"id" => "" <> _ = id, "title" => "" <> _ = title, "board" => "" <> _ = board} = row <-
          rows do
      path = "/tickets/#{Tickets.slug(machine, board)}/#{URI.encode(id)}"
      %{id: id, title: title, status: text(row["status"]), path: path}
    end
  end

  defp tickets(_none, _machine), do: []

  defp about(%{} = json) do
    %{
      harness: Enum.find(@harnesses, &(Atom.to_string(&1) == json["harness"])),
      model: text(json["model"]),
      profile: text(json["profile"]),
      account: text(json["account"]),
      domain: Enum.find([:work, :personal], &(Atom.to_string(&1) == json["domain"])),
      folder: text(json["folder"]),
      branch: text(json["branch"]),
      began: time(json["began"]),
      context: context(json["context"]),
      usage: usage(json["usage"])
    }
  end

  defp about(_none), do: nil

  defp context(%{"used" => used, "window" => window})
       when is_integer(used) and is_integer(window) and used > 0 and window > 0,
       do: %{used: used, window: window}

  defp context(_none), do: nil

  defp usage(%{"usd" => usd, "unpriced" => unpriced} = json)
       when is_number(usd) and usd > 0 and is_integer(unpriced) and unpriced >= 0 do
    json = if is_map(json["away"]), do: json, else: Map.put(json, "away", %{})

    %{
      usd: usd,
      unpriced: unpriced,
      with: Enum.find([:workers, :helpers], &(Atom.to_string(&1) == json["with"])),
      away: Map.new([:workers, :helpers], &{&1, whole(json["away"][Atom.to_string(&1)])}),
      month?: json["month?"] == true
    }
  end

  defp usage(_none), do: nil

  defp whole(n), do: if(is_integer(n) and n > 0, do: n, else: 0)

  defp text(value), do: if(is_binary(value) and value != "", do: value)

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _none -> nil
    end
  end

  defp time(_none), do: nil
end
