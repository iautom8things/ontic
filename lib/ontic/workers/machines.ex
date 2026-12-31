defmodule Ontic.Workers.Machines do
  @moduledoc """
  What `Ontic.Fleet.Scheduler` is told of this machine, the linked ones and a start
  that names none (ontic.workers.scheduler). It reads tables in memory and rows
  here, and asks no machine anything. The key an agent's call then carries is still
  its own (ontic.tools.agent_key_only).
  """

  alias Ontic.Fleet.{Remote, Scheduler, Served, Shown, Store}
  alias Ontic.Ops.Capacity
  alias Ontic.Sessions.Session
  alias Ontic.{Instances, Repo, Workers, Worktrees}
  alias Ontic.Workers.{Commitment, Tickets}

  # These take a place there. An idle worker and one that waits for the owner take none.
  @busy ~w(queued starting running)

  @doc "The states of a worker in a snapshot that take a place on its machine."
  @spec busy() :: [String.t()]
  def busy, do: @busy

  @doc "This machine."
  @spec here() :: Scheduler.machine()
  def here do
    %{
      name: Instances.name(),
      capacity: Capacity.current(),
      cpu_before: Capacity.cpu_before(),
      places: Workers.cap() - Workers.active_count(),
      read_at: System.system_time(:millisecond)
    }
  end

  @doc """
  The linked machines that are online, serve `domain` and answer a start that names
  nobody, sent by an agent or, with `from` `:page`, by the owner. An older release
  would queue it, so it is left out. With `begins`, the branch the work begins at, or
  `effort`, so is one that would drop that name.
  """
  @spec linked(:work | :personal, :agent | :page, String.t() | nil, String.t() | nil) ::
          [Scheduler.machine()]
  def linked(domain, from \\ :agent, begins \\ nil, effort \\ nil) do
    for %{enabled: true, status: :online} = peer <- Store.list(),
        # An agent's start does not go over the stream that a machine holds open here.
        Store.opens?(peer) or (from == :page and Store.acts?(peer)),
        domain in served(peer, from).allowed_domains,
        answers_place?(peer, from),
        begins == nil or Remote.start_branch?(peer) == true,
        effort == nil or Remote.start_effort?(peer) == true do
      %{
        name: peer.name,
        capacity: Remote.capacity(peer),
        places: places(peer.snapshot),
        read_at: read_at(peer.snapshot["at"])
      }
    end
  end

  defp served(peer, :agent), do: Served.for_agents(peer)
  defp served(peer, :page), do: Shown.peer(peer)

  defp answers_place?(peer, :agent), do: Remote.start_places?(peer) == true

  defp answers_place?(peer, :page),
    do: match?(%{snapshot: %{"capabilities" => %{"page_places" => true}}}, peer)

  @doc "The names of the linked machines a start may have gone to before."
  @spec names() :: [String.t()]
  def names, do: for(%{enabled: true, name: name} <- Store.list(), do: name)

  @doc "Whether the work of `session` came from another machine."
  @spec sent_here?(Session.t()) :: boolean()
  def sent_here?(%Session{} = session) do
    # A worker a linked machine started has no parent here, so it is the root.
    root = session.root_session_id && Repo.get(Session, session.root_session_id)

    Enum.any?([session, root], fn session ->
      worker = session && session.ticket_ref && Workers.get(session.ticket_ref)
      worker != nil and worker.started_by_remote != nil
    end)
  end

  @doc """
  What keeps the ticket `ref` here, for `Scheduler.stays/1`, and its `:domain`. A
  ticket this machine does not find stays too, and its start here says why.
  `begins` is the branch it begins at, or nil.
  """
  @spec ticket(Workers.caller(), String.t(), String.t() | nil, String.t() | nil) :: map()
  def ticket(caller, ref, board, begins \\ nil) do
    case Tickets.resolve(caller.actor, ref, caller.project, board: board) do
      {:ok, ticket} ->
        %{
          branch_here?: Workers.get(ref) != nil or Worktrees.branch_exists?(ticket.repo, ref),
          approved?: ticket.project != nil and Commitment.current(ticket.project.id, ref) != nil,
          base_unknown?: base_unknown?(ticket.repo, begins),
          domain: Workers.ticket_domain(ticket)
        }

      {:error, _why} ->
        %{named?: true}
    end
  end

  @doc "As `ticket/4`, for a brief on a repo or on a project's repo."
  @spec brief(Workers.caller(), keyword(), String.t() | nil) :: map()
  def brief(_caller, _target, nil), do: %{}

  def brief(caller, target, begins) do
    case Workers.brief_target(caller, target) do
      {:ok, %{repo: repo}} -> %{base_unknown?: base_unknown?(repo, begins)}
      {:error, _why} -> %{named?: true}
    end
  end

  defp base_unknown?(_repo, nil), do: false
  defp base_unknown?(repo, begins), do: not Worktrees.remote_branch?(repo, begins)

  defp places(%{"capabilities" => %{"worker_cap" => cap}} = snapshot) when is_integer(cap) do
    cap - active(snapshot)
  end

  defp places(_snapshot), do: nil

  # A full snapshot lists only some of its workers. An older Ontic sends no count.
  defp active(%{"active_workers_count" => count}) when is_integer(count) and count >= 0, do: count

  defp active(snapshot),
    do: Enum.count(List.wrap(snapshot["workers"]), &match?(%{"state" => s} when s in @busy, &1))

  defp read_at(at) do
    with true <- is_binary(at), {:ok, at, _offset} <- DateTime.from_iso8601(at) do
      DateTime.to_unix(at, :millisecond)
    else
      _unknown -> nil
    end
  end
end
