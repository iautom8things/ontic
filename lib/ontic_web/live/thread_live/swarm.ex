defmodule OnticWeb.ThreadLive.Swarm do
  @moduledoc """
  The thread page's half of a swarm it coordinates (ontic.web.threads.req.swarm_card).

  `view/1` reads what `OnticWeb.SwarmComponents` draws. The page keeps the ones it drew in
  `swarms`, by id, which stays empty for a thread without one. `{:swarm_changed, id}` and a
  change of one of its workers read them again.
  """
  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [connected?: 1, put_private: 3]

  alias Ontic.Swarms
  alias OnticWeb.ThreadGuard

  @type member :: %{
          handle: String.t(),
          title: String.t(),
          path: String.t() | nil,
          harness: atom() | nil,
          presence: Ontic.Agents.Presence.t()
        }

  @type t :: %{
          id: String.t(),
          goal: String.t(),
          status: Swarms.Swarm.status(),
          members: [member()],
          newest: Swarms.post() | nil
        }

  @doc "The swarm `id` as its card draws it, or nil."
  @spec view(String.t()) :: t() | nil
  def view(id) do
    with %{} = swarm <- Swarms.get(id), do: read(swarm)
  end

  @doc "The swarm that the thread coordinates now or did last, or nil."
  @spec of_thread(map() | nil) :: t() | nil
  def of_thread(thread) do
    with {_type, _id} = target <- ThreadGuard.watch_target(thread),
         %{} = swarm <- Swarms.of_coordinator(target),
         do: read(swarm)
  end

  defp read(swarm) do
    members = for m <- Swarms.members(swarm.id), m.role != :coordinator, do: m
    views = ThreadGuard.worker_views_by_refs(for %{ref: ref} when ref != nil <- members, do: ref)
    views = Map.new(views, &{&1.worker.ticket_ref, &1})

    %{
      id: swarm.id,
      goal: swarm.goal,
      status: swarm.status,
      members: Enum.map(members, &member(&1, views[&1.ref])),
      newest: List.first(Swarms.posts(swarm.id, limit: 1))
    }
  end

  # A member whose worker is being started has no worker yet.
  defp member(member, view) do
    session = view && view.session

    %{
      handle: member.handle,
      title: member.title || member.ref || "Starting",
      path: member.ref && "/chat/" <> member.ref,
      harness: (session && session.harness) || member.harness,
      presence: if(view, do: ThreadGuard.view_presence(view), else: :idle)
    }
  end

  ## The page

  def known(socket), do: Map.get(socket.assigns, :swarms, %{})

  @doc "Keeps a swarm the page draws and listens for its changes."
  def keep(socket, nil), do: socket

  def keep(socket, %{id: id} = view) do
    socket
    |> listen(id)
    |> assign(swarms: Map.put(known(socket), id, view))
  end

  # A page that comes back to a thread holds its topic already.
  defp listen(socket, id) do
    heard = socket.private[:swarm_topics] || MapSet.new()

    if connected?(socket) and id not in heard do
      :ok = Swarms.subscribe(id)
      put_private(socket, :swarm_topics, MapSet.put(heard, id))
    else
      socket
    end
  end
end
