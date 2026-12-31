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

  require Logger

  alias Ontic.{Instances, Ledger, Messages, Projects, Repo}
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.{Remote, Shown}
  alias Ontic.Projects.{Lead, Project}
  alias Ontic.Watches.Deliver

  @machine ~r/\A[a-z0-9][a-z0-9-]*\z/
  @handle ~r/\A[a-z0-9][a-z0-9-]*\z/
  @max_number 1_000_000_000
  @max_text 200
  @again_ms to_timeout(minute: 10)

  @typedoc """
  `lead` is the conversation's handle on `machine` and `name` what it is called there, both nil
  when not known. `tied` names another machine that holds the same number. `back_from` is the
  machine that led before this one took the lead back. It stays here and is never sent.
  """
  @type t :: %{
          number: pos_integer(),
          machine: String.t(),
          here?: boolean(),
          lead: String.t() | nil,
          name: String.t() | nil,
          at: DateTime.t() | nil,
          tied: String.t() | nil,
          back_from: String.t() | nil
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
  The machine that leads `project` instead of this one, or nil. `to` is its conversation as
  `messages.send` takes it, nil while it is not known here. It comes from the pin alone, so a
  machine that is off or never sent anything still counts, as long as messages can go there.
  """
  @spec elsewhere(Project.t()) ::
          %{machine: String.t(), to: String.t() | nil, name: String.t() | nil} | nil
  def elsewhere(%Project{lead_pin: nil}), do: nil

  def elsewhere(%Project{} = project) do
    with %{here?: false, machine: machine} = pin <- parse(project.lead_pin),
         true <- Messages.linked?(machine) do
      %{machine: machine, to: pin.lead && "#{machine}/#{pin.lead}", name: pin.name}
    else
      _here_none_or_not_linked -> nil
    end
  end

  @doc "The ids of the projects that another machine leads (`elsewhere/1`)."
  @spec led_elsewhere() :: [String.t()]
  def led_elsewhere do
    for project <- Repo.all(from p in Project, where: not is_nil(p.lead_pin)),
        elsewhere(project),
        do: project.id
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
    with {:ok, before} <- with_lead(project, actor),
         {:ok, project} <- take_over(before, actor, parse(heard)) do
      if before.lead_pin != project.lead_pin and parse(project.lead_pin).back_from,
        do: tell_live(project, again(project))

      {:ok, project}
    end
  end

  defp take_over(project, actor, asked) do
    known = Enum.reject([asked | heard(project)], &is_nil/1)

    change(
      project,
      actor,
      "Made #{Instances.name()} the machine of #{project.name}'s PM",
      fn own ->
        top = [own | known] |> Enum.map(&number/1) |> Enum.max()

        if own && own.here? && own.tied == nil && own.number == top &&
             not Enum.any?(known, &(&1.number == top and not &1.here?)),
           do: :same,
           else: %{
             "number" => top + 1,
             "machine" => Instances.name(),
             "at" => DateTime.to_iso8601(DateTime.utc_now()),
             "back_from" => if(own && not own.here?, do: own.machine)
           }
      end
    )
  end

  @doc "What the conversation that leads here again reads, once."
  @spec again(Project.t()) :: String.t()
  def again(project) do
    "This conversation is the PM (lead) of #{project.name} again. The earlier limit is over: you may start " <>
      "work for it on your own."
  end

  defp number(nil), do: 0
  defp number(pin), do: pin.number

  defp with_lead(project, actor) do
    result = if Lead.chat(project) == nil, do: Lead.ensure(actor, project, take: true)
    project = Repo.get!(Project, project.id)

    cond do
      Lead.chat(project) != nil ->
        {:ok, project}

      match?({:error, {:no_allowed_profile, _domain}}, result) ->
        {:error,
         "#{Instances.name()} has no login for #{project.domain} projects, so it cannot run the PM of #{project.name}."}

      true ->
        {:error,
         "#{project.name} has no PM on #{Instances.name()} yet. Make a thread its PM there first."}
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
        {:ok, learned} =
          change(
            project,
            actor,
            "Learned from #{from} where the PM of #{project.name} runs",
            &news(&1, pin, from)
          )

        stand_down(project, learned)
        {:ok, learned}
    end
  end

  # The conversation that led here hears it once, while it has a live session. Nothing starts
  # one, and every later prompt says it too (`Ontic.Context.LeadElsewhere`).
  defp stand_down(before, project) do
    was = parse(before.lead_pin)

    with true <- was == nil or was.here?,
         %{} = there <- elsewhere(project) do
      tell_live(
        project,
        "The PM (lead) of #{project.name} runs on #{there.machine} from now on, not in this conversation. " <>
          "Start nothing for it on your own, and let what runs finish. Your watches and " <>
          "routines stay as they are."
      )
    end

    :ok
  end

  # One message for each number, only to a session that lives.
  defp tell_live(project, text) do
    id = "lead-pin-#{project.id}-#{project.lead_pin["number"]}"

    with %{} = chat <- Lead.chat(project),
         {:error, reason} <- Deliver.if_live(chat.target, text, %{via: "lead.move"}, id),
         do: Logger.warning("#{chat.slug} was not told who leads: #{inspect(reason)}")

    :ok
  end

  defp news(own, pin, from) do
    # A copy that a third machine passes on may name an old conversation.
    pin = if pin.machine == from, do: pin, else: %{pin | lead: nil, name: nil}

    cond do
      own == nil or pin.number > own.number ->
        stored(%{pin | tied: nil, back_from: nil})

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
      "tied" => pin.tied,
      "back_from" => pin.back_from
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
        # Home asks for the handover steps only where the lead is.
        Ontic.Attention.broadcast()
        {:ok, project}

      {:error, {:same, project}} ->
        {:ok, project}
    end
  end

  # What the linked machines last said of it, also of a project that agents have no link for: the
  # number of a lead that the owner takes has to be above every one that counts anywhere.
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

    # The list there can hold projects that only the owner's pages see over this link. Agents here
    # could not write to a lead of those, so none stands down for it. One that the owner shares
    # there is open to them.
    domains = Shown.agents(instance)

    for project <- Projects.list(as: :owner),
        %{machine: ^instance, pin: theirs} = there when theirs != :older <-
          Remote.lead_pins(project),
        project.domain in domains or there.opened?,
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
        lead: handle(pin["lead"]),
        name: text(pin["name"]),
        at: time(pin["at"]),
        tied: text(pin["tied"]),
        back_from: text(pin["back_from"])
      }
    end
  end

  def parse(_none_or_broken), do: nil

  defp handle(value) when is_binary(value) and byte_size(value) <= @max_text,
    do: if(value =~ @handle, do: value)

  defp handle(_none), do: nil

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
