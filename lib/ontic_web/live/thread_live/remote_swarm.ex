defmodule OnticWeb.ThreadLive.RemoteSwarm do
  @moduledoc """
  The card of a swarm that a thread on another of the owner's machines began
  (ontic.web.threads.req.linked_swarm), both ends of it.

  The machine that runs the thread sends the card with the line that says the swarm began
  (`OnticWeb.ThreadLive.RemoteLines`), and again when a member's state, a post or the swarm's
  status changes. An older page there reads the line alone. The machine the owner looks from
  turns it back into what `OnticWeb.SwarmComponents.card/1` draws.
  """
  alias Ontic.{Fleet, Instances, Workers}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.Swarm

  @harnesses ~w(claude codex antigravity grok)a
  @presences ~w(waiting stuck working idle off unknown)a
  @statuses Ecto.Enum.values(Ontic.Swarms.Swarm, :status)
  # The card shows two lines of the newest post.
  @newest_max 500

  ## The machine that runs the thread

  @doc """
  What the card of the swarm `id` shows now, as JSON, or nil for one that was deleted.

  Of a member that a link for `only` may not know (`closed/2`) it has the handle and the state
  alone, and no newest post that this member wrote.
  """
  @spec json(String.t(), atom()) :: map() | nil
  def json(id, only) do
    with %{} = view <- Swarm.view(id) do
      closed = closed(view, only)
      newest = if view.newest && view.newest.from not in closed, do: view.newest

      %{
        "id" => view.id,
        "goal" => view.goal,
        "status" => view.status,
        "members" => for(m <- view.members, do: member_json(m, m.handle in closed)),
        "newest" => newest && newest_json(newest)
      }
    end
  end

  defp member_json(m, true), do: %{"handle" => m.handle, "presence" => m.presence}

  defp member_json(m, false) do
    %{
      "handle" => m.handle,
      "title" => m.title,
      "ref" => m.ref,
      "machine" => m.machine,
      "harness" => m.harness,
      "presence" => m.presence
    }
  end

  @doc """
  The handles of the members that a link for `only` may not know: a worker of the other domain,
  one whose checkout a project of it has, and one on a machine that does not serve `only`. A
  swarm checks this as they join, and a project or a link can change after that.
  """
  @spec closed(Swarm.t(), atom()) :: [String.t()]
  def closed(_view, nil), do: []
  def closed(view, only), do: for(m <- view.members, not open?(m, only), do: m.handle)

  defp open?(%{machine: "" <> _ = machine}, only) do
    case Fleet.Outbox.pull_policy(machine) do
      {:configured, domains} -> only in domains
      _off_or_not_listed -> false
    end
  end

  # One that only starts has nothing to hide yet.
  defp open?(%{ref: nil}, _only), do: true

  defp open?(%{ref: ref}, only) do
    root = with %{worktree: root} <- Workers.get(ref), do: root
    Scope.target_domain(:worker, ref) == only and (root == nil or Scope.folder?(only, root))
  end

  # A member can have the handle "owner", so who wrote a post is not told by a word alone.
  defp newest_json(%{from: from, text: text}) do
    by = if is_atom(from), do: %{"by" => from}, else: %{"handle" => from}
    Map.put(by, "text", String.slice(text, 0, @newest_max))
  end

  @doc "The JSON entries among `entries` that carry a swarm, by its id."
  @spec cards([map()]) :: %{String.t() => map()}
  def cards(entries),
    do: for(%{"swarm" => %{"id" => id}} = entry <- entries, into: %{}, do: {id, entry})

  @doc "The `cards/1` as they are now for a link that serves `only`, those of deleted swarms as nil."
  @spec again(%{String.t() => map()}, atom()) :: %{String.t() => map() | nil}
  def again(cards, only) do
    Map.new(cards, fn {id, entry} ->
      json = json(id, only)
      {id, json && %{entry | "swarm" => json}}
    end)
  end

  @doc "Whether the worker `ref` is a member of one of the `cards/1`."
  @spec member?(%{String.t() => map()}, String.t()) :: boolean()
  def member?(cards, ref) do
    Enum.any?(cards, fn {_id, %{"swarm" => %{"members" => members}}} ->
      Enum.any?(members, &(&1["ref"] == ref))
    end)
  end

  ## The machine the owner looks from

  @doc "The swarm that `instance` sent, as `OnticWeb.ThreadLive.Swarm.view/1` has one, or nil."
  @spec decode(term(), String.t()) :: map() | nil
  def decode(%{"id" => id, "goal" => goal, "members" => members} = json, instance)
      when is_binary(goal) and is_list(members) do
    with {:ok, id} <- Ontic.UUID.cast_text(id),
         status when status != nil <- atom(json["status"], @statuses) do
      %{
        id: id,
        goal: goal,
        status: status,
        members: for(%{"handle" => "" <> _} = m <- members, do: member(m, instance)),
        newest: newest(json["newest"])
      }
    else
      _unreadable -> nil
    end
  end

  def decode(_none, _instance), do: nil

  defp member(json, instance) do
    machine = text(json["machine"])
    ref = text(json["ref"])

    %{
      handle: json["handle"],
      title: text(json["title"]) || ref || "Another agent",
      path: path(ref, machine || instance, instance),
      harness: atom(json["harness"], @harnesses),
      ref: ref,
      machine: machine,
      presence: atom(json["presence"], @presences) || :unknown
    }
  end

  # A member on a machine that is not linked here, or one that only starts, has no page here.
  defp path(nil, _machine, _instance), do: nil

  defp path(ref, machine, instance) do
    cond do
      machine == Instances.name() ->
        "/chat/" <> ref

      machine == instance or match?(%{enabled: true}, Fleet.Store.get(machine)) ->
        Fleet.Remote.thread_path(machine, ref)

      true ->
        nil
    end
  end

  defp newest(%{"text" => text} = json) when is_binary(text) do
    from = atom(json["by"], [:owner, :ontic]) || text(json["handle"])
    from && %{from: from, text: text}
  end

  defp newest(_none), do: nil

  defp atom(word, known), do: Enum.find(known, &(Atom.to_string(&1) == word))

  defp text("" <> _ = word) when word != "", do: word
  defp text(_none), do: nil
end
