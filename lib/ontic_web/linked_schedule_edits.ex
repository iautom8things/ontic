defmodule OnticWeb.LinkedScheduleEdits do
  @moduledoc """
  Writing a routine of a linked machine from here (ontic.web.shell.req.linked_schedule_edits): what
  the forms offer there, and a save.

  `OnticWeb.Peer.SchedulesController` answers with `offer/2` and `keep/3`, in the domains the link
  serves. `choices/1` and `save/4` ask it from the other side. `OnticWeb.LinkedSchedules` reads.

  A command is a program with the rights of that machine's owner, so only a link that may start work
  there writes one. The values of its environment stay there: a line with a name alone keeps the
  value it has.
  """
  alias Ontic.{CommandRoutines, Instances, Schedules, ThreadGroups}
  alias Ontic.Agents.Icon
  alias Ontic.CommandRoutines.{Environment, Routine}
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Schedules.Schedule
  alias Ontic.Watches.Watch
  alias OnticWeb.{LinkedAsk, LinkedSchedules}

  @path "/peer/v1/operator/schedules"
  @what "agents"
  @domains %{"work" => :work, "personal" => :personal}

  @typedoc """
  What the forms offer for a machine: its agents, whether a command can be written there and else
  `why_not`, and whether a command that no agent hears can be of either domain.
  """
  @type choices :: %{
          name: String.t(),
          agents: [map()],
          default: String.t() | nil,
          why_not: String.t() | nil,
          both_domains?: boolean()
        }

  @typedoc "Why a save was refused, in the shape the contexts give it."
  @type refusal ::
          {:secret, atom(), String.t()}
          | {:refused, String.t()}
          | {:fields, [{atom(), String.t()}]}

  ## The machine that answers

  @doc "What the forms on the linked machine `peer` can offer for this one."
  @spec offer([:work | :personal], String.t()) :: map()
  def offer(domains, peer) do
    agents = shared(domains)
    default = agents |> Enum.map(&elem(&1, 0)) |> Schedules.default_agent()

    %{
      "agents" =>
        for {agent, domain} <- agents do
          mark =
            with %{shape: shape, hue: hue} <- Icon.mark_for(agent), do: %{shape: shape, hue: hue}

          agent
          |> Map.take([:id, :slug, :name])
          |> Map.merge(%{domain: domain, mark: if(is_map(mark), do: mark)})
        end,
      "default" => default && default.id,
      "why_not" => why_not(peer),
      "both_domains" => both?(domains)
    }
  end

  defp why_not(peer) do
    if not Instances.may_start_here?(peer),
      do:
        "#{Instances.name()} lets #{peer} start no work there, so a command is written in its own Ontic."
  end

  defp both?(domains),
    do: length(Enum.uniq(domains)) == 2 and length(Instances.local_domains()) == 2

  # The chat agents a link for `domains` shares, each with its domain, as a watch that wakes one is
  # (`LinkedSchedules.domains/2`).
  defp shared(domains) do
    agents = Enum.filter(Schedules.agents(), &is_nil(&1.archived_at))
    of = ThreadGroups.agent_domains(Enum.map(agents, & &1.id))

    watches =
      for agent <- agents,
          do: %Watch{
            id: agent.id,
            target_type: :agent,
            target_id: agent.id,
            domain: of[agent.id] || :work
          }

    shared = LinkedSchedules.domains(watches, domains)
    for agent <- agents, domain = shared[agent.id], do: {agent, domain}
  end

  @doc """
  Saves a routine for the owner on the linked machine `peer`. `params` name its `kind`, its `id`
  unless it is new, and in `attrs` the fields that change. The answer holds what was `saved` or how
  it was `refused`, for the form.
  """
  @spec keep(map(), [:work | :personal], String.t()) :: {:ok, map()} | {:error, String.t()}
  def keep(%{"kind" => kind, "attrs" => %{} = attrs} = params, domains, peer)
      when kind in ["routine", "command"] do
    opts = [allow_secret: params["allow_secret"] == true]

    with :ok <- may?(kind, peer),
         {:ok, row} <- row(kind, params["id"], domains),
         :ok <- hears?(attrs["agent_id"], domains) do
      kind |> save_here(row, placed(kind, attrs, domains), opts) |> kept()
    end
  end

  def keep(_params, _domains, _peer), do: {:error, "Name a routine, and what to change."}

  defp may?("command", peer), do: if(why = why_not(peer), do: {:error, why}, else: :ok)
  defp may?("routine", _peer), do: :ok

  defp row("routine", nil, _domains), do: {:ok, %Schedule{}}
  defp row("command", nil, _domains), do: {:ok, %Routine{}}

  defp row(kind, id, domains) do
    with {:ok, row, _domain} <- LinkedSchedules.shared(kind, id, domains), do: {:ok, row}
  end

  defp hears?(none, _domains) when none in [nil, ""], do: :ok

  defp hears?(id, domains) do
    if Enum.any?(shared(domains), fn {agent, _domain} -> agent.id == id end),
      do: :ok,
      else: {:error, "That agent is not there any more."}
  end

  # A command that nobody but the owner hears is of the one domain that the link serves. The form
  # over there does not ask for it, and one with an agent takes the agent's.
  defp placed("command", attrs, domains) do
    case Enum.uniq(domains) do
      [only] -> Map.put(attrs, "domain", to_string(only))
      _both -> attrs
    end
  end

  defp placed("routine", attrs, _domains), do: attrs

  defp save_here("routine", %Schedule{id: nil}, attrs, opts),
    do: Schedules.create(attrs, DateTime.utc_now(), opts)

  defp save_here("routine", schedule, attrs, opts),
    do: Schedules.update(schedule, attrs, DateTime.utc_now(), opts)

  defp save_here("command", %Routine{id: nil}, attrs, opts),
    do: CommandRoutines.create(attrs, opts)

  defp save_here("command", routine, attrs, opts),
    do: CommandRoutines.update(routine, with_values(attrs, routine), opts)

  defp with_values(%{"environment" => "" <> _ = text} = attrs, routine) do
    {:ok, pairs} = Environment.parse(routine.environment)
    had = Map.new(pairs)

    lines =
      for line <- String.split(text, ["\r\n", "\n"]) do
        case had do
          %{^line => value} -> "#{line}=#{value}"
          _new -> line
        end
      end

    %{attrs | "environment" => Enum.join(lines, "\n")}
  end

  defp with_values(attrs, _routine), do: attrs

  defp kept({:ok, row}) do
    {:ok, %{"saved" => Map.take(row, [:id, :name, :cron, :enabled, :next_run_at, :inserted_at])}}
  end

  defp kept({:error, {:secret, field, text}}),
    do: {:ok, %{"refused" => %{"field" => field, "secret" => text}}}

  defp kept({:error, {:refused, text}}), do: {:ok, %{"refused" => %{"text" => text}}}

  defp kept({:error, :pick_domain}),
    do: {:ok, %{"refused" => %{"fields" => %{"domain" => "Pick work or personal."}}}}

  defp kept({:error, %Ecto.Changeset{errors: errors}}) do
    fields = for {field, {text, _opts}} <- Enum.reverse(errors), into: %{}, do: {field, text}
    {:ok, %{"refused" => %{"fields" => fields}}}
  end

  ## The machine that asks

  @doc "Every linked machine, with nil when a routine can be written there, else why not."
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines, do: LinkedAsk.machines("schedule_edits", @what, @what)

  @doc "What the forms can offer for the machine `name`, or why nothing."
  @spec choices(String.t()) :: {:ok, choices()} | {:error, String.t()}
  def choices(name) do
    with %{^name => nil} <- Map.new(machines()),
         %{allowed_domains: domains} <- Store.get(name),
         {:ok, body} <- LinkedAsk.get(name, @path <> "/choices") do
      {:ok,
       %{
         name: name,
         agents: for(json <- List.wrap(body["agents"]), agent <- agent(json, domains), do: agent),
         default: text(body["default"]),
         why_not: text(body["why_not"]),
         both_domains?: body["both_domains"] == true and length(domains) == 2
       }}
    else
      %{^name => why} -> {:error, why}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, @what)}
      _gone -> {:error, LinkedAsk.away(name, @what)}
    end
  end

  defp agent(
         %{"id" => "" <> _ = id, "slug" => "" <> _ = slug, "name" => "" <> _ = name} = json,
         domains
       ) do
    domain = @domains[json["domain"]]

    if domain in domains,
      do: [
        %{
          id: id,
          slug: slug,
          name: name,
          mark: Remote.mark_of(json["mark"]) || :unknown,
          domain: domain
        }
      ],
      else: []
  end

  defp agent(_not_whole, _domains), do: []

  @doc """
  Saves a routine or a command on the machine `name`: the `id` there or nil for a new one, and the
  `attrs` that change. It is never sent twice. A refusal is one the form can show at its field.
  """
  @spec save(String.t(), String.t(), {String.t() | nil, map()}, keyword()) ::
          {:ok, struct()} | {:refused, refusal()} | {:error, String.t()}
  def save(name, kind, {id, attrs}, opts \\ []) do
    body = %{
      "kind" => kind,
      "id" => id,
      "action" => "save",
      "attrs" => attrs,
      "allow_secret" => opts[:allow_secret] == true
    }

    # The scan for secrets can take seconds there.
    case LinkedAsk.post(name, @path, body, wait: :long) do
      {:ok, %{"saved" => %{} = saved}} -> {:ok, saved(kind, saved)}
      {:ok, %{"refused" => %{} = refused}} -> {:refused, refused(refused)}
      {:ok, _older} -> {:error, "#{name} runs an older Ontic. Update it there."}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  defp saved(kind, json) do
    fields = [:id, :name, :cron, :enabled, :next_run_at, :inserted_at]
    LinkedAsk.struct_of(if(kind == "command", do: %Routine{}, else: %Schedule{}), json, fields)
  end

  @fields ~w(name prompt agent_id cron delivery script folder environment time_limit_minutes retries
             retry_minutes instruction domain)a

  defp refused(%{"secret" => "" <> _ = text, "field" => field}),
    do: {:secret, field(field) || :name, text}

  defp refused(%{"fields" => %{} = fields}),
    do: {:fields, for({name, "" <> _ = text} <- fields, field = field(name), do: {field, text})}

  defp refused(%{"text" => "" <> _ = text}), do: {:refused, text}
  defp refused(_newer), do: {:refused, "It did not take this. Try it there."}

  defp field(name), do: Enum.find(@fields, &(to_string(&1) == name))

  defp text("" <> _ = text) when text != "", do: text
  defp text(_none), do: nil
end
