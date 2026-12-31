defmodule OnticWeb.ProjectLive.Leading do
  @moduledoc """
  Which machine leads the project, on its page (ontic.web.project.req.lead_pick).

  The words come from the project's own pin (`Ontic.Projects.LeadPin`) and from what the
  linked machines last said of theirs. The owner's click makes one machine the lead. A call to
  another machine runs in its own task, one at a time, and nothing here retries.
  """
  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [put_flash: 3, start_async: 3]

  alias Ontic.Fleet.{FactSync, Line, Remote, Store}
  alias Ontic.{Instances, Stamp}
  alias Ontic.Projects.{Lead, LeadPin}
  alias OnticWeb.ProjectLive.FactsLine

  @typedoc """
  What the page draws: sentences, whether Take lead here shows, the machines that can be made
  the lead, those whose Ontic is too old for it, and whether a click is under way.
  """
  @type t :: %{
          says: [String.t()],
          here?: boolean(),
          can: [String.t()],
          older: [String.t()],
          busy?: boolean()
        }

  @doc "Reads what the linked machines last said, from their snapshots."
  def put(socket, project) do
    peers = Store.list()

    away =
      for peer <- peers, Remote.down?(peer), into: %{}, do: {peer.name, Remote.heard_at(peer)}

    # A machine that this one cannot open may still hold the link open from its side.
    {held, gone} = Map.split_with(away, fn {machine, _at} -> Line.open?(machine) end)

    # Where only the other side opens the link (`Instances.connects?/1`), nothing is broken.
    shut = for %{name: name} = peer <- peers, Store.opens?(peer), is_map_key(held, name), do: name

    assign(socket,
      lead_pins: Remote.lead_pins(project, peers),
      lead_away: away,
      lead_gone: gone,
      lead_shut: shut
    )
  end

  @doc """
  The machine that leads `project` instead of this one (`LeadPin.elsewhere/1`), or nil. While two
  were made the lead apart, a lead `agent` here stays the one to open until the owner picks.
  With no lead here, one that a machine has counts without a pick (`Lead.elsewhere/1`).
  """
  @spec elsewhere(map(), map() | nil) :: map() | nil
  def elsewhere(project, nil), do: Lead.elsewhere(project)

  def elsewhere(project, _agent) do
    there = LeadPin.elsewhere(project)
    if there && LeadPin.parse(project.lead_pin).tied, do: nil, else: there
  end

  @doc """
  What `elsewhere/2` found, with the chat of the lead there when this machine can open it now.
  `leads` are the ones linked machines have for the project.
  """
  @spec there(map() | nil, [map()]) ::
          %{machine: String.t(), name: String.t() | nil, path: String.t() | nil} | nil
  def there(nil, _leads), do: nil

  def there(%{machine: machine}, leads) do
    lead = Enum.find(leads, &(&1.instance == machine and not &1.down))
    %{machine: machine, name: lead && lead.name, path: lead && lead.path}
  end

  @doc "What to draw, or nil when no other machine has a lead for the project or a part in its pin."
  @spec read(map(), [map()]) :: t() | nil
  def read(%{project: project, lead_pins: pins, lead_gone: gone, lead_busy: busy}, others) do
    pin = LeadPin.parse(project.lead_pin)
    {older, knows} = Enum.split_with(pins, &(&1.pin == :older))
    older = Enum.map(older, & &1.machine)
    knows = Enum.map(knows, & &1.machine)

    if others != [] or elsewhere?(pin) do
      %{
        says: if(pin || project.lead_agent_id, do: says(pin, knows, gone), else: []),
        here?: if(pin, do: elsewhere?(pin), else: knows != []),
        can: if(pin && !pin.tied, do: knows -- [pin.machine], else: knows),
        older: older,
        busy?: busy
      }
    end
  end

  defp elsewhere?(nil), do: false
  defp elsewhere?(pin), do: not pin.here? or pin.tied != nil

  defp says(nil, [], _gone), do: []
  defp says(nil, _knows, _gone), do: ["Each machine keeps its own PM until you pick one."]

  defp says(%{tied: tied} = pin, _knows, _gone) when tied != nil do
    names = [pin.machine, tied] |> Enum.sort_by(&(&1 != Instances.name())) |> Enum.map(&named/1)

    [
      "#{Enum.join(names, " and ")} were both picked to run the PM while they could not reach each other.",
      "Pick the one that runs it."
    ]
  end

  defp says(pin, _knows, gone) do
    since = if pin.at, do: " since #{Stamp.stamp(pin.at)}"
    ["#{named(pin.machine)} has run the PM#{since}." | gone(gone, pin.machine)]
  end

  defp gone(gone, machine) do
    case gone do
      %{^machine => nil} -> ["It is out of reach."]
      %{^machine => at} -> ["It has been out of reach since #{Stamp.stamp(at)}."]
      _in_reach -> []
    end
  end

  @doc "The machine the PM of `project` runs on, by what the owner picked and the machines said."
  @spec runs_on(map()) :: String.t()
  def runs_on(project) do
    case elsewhere(project, Lead.lead(project)) do
      %{machine: machine} -> machine
      nil -> Instances.name()
    end
  end

  @doc """
  `runs_on/1`, or nil while the owner has to pick: this machine and a linked one each keep a PM
  for the project, or two were picked apart.
  """
  @spec picked(map()) :: String.t() | nil
  def picked(project) do
    open? =
      case LeadPin.parse(project.lead_pin) do
        nil -> project.lead_agent_id != nil and Remote.of_project(project).leads != []
        pin -> pin.tied != nil
      end

    if not open?, do: runs_on(project)
  end

  @doc "The machines Edit project offers for the PM, today's first, or none when there is one only."
  @spec machines(map(), map()) :: [String.t()]
  def machines(project, %{lead_pins: pins, lead_away: away}) do
    others =
      for %{machine: m, pin: pin} when pin != :older <- pins, not is_map_key(away, m), do: m

    case Enum.uniq([runs_on(project), Instances.name() | others]) do
      [_only] -> []
      machines -> machines
    end
  end

  defp named(machine), do: if(machine == Instances.name(), do: "This machine", else: machine)

  @doc "One click on Take lead here. The linked machines are told at once, and else by their next snapshot."
  def take(%{assigns: %{lead_busy: true}} = socket), do: socket

  def take(%{assigns: %{project: project}} = socket) do
    case LeadPin.take(project) do
      {:ok, project} ->
        # The facts follow the PM. Nothing here waits for them.
        FactSync.soon()
        socket |> FactsLine.await(was_on(socket)) |> assign(project: project) |> tell(nil)

      {:error, why} ->
        put_flash(socket, :error, why)
    end
  end

  defp was_on(%{assigns: %{led_there: %{machine: machine}}}), do: machine
  defp was_on(_here), do: nil

  @doc "One click on Make NAME the lead. Only a machine the page offers it for is called."
  def give(%{assigns: %{project: project} = assigns} = socket, machine, others) do
    with %{busy?: false, can: can} <- read(assigns, others),
         true <- machine in can and not is_map_key(assigns.lead_away, machine) do
      socket
      |> assign(lead_busy: true)
      |> start_async({:make_lead, machine}, fn -> Remote.take_lead(machine, project) end)
    else
      _not_offered -> socket
    end
  end

  @doc "Keeps the answer of the machine that was made the lead."
  def given(socket, machine, {:ok, {:ok, project}}) do
    # The run that brings its facts was asked for after its answer, so one that ended before
    # is another one.
    socket
    |> FactsLine.await(machine)
    |> FactsLine.put(project)
    |> assign(project: project, lead_busy: false)
    |> tell(machine)
  end

  def given(socket, machine, result) do
    reason = with {:ok, {:error, reason}} <- result, do: reason
    socket |> assign(lead_busy: false) |> put_flash(:error, failed(reason, machine))
  end

  @doc "Why `machine` did not take the PM."
  def failed({:refused, why}, _machine), do: why
  def failed(:updating, machine), do: "Update Ontic on #{machine} to run the PM there."

  def failed(:timeout, machine),
    do: "#{machine} did not answer in time. It may have worked. A second click is safe."

  def failed(_offline, machine), do: "#{machine} is offline. Check its connection."

  # A machine that misses this hears of it after its next snapshot (`LeadPin.sync/2`).
  defp tell(%{assigns: %{project: project, lead_pins: pins, lead_away: away}} = socket, except) do
    for %{machine: machine, pin: pin} <- pins,
        pin != :older and machine != except and not is_map_key(away, machine),
        reduce: socket do
      socket ->
        start_async(socket, {:tell_lead, machine}, fn ->
          Remote.send_lead_pin(machine, project)
        end)
    end
  end
end
