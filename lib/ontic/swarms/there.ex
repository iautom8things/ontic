defmodule Ontic.Swarms.There do
  @moduledoc """
  What the members of a swarm on linked machines do, as the board's machine knows it
  (ontic.swarms.linked).

  A machine that this one can reach sends a list of its workers, and that is read. What no
  list has, the state of a coordinator, of a member on a machine that only connects to this
  one, and changed files, is asked over a connection that is open already.
  `Ontic.Swarms.Linked.board/3` answers it there.
  """
  import Ecto.Query

  alias Ontic.{Instances, Repo}
  alias Ontic.Fleet.{AgentRpc, Line, Outbox, Remote, Store}
  alias Ontic.Swarms.{Linked, Member, Swarm, Wakes}

  # How long a machine may be silent before its members count as out of reach, and how long
  # its last list of workers may be older than what was just handed to it.
  @silent_minutes 10
  @settles 60
  @wait_ms 3_000
  @states [:starting, :working, :waiting, :idle, :stopped, :failed]
  @statuses [:modified, :added, :deleted, :renamed, :copied, :untracked, :conflict]
  @holds [:secret, :binary, :link, :outside, :special, :large]
  @lines [:hunk, :ctx, :add, :del, :note]
  @programs [:claude, :codex, :antigravity, :grok]

  @doc "What a member on a linked machine does, by the last that machine said."
  @spec activity(Member.t(), %{String.t() => Wakes.activity()}) :: Wakes.activity()
  def activity(%Member{peer: peer} = member, said) do
    entry = Store.get(peer) || %{}

    cond do
      silent?(entry) and not Line.open?(peer) -> :unreachable
      member.target_id == nil -> asked(member)
      on_its_way?(member) -> :starting
      asks?(entry, member) -> Map.get_lazy(said, member.id, fn -> state_there(member) end)
      worker = Remote.worker(peer, member.target_id) -> state(to_string(worker.state))
      true -> :idle
    end
  end

  @doc "The title and program of a member's worker as its machine last listed it."
  @spec shown(Member.t()) :: {String.t() | nil, atom() | nil}
  def shown(%Member{peer: peer, target_id: ref}) do
    case worker(Store.get(peer), ref) do
      %{} = worker ->
        {worker["title"], Enum.find(@programs, &(to_string(&1) == worker["harness"]))}

      nil ->
        {nil, nil}
    end
  end

  defp worker(entry, ref) do
    workers = get_in(entry || %{}, [Access.key(:snapshot, nil), "workers"])
    Enum.find(List.wrap(workers), &(&1["ref"] == ref))
  end

  defp silent?(%{status: :online}), do: false

  defp silent?(%{last_seen_at: %DateTime{} = at}),
    do: DateTime.diff(DateTime.utc_now(), at, :minute) >= @silent_minutes

  defp silent?(_never), do: true

  @doc "What each member on a linked machine does, by its id, for a caller that takes a lock next."
  @spec said(String.t()) :: %{String.t() => Wakes.activity()}
  def said(swarm_id) do
    there = Repo.all(from m in Member, where: m.swarm_id == ^swarm_id and not is_nil(m.peer))
    Map.new(there, &{&1.id, activity(&1, %{})})
  end

  # A machine that only connects to this one sends no list of its workers, and no list has the
  # thread of a coordinator.
  defp asks?(entry, member), do: member.role == :coordinator or Instances.connects?(entry)

  # Only over a connection that is open. One that just dropped off counts as working until it
  # is silent.
  defp state_there(member) do
    case ask(member, "state") do
      {:ok, %{"state" => state}} -> atom(@states, state) || :working
      _no_answer -> :working
    end
  end

  @doc """
  What the branch of a member on a linked machine changed, as `Ontic.Swarms.change/1` says it
  here, or `unread` with the machine that gave no answer.
  """
  @spec change(Member.t()) :: map() | nil
  def change(%Member{peer: peer, handle: handle} = member) do
    case ask(member, "changes") do
      {:ok, %{"change" => %{"branch" => branch, "files" => files}}}
      when is_binary(branch) and is_list(files) ->
        %{handle: handle, branch: branch, files: Enum.flat_map(files, &file/1)}

      {:ok, _no_change} ->
        nil

      _no_answer ->
        %{handle: handle, unread: peer}
    end
  end

  defp file(%{"path" => path, "status" => status} = file) when is_binary(path) do
    case atom(@statuses, status) do
      nil ->
        []

      status ->
        [
          %{
            path: path,
            old: file["old"],
            status: status,
            added: count(file["added"]),
            deleted: count(file["deleted"]),
            hold: atom(@holds, file["hold"])
          }
        ]
    end
  end

  defp file(_odd), do: []

  @doc "The changed lines of a file of such a member, as `Ontic.Swarms.change_lines/3` says them here."
  @spec lines(Member.t(), String.t()) :: {:ok, map()} | {:error, atom() | String.t()}
  def lines(%Member{peer: peer} = member, path) do
    case ask(member, "lines", %{"path" => path}) do
      {:ok, %{"lines" => lines, "cut" => cut, "limit" => limit}} when is_list(lines) ->
        {:ok, %{lines: Enum.flat_map(lines, &line/1), cut: count(cut) || 0, limit: count(limit)}}

      {:ok, %{"hold" => hold}} ->
        {:error, atom(@holds, hold) || :special}

      {:error, why} when is_binary(why) ->
        {:error, why}

      _no_answer ->
        {:error, "This file is on #{peer}, and #{peer} does not answer now."}
    end
  end

  defp line(%{"kind" => kind, "text" => text} = line) when is_binary(text) do
    case atom(@lines, kind) do
      nil -> []
      kind -> [%{kind: kind, text: text, old: count(line["old"]), new: count(line["new"])}]
    end
  end

  defp line(_odd), do: []

  defp ask(%Member{peer: peer, swarm_id: id} = member, what, params \\ %{}) do
    params = Map.merge(params, %{"ask" => what, "of" => member.id})
    from = %{agent: "coordinator", session_id: id}
    opts = [open_only: true, receive_ms: @wait_ms]
    %Swarm{domain: domain} = Repo.get!(Swarm, id)

    with {:ok, entry} <- AgentRpc.peer(peer),
         do: AgentRpc.request(entry, domain, :get, "/swarms/" <> id, params, from, opts)
  end

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_other), do: nil

  # Text of another machine makes no new atom.
  defp atom(known, text), do: Enum.find(known, &(to_string(&1) == text))

  # That machine can refuse the start itself, and then no answer comes.
  defp asked(%Member{peer: peer} = member) do
    case Outbox.get(peer, Linked.start_id(member)) do
      %Outbox{status: status} when status not in [:queued, :delivered] -> :failed
      _on_its_way -> :starting
    end
  end

  # Something for the swarm still waits here for that machine, or only just went.
  defp on_its_way?(%Member{peer: peer, swarm_id: id}) do
    since = DateTime.add(DateTime.utc_now(), -@settles, :second)

    Repo.exists?(
      from o in Outbox,
        where: o.target_instance == ^peer and o.target_ref == ^("swarm:" <> id),
        where: o.status == :queued or o.delivered_at > ^since
    )
  end

  defp state(state) when state in ["queued", "starting"], do: :starting
  defp state(state) when state in ["running", "working"], do: :working
  defp state("waiting"), do: :waiting
  defp state("stopped"), do: :stopped
  defp state(state) when state in ["failed", "ended_early"], do: :failed
  defp state(_at_rest), do: :idle
end
