defmodule OnticWeb.RailPeers do
  @moduledoc """
  What `OnticWeb.Rail` and /threads show of the linked machines
  (ontic.web.shell.req.federated_views): each machine's state, its projects and its threads
  as rows like this machine's. It reads their last snapshots, so nothing goes over the network.
  """
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.{Pins, Remote, Starters}
  alias Ontic.Helpers.Away
  alias OnticWeb.{DomainFocus, InstancesComponents, LinkedRows}
  alias OnticWeb.Live.Shell

  import OnticWeb.ShellComponents, only: [instance_name: 0]

  @doc """
  Each with `here?`: whether its page leads to the page of the same slug on this machine, and
  `pinned?`: whether the owner has it in this sidebar (`Ontic.Fleet.Pins`).
  """
  def peer_projects(peers) do
    projects = Remote.projects(peers)
    here = projects |> Enum.map(&{&1.instance, &1.slug}) |> OnticWeb.ProjectLive.Linked.here()
    unpinned = if projects == [], do: MapSet.new(), else: Pins.unpinned()

    for p <- projects, key = {p.instance, p.slug} do
      Map.merge(p, %{here?: here[key] == p.slug, pinned?: key not in unpinned})
    end
  end

  @doc """
  `agents` of linked machines, each worker with what this machine knows of it: its `handle`
  in a swarm (ontic.web.shell.req.swarm_rows) and its `starter`, the key of the row it stands
  under: who started it here (`Ontic.Fleet.Starters.of/1`), else on another linked machine
  (`Ontic.Fleet.Starters.among/1`). It reads nothing without a worker.
  """
  @spec put_started([map()]) :: [map()]
  def put_started(agents) do
    workers = for %{ref: ref} = a when is_binary(ref) <- agents, do: {a.instance, ref}
    handles = Ontic.Swarms.handles(workers)
    starters = agents |> Starters.among() |> Map.merge(Starters.of(workers))

    for a <- agents, worker = {a.instance, a[:ref]} do
      Map.merge(a, %{handle: handles[worker], starter: starters[worker]})
    end
  end

  @doc "What the rail and /threads keep of a peer: its name, switch, status, when one out of reach was last heard, domains, parity, live counts and CPU load (nil while out of reach)."
  @spec peer_state(map(), map() | nil) :: map()
  def peer_state(peer, local_build \\ nil) do
    local_build = local_build || Remote.local_build()
    peer_build = Remote.peer_build(peer)

    {workers, flows, host_load} =
      case peer do
        %{status: :online, snapshot: %{} = snap} ->
          act = InstancesComponents.activity(snap)
          {act.workers, act.flows, Remote.host_load(peer)}

        _ ->
          {0, 0, nil}
      end

    peer
    |> Ontic.Fleet.Shown.peer()
    |> Map.take([:name, :enabled, :they_connect, :status, :database_gone, :allowed_domains])
    |> Map.merge(%{
      heard_at: Remote.heard_at(peer),
      parity: Remote.parity(peer, local_build),
      build_sha: peer_build && peer_build.sha,
      workers: workers,
      flows: flows,
      host_load: host_load
    })
  end

  @doc """
  The rows of the thread groups' members on other machines
  (ontic.web.shell.req.remote_group_members), from what the rail already
  read: `remote` is `Ontic.ThreadGroups.index/0`'s, `agents` the peers'
  agents (`Ontic.Fleet.Remote.agents/1`) and `peers` their states
  (`peer_state/1`). A member on a machine out of reach draws Last heard, off,
  from its last snapshot, or with what its key says when that snapshot
  lacks it. A member an online machine left out, and one on a machine no
  longer configured, draws nothing. Each row carries its `group_id`, and
  its slug is `peer:<key>`, the slug its open thread reads.
  """
  @spec peer_members([map()], [map()], [map()]) :: [map()]
  def peer_members([], _agents, _peers), do: []

  def peer_members(remote, agents, peers) do
    by_key = Map.new(agents, &{{&1.instance, &1[:peer_key]}, &1})
    by_name = Map.new(peers, &{&1.name, &1})
    places = peer_places(agents)

    for member <- remote,
        peer = by_name[member.peer],
        row = member_row(member, by_key[{member.peer, member.peer_key}], peer, places),
        do: row
  end

  defp member_row(member, nil, peer, _places) do
    if Remote.down?(peer) do
      {slug, label} = key_parts(member.peer_key)

      offline(%{
        # A chat's key holds no slug, so its own key tells it from the others.
        key: Remote.key(peer.name, slug || member.peer_key),
        instance: peer.name,
        label: label,
        ref: nil,
        mark: :unknown,
        harness: nil,
        domain: Remote.domain(peer),
        heard_at: peer[:heard_at],
        path:
          if(slug, do: Remote.thread_path(peer.name, slug), else: Remote.thread_path(peer.name)),
        group_id: member.group_id
      })
    end
  end

  defp member_row(member, agent, peer, places) do
    row = agent |> peer_row(places) |> Map.merge(%{group_id: member.group_id, project: nil})
    if Remote.down?(peer), do: offline(row), else: row
  end

  @doc """
  `was` keeps what it did when it was last heard: a question there still waits.
  """
  def offline(row) do
    row
    |> Map.put(:was, row[:presence] || :off)
    |> Map.merge(%{
      slug: "peer:" <> row.key,
      id: "peer-thread-" <> row.key,
      presence: :off,
      sub: Presence.word(:off),
      count: 0,
      ask: nil,
      helpers: [],
      unread?: false,
      offline: true
    })
  end

  # What a stable key says when no snapshot names it: the slug its live
  # thread opens on, and a label. A chat agent's key holds its id, not its
  # slug, so it opens on the machine's page.
  defp key_parts("thread:" <> id), do: {id, "Project thread"}
  defp key_parts("worker:" <> ref), do: {ref, ref}
  defp key_parts(_chat), do: {nil, "Chat"}

  @doc "Whether a group's member on a linked machine shows under the focus. The open one always does."
  def shown_member?(row, focus, open),
    do: Remote.shown?(row, focus) or row.slug == open

  @doc """
  The open threads of the owner's other machines that no thread group holds, as
  rows like this machine's (ontic.web.shell.req.federated_views):
  #peer-thread-<instance>--<slug>, with that machine's tag, opening the live
  thread there. What was archived, settled or snoozed there is not in the
  snapshot, and a worker that ended is no open thread. A machine out of reach
  keeps its rows, off and with when it was last heard: its last snapshot says
  what ran then, not what runs now. One that waited or was stuck then stays in
  Needs you. Under a
  domain focus a thread of the other domain shows only while it needs the
  owner or is `open`.
  `OnticWeb.RailList.list/2` puts them in place.
  """
  @spec peer_rows([map()], [map()], DomainFocus.focus(), String.t() | nil) :: [map()]
  def peer_rows(agents, members, focus, open \\ nil) do
    grouped = MapSet.new(members, & &1.slug)
    {guests, agents} = Enum.split_with(agents, &(&1[:guest?] == true))
    places = peer_places(agents)

    asked = for guest <- guests, Remote.shown?(guest, focus), do: guest_row(guest)

    rows =
      for agent <- agents,
          agent[:open] == true,
          not MapSet.member?(grouped, "peer:" <> agent.key),
          Remote.shown?(agent, focus) or open == "peer:" <> agent.key,
          row = peer_row(agent, places),
          do: if(agent[:down] == true, do: offline(row), else: row)

    rows ++ asked
  end

  @doc """
  The rows of linked machines that the rail and /threads read: `Ontic.Fleet.Remote.agents/1` and
  `guests/1`. A link for one domain does not say who asked, so what an agent here asked is named
  from this machine's own record (`Ontic.Helpers.Away.askers/1`).
  """
  @spec peer_agents([map()]) :: [map()]
  def peer_agents(peers) do
    guests = Remote.guests(peers)
    own = guests |> Enum.flat_map(& &1.helpers) |> Enum.map(& &1.id) |> Away.askers()

    guests =
      for guest <- guests do
        case Enum.find_value(guest.helpers, &own[{guest.instance, &1.id}]) do
          {name, id} -> Map.merge(guest, %{name: name, asked_on: instance_name(), asked_in: id})
          nil -> guest
        end
      end

    put_started(Remote.agents(peers)) ++ guests
  end

  defp guest_row(guest) do
    helpers =
      for helper <- guest.helpers, do: peer_helper(helper, Map.put(guest, :mark, :template))

    Shell.asker_row(%{
      key: "peer:" <> guest.key,
      label: guest.name || "An agent on another machine",
      path: asked_from(guest) || hd(helpers).path,
      instance: guest.instance,
      domain: guest.domain,
      asked_at: guest.asked_at,
      helpers: helpers
    })
  end

  defp asked_from(%{asked_on: name, asked_in: id}) when is_binary(name) and is_binary(id),
    do: if(name == instance_name(), do: "/sessions/" <> id, else: Remote.session_path(name, id))

  defp asked_from(_unnamed), do: nil

  @doc """
  Where every conversation stands that has no row in the list, by its key in the
  tree, so the way up goes through it (`OnticWeb.RailTree.build/2`): `threads` are
  `Shell.threads/0`'s before the focus, `agents` the other machines'.
  """
  @spec known(%{String.t() => [map()]}, [map()]) :: %{String.t() => map()}
  def known(threads, agents) do
    here = for {_key, rows} <- threads, %{place: place} <- rows, into: %{}, do: {place.key, place}
    for {_slug, place} <- peer_places(agents), into: here, do: {place.key, place}
  end

  # Where each agent of another machine stands (`Ontic.Fleet.Remote.agents/1`), by its key.
  # An older Ontic says nothing of it, and there each stands on its own.
  defp peer_places(agents) do
    agents = Enum.reject(agents, &(&1[:guest?] == true))
    by_slug = Map.new(agents, &{{&1.instance, &1.slug}, peer_key(&1)})
    by_name = Map.new(agents, &{{&1.instance, &1.slug, &1[:label] || &1.name}, peer_key(&1)})

    leads =
      for %{lead?: true, project_slug: slug} = agent when is_binary(slug) <- agents,
          into: %{},
          do: {{agent.instance, slug}, peer_key(agent)}

    for agent <- agents, into: %{} do
      agents? = agent[:started_by] == :agent
      slug = agent[:project_slug]
      parent = by_slug[{agent.instance, agent[:parent_slug]}]

      {agent.key,
       %{
         key: peer_key(agent),
         up:
           Enum.filter(
             [
               from_here(away(agent[:opener])),
               agent[:starter],
               parent
             ],
             & &1
           ),
         moved_to: from_here(agent[:moved_to]),
         lead?: leads[{agent.instance, slug}] == peer_key(agent),
         by_agent?: agents?,
         opened_by:
           from_here(away(agent[:opener])) || agent[:starter] ||
             if(agent[:parent_started?], do: parent) || named(by_name, agent),
         # One the owner opened stands under what they opened it from, never under a lead.
         source: if(!agents?, do: parent),
         leads: List.wrap(leads[{agent.instance, slug}]),
         home:
           if(agents? and slug != nil,
             do:
               Shell.project_row(agent[:project], slug, Remote.project_path(agent.instance, slug))
           )
       }}
    end
  end

  # An older Ontic does not say whether its parent there began it or is no more than its
  # project's lead, so only the name of who started it tells.
  defp named(by_name, agent),
    do: by_name[{agent.instance, agent[:parent_slug], agent[:starter_name]}]

  defp peer_key(%{peer_key: key, instance: name}) when is_binary(key), do: name <> ":" <> key
  defp peer_key(agent), do: agent.instance <> ":slug:" <> agent.slug

  # Its own machine names its opener by `parent_slug`. This is one on a third or this one.
  defp away(opener),
    do: if(is_binary(opener) and opener =~ ~r/\A[^:]+:(chat|thread|worker):/, do: opener)

  # A key that names this machine is one of this machine's.
  defp from_here(nil), do: nil
  defp from_here(key), do: String.replace_prefix(key, instance_name() <> ":", "")

  @doc "One thread of a linked machine as a row. `places` is where each stands."
  def peer_row(agent, places \\ %{}) do
    label = agent[:label] || agent.name
    presence = agent[:own_presence] || agent.presence
    dismiss? = LinkedRows.dismiss?(agent)
    menu = LinkedRows.menu(agent, false)

    %{
      key: agent.key,
      slug: "peer:" <> agent.key,
      there: agent.slug,
      id: "peer-thread-" <> agent.key,
      instance: agent.instance,
      label: label,
      ref: agent[:ref],
      handle: agent[:handle],
      sub: Presence.word(presence),
      path: Remote.thread_path(agent.instance, agent.slug),
      mark: agent.mark || if(agent[:ref], do: :template, else: :unknown),
      presence: presence,
      # Those that stopped for one reason stand under one Dismiss all, so only what it can take.
      why: if(dismiss?, do: agent[:why]),
      dismiss?: dismiss?,
      harness: agent.harness,
      runs: agent[:runs],
      count: agent[:waiting] || 0,
      guard_count: agent[:guard_count] || 0,
      ask: if(presence == :waiting, do: agent[:ask]),
      domain: agent.domain,
      project: if(agent[:project] != label, do: agent[:project]),
      project_slug: agent[:project_slug],
      of_project: agent[:of_project],
      pinned?: agent[:pinned] == true,
      pinned_at: agent[:pinned_at],
      starter_name: agent[:starter_name],
      acts?: menu[:tuck] != nil,
      pins?: menu[:pin] != nil,
      thread?: menu[:record] != nil,
      last_active_at: agent[:last_active_at],
      created_at: agent[:created_at],
      heard_at: agent[:heard_at],
      stuck_session: agent[:session_id],
      unread?: agent[:unread_reply?] == true,
      finished_at: if(agent[:unread_reply?] == true, do: agent[:last_active_at]),
      no_answer?: agent[:no_answer?] == true,
      failed?: agent[:failed?] == true,
      owner_last_wrote_at: agent[:owner_last_wrote_at],
      done:
        if(agent[:completed_7d],
          do: %{day: agent[:completed_24h] || 0, week: agent.completed_7d}
        ),
      helpers: for(helper <- agent[:helpers] || [], do: peer_helper(helper, agent)),
      place: places[agent.key] || %{key: peer_key(agent)}
    }
  end

  # The same row a helper here has (`OnticWeb.RailRows.helper_row/1`). It opens its thread on that machine.
  defp peer_helper(helper, agent) do
    Map.merge(helper, %{
      slug: "peer:" <> helper.key,
      path: Remote.thread_path(agent.instance, helper.id),
      mark: agent.mark || :unknown
    })
  end
end
