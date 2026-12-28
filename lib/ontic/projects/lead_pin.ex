defmodule Ontic.Projects.LeadPin do
  @moduledoc """
  Which machine leads a project, the same on every linked machine that has it
  (ontic.agents.lead_pin, ontic.decision.one_lead).

  A pin names one machine and carries a number that only grows. It is written by the owner's
  tap alone: `take/3` names this machine with the highest number it knows plus one. Every
  other machine copies a higher number (`learn/4`). No clock, no election and no timeout moves
  it. With no pin each machine keeps the lead it has, as with one machine.

  Two machines that were made the lead while apart can hold the same number. Then neither
  gives way, the pin notes the other one as `tied`, and the owner's next tap settles it.

  The pin of this machine never stores its conversation. `read/1` takes it from
  `Ontic.Projects.Lead.chat/2`, so a lead that moves to another thread keeps the number.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Instances, Ledger, Projects, Repo}
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.Remote
  alias Ontic.Projects.{Lead, Project}

  @machine ~r/\A[a-z0-9][a-z0-9-]*\z/
  @max_number 1_000_000_000
  @max_text 200
  @again_ms to_timeout(minute: 10)

  @typedoc """
  `lead` is the conversation's handle on `machine` and `name` what it is called there, both nil
  when not known. `tied` names another machine that holds the same number.
  """
  @type t :: %{
          number: pos_integer(),
          machine: String.t(),
          here?: boolean(),
          lead: String.t() | nil,
          name: String.t() | nil,
          at: DateTime.t() | nil,
          tied: String.t() | nil
        }

  @doc "The project's pin, or nil when no machine was made its lead."
  @spec read(Project.t()) :: t() | nil
  def read(%Project{} = project) do
    case parse(project.lead_pin) do
      %{here?: true} = pin ->
        chat = Lead.chat(project)
        %{pin | lead: chat && chat.slug, name: chat && chat.name}

      pin_or_none ->
        pin_or_none
    end
  end

  @doc """
  The pin as a machine that serves `domains` may know it, or nil. Only the machine it names
  sends the conversation, since a copy may be old.
  """
  @spec wire(Project.t(), [atom()]) :: map() | nil
  def wire(%Project{} = project, domains) do
    with %{} = pin <- parse(project.lead_pin) do
      chat = if pin.here?, do: Lead.chat_for(project, domains)

      %{
        "number" => pin.number,
        "machine" => pin.machine,
        "lead" => chat && chat.slug,
        "name" => chat && chat.name,
        "at" => pin.at,
        "tied" => pin.tied
      }
    end
  end

  @doc """
  Makes this machine the lead of `project`, on the owner's word. A project without a lead gets
  one first. `heard` is the pin another machine sent with the request. When this machine leads
  already and no other one holds the same number, nothing changes.
  """
  @spec take(Project.t(), Ledger.actor(), map() | nil) ::
          {:ok, Project.t()} | {:error, String.t()}
  def take(%Project{} = project, actor \\ :owner, heard \\ nil) do
    with {:ok, project} <- with_lead(project, actor) do
      known = Enum.reject([parse(heard) | heard(project)], &is_nil/1)

      change(project, actor, "Made #{Instances.name()} the lead of #{project.name}", fn own ->
        top = [own | known] |> Enum.map(&number/1) |> Enum.max()

        if own && own.here? && own.tied == nil && own.number == top &&
             not Enum.any?(known, &(&1.number == top and not &1.here?)),
           do: :same,
           else: %{
             "number" => top + 1,
             "machine" => Instances.name(),
             "at" => DateTime.to_iso8601(DateTime.utc_now())
           }
      end)
    end
  end

  defp number(nil), do: 0
  defp number(pin), do: pin.number

  defp with_lead(project, actor) do
    result = if Lead.chat(project) == nil, do: Lead.ensure(actor, project)
    project = Repo.get!(Project, project.id)

    cond do
      Lead.chat(project) != nil ->
        {:ok, project}

      match?({:error, {:no_allowed_profile, _domain}}, result) ->
        {:error,
         "#{Instances.name()} has no login for #{project.domain} projects, so it cannot lead #{project.name}."}

      true ->
        {:error,
         "#{project.name} has no conversation that leads it on #{Instances.name()}. Make a thread its lead there first."}
    end
  end

  @doc """
  Makes this machine the lead when it has one and no machine was ever made it. Setting a
  project up on another machine does this, so that two leads never start as equals.
  """
  @spec first(Project.t(), Ledger.actor()) :: {:ok, Project.t()} | {:error, String.t()}
  def first(%Project{} = project, actor \\ :owner) do
    project = Repo.get!(Project, project.id)

    if project.lead_pin == nil and heard(project) == [] and Lead.chat(project) != nil,
      do: take(project, actor),
      else: {:ok, project}
  end

  @doc """
  Takes over what the machine `from` sent. A higher number is copied. With the same number
  only the machine that the pin names renews its conversation, and another machine is noted
  as tied. Anything else, also what cannot be read, changes nothing.
  """
  @spec learn(Project.t(), map() | nil, String.t(), Ledger.actor()) :: {:ok, Project.t()}
  def learn(project, sent, from, actor \\ {:system, :lead_pin})

  def learn(%Project{} = project, sent, from, actor) do
    case parse(sent) do
      nil ->
        {:ok, project}

      pin ->
        {:ok, _project} =
          change(
            project,
            actor,
            "Learned from #{from} who leads #{project.name}",
            &news(&1, pin, from)
          )
    end
  end

  defp news(own, pin, from) do
    # A copy that a third machine passes on may name an old conversation.
    pin = if pin.machine == from, do: pin, else: %{pin | lead: nil, name: nil}

    cond do
      own == nil or pin.number > own.number ->
        stored(%{pin | tied: nil})

      pin.number < own.number ->
        :same

      pin.machine != own.machine ->
        if own.tied, do: :same, else: stored(%{own | tied: pin.machine})

      from == own.machine and {pin.lead, pin.name} != {own.lead, own.name} ->
        stored(%{own | lead: pin.lead, name: pin.name})

      true ->
        :same
    end
  end

  defp stored(pin) do
    %{
      "number" => pin.number,
      "machine" => pin.machine,
      "lead" => if(not pin.here?, do: pin.lead),
      "name" => if(not pin.here?, do: pin.name),
      "at" => pin.at && DateTime.to_iso8601(pin.at),
      "tied" => pin.tied
    }
  end

  # One writer at a time for each project, and no change in the ledger when nothing changes.
  defp change(project, actor, reason, next) do
    actor
    |> Ledger.transact(
      reason,
      fn _change ->
        Repo.advisory_lock!("project_lead_pin:" <> project.id)
        project = Repo.get!(Project, project.id)

        case next.(parse(project.lead_pin)) do
          :same -> {:error, {:same, project}}
          pin -> project |> Ecto.Changeset.change(lead_pin: pin) |> Repo.update()
        end
      end,
      screen_reason: false
    )
    |> case do
      {:ok, {_change, project}} ->
        # Linked machines and the pages here read it again.
        Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, :lead})
        {:ok, project}

      {:error, {:same, project}} ->
        {:ok, project}
    end
  end

  # What the linked machines last said of it.
  defp heard(project) do
    for %{pin: %{} = sent} <- Remote.lead_pins(project), pin = parse(sent), do: pin
  end

  @doc """
  Agrees with the linked machine `instance` after a snapshot of it: learns its newer pins, and
  sends it the ones it is behind on. `sent` says what went there and when, and each pin goes at
  most once in ten minutes. Answers the new `sent`.

  It calls that machine, so it never runs in the peer's own process.
  """
  @spec sync(String.t(), map()) :: map()
  def sync(instance, sent) do
    now = System.monotonic_time(:millisecond)
    sent = Map.reject(sent, fn {_pin, at} -> now - at >= @again_ms end)

    for project <- Projects.list(as: :owner),
        %{machine: ^instance, pin: theirs} when theirs != :older <- Remote.lead_pins(project),
        reduce: sent do
      sent ->
        {:ok, project} = learn(project, theirs, instance)
        own = wire(project, [project.domain])
        key = own && {project.id, own["number"], own["lead"], own["tied"]}

        if own && behind?(own, parse(theirs)) && not is_map_key(sent, key) do
          _delivered_or_later = Remote.send_lead_pin(instance, project)
          Map.put(sent, key, now)
        else
          sent
        end
    end
  end

  defp behind?(_own, nil), do: true

  defp behind?(own, theirs) do
    cond do
      own["number"] != theirs.number -> own["number"] > theirs.number
      own["machine"] != theirs.machine -> theirs.tied == nil
      own["machine"] != Instances.name() -> false
      true -> {own["lead"], own["name"]} != {theirs.lead, theirs.name}
    end
  end

  @doc "Whether `snapshot` gives a reason to `sync/2`: it knows pins, and one side has one."
  @spec sync?(map()) :: boolean()
  def sync?(%{"leads" => [_ | _] = projects}) do
    pins = for %{"lead_pin" => pin} <- projects, do: pin

    pins != [] and
      (Enum.any?(pins) or
         Repo.exists?(from p in Project, where: is_nil(p.archived_at) and not is_nil(p.lead_pin)))
  end

  def sync?(_older_or_empty), do: false

  @doc "A stored or received pin, or nil when it cannot be read."
  @spec parse(term()) :: t() | nil
  def parse(%{"number" => number, "machine" => machine} = pin)
      when is_integer(number) and number > 0 and number <= @max_number and is_binary(machine) do
    if machine =~ @machine and byte_size(machine) <= @max_text do
      %{
        number: number,
        machine: machine,
        here?: machine == Instances.name(),
        lead: text(pin["lead"]),
        name: text(pin["name"]),
        at: time(pin["at"]),
        tied: text(pin["tied"])
      }
    end
  end

  def parse(_none_or_broken), do: nil

  defp text(value) when is_binary(value) and value != "", do: String.slice(value, 0, @max_text)
  defp text(_none), do: nil

  defp time(%DateTime{} = at), do: at

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil
end
