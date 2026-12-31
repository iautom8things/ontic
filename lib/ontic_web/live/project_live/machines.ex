defmodule OnticWeb.ProjectLive.Machines do
  @moduledoc """
  The machines of a project on its page, and what each one offers
  (ontic.web.project.req.machine_strip).

  `read/1` puts together what `OnticWeb.ProjectLive.Leading` knows of the PM's host, the PMs
  that linked machines have and the offers of `OnticWeb.ProjectLive.SetUp`. It asks nobody. An
  action that a machine cannot take now is not in its row.
  """
  alias Ontic.Agents.Presence
  alias Ontic.{Instances, Stamp}
  alias Ontic.Projects.LeadPin
  alias Ontic.Threads.Host
  alias OnticWeb.ProjectLive.{Leading, SetUp}

  @typedoc "One machine that has the project, or that was picked to host its PM."
  @type machine :: %{
          key: String.t(),
          name: String.t(),
          here?: boolean(),
          host?: boolean(),
          tied?: boolean(),
          down?: boolean(),
          state: String.t() | nil,
          pm: map() | nil,
          chat: String.t() | nil,
          thread?: boolean(),
          make?: boolean(),
          older?: boolean()
        }

  @typedoc "A login of this machine that a new thread can start with."
  @type login :: %{
          harness: atom(),
          profile: String.t(),
          account: String.t() | nil,
          domain: Ontic.Domains.domain()
        }

  @typedoc """
  What New thread does: its first half starts on `main`, or opens the list when that is nil,
  with `why` when the host cannot take one. `others` are the machines of the list, `logins` those
  of this machine when more than one fits the project's domain, and `tag` names the machine
  when there is more than one to choose or the PM is not here.
  """
  @type new_thread :: %{
          main: machine() | nil,
          tag: String.t() | nil,
          others: [machine()],
          logins: [login()],
          why: String.t() | nil
        }

  @type t :: %{
          pm: String.t() | nil,
          says: String.t(),
          there: map() | nil,
          machines: [machine()],
          places: [map()],
          notice: %{kind: :tied | :gone | :pick, text: String.t(), hosts: [machine()]} | nil,
          new_thread: new_thread() | nil,
          busy?: boolean(),
          starting: [String.t()]
        }

  @doc "What the page draws, from its own assigns."
  @spec read(map()) :: t()
  def read(%{project: project, lead: lead, lead_chat: chat} = assigns) do
    archived? = project.archived_at != nil
    leads = if archived?, do: [], else: SetUp.leads(assigns)
    leading = if !archived?, do: Leading.read(assigns, leads)
    there = Leading.there(assigns.led_there, SetUp.leads(assigns))

    known = %{
      pin: LeadPin.parse(project.lead_pin),
      leading: leading,
      there: there,
      lead: lead,
      gone: assigns.lead_gone,
      shut: assigns.lead_shut
    }

    machines =
      (Enum.map(leads, &linked(&1, known)) ++ unheard(leads, known))
      |> Enum.sort_by(& &1.name)
      |> Kernel.++([here(assigns, known)])

    places = if archived?, do: [], else: SetUp.rows(assigns)

    %{
      pm: (there && there.name) || (chat && chat.name) || (lead && lead.name) || first_pm(leads),
      says: says(machines, known),
      there: there,
      machines: if(places == [] and match?([_only], machines), do: [], else: machines),
      places: places,
      notice: if(!archived?, do: notice(machines, known, chat)),
      new_thread:
        new_thread(machines, logins(assigns), !Host.picked_here?(project) && assigns.lead_host),
      busy?: leading != nil and leading.busy?,
      starting: Enum.to_list(assigns.starting)
    }
  end

  ## The rows

  defp linked(lead, %{leading: leading, there: there} = known) do
    host? = there != nil and there.machine == lead.instance

    %{
      key: lead.key,
      name: lead.instance,
      here?: false,
      host?: host?,
      tied?: tied?(known, lead.instance),
      down?: lead.down,
      state: if(lead.down, do: "Offline", else: lead.presence && Presence.word(lead.presence)),
      pm: lead,
      chat: if(!there || there.path != lead.path, do: lead.path),
      # An older Ontic does not say what the project is called there.
      thread?: lead.project_slug != nil and not lead.down,
      make?: leading != nil and not host? and not lead.down and lead.instance in leading.can,
      older?: leading != nil and lead.instance in leading.older
    }
  end

  # A machine that was picked and whose PM nobody has named here.
  defp unheard(leads, %{pin: pin, gone: gone} = known) when pin != nil do
    heard = [Instances.name() | Enum.map(leads, & &1.instance)]

    for name <- Enum.uniq([pin.machine, pin.tied]), name not in [nil | heard] do
      %{
        key: name,
        name: name,
        here?: false,
        host?: pin.tied == nil,
        tied?: tied?(known, name),
        down?: is_map_key(gone, name),
        state: if(is_map_key(gone, name), do: "Offline"),
        pm: nil,
        chat: nil,
        thread?: false,
        make?: false,
        older?: false
      }
    end
  end

  defp unheard(_leads, _no_pin), do: []

  defp here(%{lead: lead} = assigns, %{leading: leading} = known) do
    name = Instances.name()
    alone? = leading == nil or leading.says == []
    pinned? = match?(%{here?: true, tied: nil}, known.pin)
    host? = known.there == nil and lead != nil and (pinned? or alone?)
    row = host? && row(assigns)

    %{
      key: "here",
      name: name,
      here?: true,
      host?: host?,
      tied?: tied?(known, name),
      down?: false,
      state: if(row, do: Presence.word(row.presence), else: "This machine"),
      pm: lead && %{mark: Ontic.Agents.Icon.mark_for(lead), presence: row && row.presence},
      chat: nil,
      thread?: lead != nil,
      make?: leading != nil and leading.here?,
      older?: false
    }
  end

  # The PM's chat as the sidebar has it, for its state.
  defp row(%{lead_chat: %{slug: slug}} = assigns) do
    assigns[:threads]
    |> Kernel.||(%{})
    |> Map.values()
    |> List.flatten()
    |> Enum.find(&match?(%{slug: ^slug, presence: _}, &1))
  end

  defp row(_no_chat), do: nil

  defp tied?(%{pin: %{tied: tied, machine: machine}}, name) when tied != nil,
    do: name in [machine, tied]

  defp tied?(_known, _name), do: false

  defp first_pm([lead | _rest]), do: lead.name
  defp first_pm([]), do: nil

  ## The words

  defp says(machines, %{pin: pin, leading: leading} = known) do
    host = Enum.find(machines, & &1.host?)

    cond do
      Enum.any?(machines, & &1.tied?) ->
        "Two machines were picked to run it"

      host ->
        since = if pin && pin.at, do: " since #{Stamp.stamp(pin.at)}"
        place = if host.here?, do: "this machine", else: host.name
        on = "on #{place}#{since}"
        state = if host.state != "This machine", do: host.state
        if state, do: "#{state} · #{on}", else: "On #{place}#{since}"

      leading != nil and leading.says != [] ->
        Enum.join(leading.says, " ")

      known.lead != nil or Enum.any?(machines, & &1.pm) ->
        ""

      true ->
        "Chat makes one."
    end
  end

  defp notice(machines, %{leading: leading, there: there, lead: lead} = known, chat) do
    host = Enum.find(machines, & &1.host?)
    here = List.last(machines)

    cond do
      Enum.any?(machines, & &1.tied?) ->
        %{
          kind: :tied,
          text: Enum.join(leading.says, " ") <> " The other keeps its chats.",
          hosts: Enum.filter(machines, &(&1.tied? and &1.make?))
        }

      host && !host.here? && is_map_key(known.gone, host.name) ->
        since = if at = known.gone[host.name], do: " since #{Stamp.stamp(at)}"

        gone("#{host.name} has been out of reach#{since}.", here)

      host && host.name in known.shut ->
        gone("This machine cannot open #{host.name}, but #{host.name} still reaches it.", here)

      lead != nil and chat == nil and there == nil ->
        %{
          kind: :pick,
          text:
            "It has no PM here yet. Open the thread that should be it, then More, and pick Make this thread the PM.",
          hosts: []
        }

      true ->
        nil
    end
  end

  defp gone(text, %{make?: true} = here),
    do: %{kind: :gone, text: text <> " This machine can take over.", hosts: [here]}

  defp gone(text, _here), do: %{kind: :gone, text: text, hosts: []}

  ## New thread

  defp new_thread(machines, logins, saved) do
    host = Enum.find(machines, & &1.host?)
    here = List.last(machines)
    # With no host picked, the PM here is the one that Chat opens. The Host saved for that agent
    # comes before this machine while it can take a thread (ontic.agents.host).
    saved = Enum.find(machines, &(&1.name == saved and &1.thread?))
    first = host_picked(host) || saved || host || if(here.thread?, do: here)
    main = if first && first.thread?, do: first
    others = Enum.filter(machines, &(&1.thread? and &1 != main))

    if main || others != [] do
      %{
        main: main,
        tag: if(first && (others != [] or not first.here?), do: first.name),
        others: others,
        logins: if(here.thread?, do: logins, else: []),
        why: if(is_nil(main) and first, do: cannot(first))
      }
    end
  end

  # This machine is the PM's own place also when nobody picked it.
  defp host_picked(%{here?: false} = host), do: host
  defp host_picked(_here_or_none), do: nil

  # Every login of this machine, those of the project's domain first. With one of those there is
  # nothing to choose. The thread's own menu still switches to any other.
  defp logins(%{project: %{domain: domain}, logins: {pairs, domains}}) do
    {fit, apart} =
      pairs
      |> Enum.map(&Map.put(&1, :domain, Map.get(domains, {&1.harness, &1.profile}, :work)))
      |> Enum.split_with(&(&1.domain == domain))

    if match?([_, _ | _], fit), do: fit ++ apart, else: []
  end

  defp cannot(%{down?: true, name: name}),
    do: "#{name} is out of reach. Start it on another machine."

  defp cannot(%{name: name}),
    do: "#{name} has an older Ontic, so no thread can start there from here."
end
