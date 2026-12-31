defmodule OnticWeb.SubscribeSheet do
  @moduledoc """
  The drawer that subscribes an agent to events of a connected login
  (ontic.web.shell.req.subscribe_sheet). /watches shows it.

  The parent gives `sources`, the logins it may offer, at least one. One of this machine that is
  off is turned on with the subscription. The component
  answers with `{:subscribe_sheet, :closed | {:subscribed, text}}`. What there is to choose from
  comes from the service, so it loads after the drawer is open, and a list that is empty or
  misses a name leaves a field to type one. The agent can be one of a linked machine, which then
  keeps the subscription (ontic.events.linked). A login of a linked machine wakes an agent here or
  one of its own.

  With `changing`, a row of the page, it changes that subscription instead: its filter, a time
  without messages and a time at which it ends. The login and the agent stay. One of a linked
  machine is changed there.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.ScheduleComponents, only: [agent_pick: 1]

  alias Ontic.{Events, Schedules, Stamp, ThreadGroups}
  alias Ontic.Agents.Icon
  alias Ontic.Events.Filter
  alias Ontic.Fleet.Remote
  alias OnticWeb.{LinkedLogins, LinkedSubscriptions}
  alias OnticWeb.Components.EventComponents
  alias Phoenix.LiveView.AsyncResult

  @id "subscribe-sheet"
  @typed ~w(text_any subjects actors)
  @nothing %{
    "kinds" => [],
    "resources" => [],
    "more_resources" => "",
    "text_any" => "",
    "subjects" => "",
    "actors" => "",
    "crossing" => "",
    "mute" => "",
    "ends" => ""
  }
  @hour 3600
  # From so many names on, a field narrows the list.
  @many 10

  @doc "The component's id. A page shows one at a time."
  @spec id() :: String.t()
  def id, do: @id

  @impl Phoenix.LiveComponent
  def update(%{changing: _row}, %{assigns: %{source: _open}} = socket), do: {:ok, socket}

  def update(%{changing: %{subscription: %{source: source} = s} = row, id: id}, socket) do
    {:ok,
     socket
     |> assign(id: id, changing: row, sources: [source], away: [], all: [], silent: %{})
     |> assign(refusal: nil, saving?: false)
     |> pick(source)
     |> assign(params: spoken(s.filter))}
  end

  def update(%{sources: sources, away: away}, %{assigns: %{source: _open}} = socket),
    do: {:ok, socket |> assign(sources: sources, away: away) |> turned_on()}

  def update(%{sources: [first | _] = sources, id: id} = assigns, socket) do
    {:ok,
     socket
     |> assign(
       id: id,
       changing: nil,
       away: assigns[:away] || [],
       sources: sources,
       all: agents() ++ linked_agents(),
       # Which linked machines cannot wake an agent of theirs with a login of theirs, and why.
       silent: Map.new(LinkedLogins.machines("agents")),
       refusal: nil,
       saving?: false
     )
     |> pick(first)}
  end

  # A login that was off has its own id once it is on.
  defp turned_on(%{assigns: %{source: source, sources: sources}} = socket) do
    if now = Enum.find(sources, &(&1.connected and login(&1) == login(source))),
      do: assign(socket, source: now),
      else: socket
  end

  defp login(source), do: Map.take(source, [:machine, :provider, :workspace, :login, :domain])
  defp off?(source), do: source.machine == "" and not source.connected

  # A filter as the fields hold it. The places move to the list once it is read.
  defp spoken(filter) do
    {direct, places} = Enum.split_with(filter["resources"] || [], &(&1 == Filter.direct()))

    @nothing
    |> Map.merge(Map.new(@typed, &{&1, Enum.join(filter[&1] || [], ", ")}))
    |> Map.merge(%{
      "kinds" => filter["kinds"] || [],
      "resources" => direct,
      "more_resources" => Enum.join(places, ", ")
    })
  end

  defp listed(params, names) do
    {known, others} = params["more_resources"] |> texts() |> Enum.split_with(&(&1 in names))
    more = Enum.join(others, ", ")
    %{params | "resources" => Enum.uniq(params["resources"] ++ known), "more_resources" => more}
  end

  # The agents of the login's domain, then for a work login the personal ones of this machine,
  # when it serves both. An agent of a linked machine hears a login of this one or of its own.
  defp pick(%{assigns: %{silent: silent}} = socket, source) do
    {own, others} = Enum.split_with(socket.assigns.all, &(&1.serves == source.domain))
    own = Enum.filter(own, &hears?(&1, source.machine, silent))
    crossing? = source.domain == :work and Events.crossable?(source.machine)
    others = for a <- others, crossing?, not is_map_key(a, :there), do: %{a | domain: a.serves}
    agents = own ++ others

    default = Enum.find(own, & &1.default?) || List.first(own)

    socket
    |> assign(
      source: source,
      agents: agents,
      agent_id: (default && default.id) || "",
      params: @nothing,
      find: "",
      refusal: nil,
      choices: AsyncResult.loading()
    )
    |> ask_choices(source)
  end

  defp hears?(%{there: {machine, _slug}}, at, silent),
    do: at == "" or (at == machine and silent[machine] == nil)

  defp hears?(_agent_here, _at, _silent), do: true

  # The source of a linked machine's row is as that machine names it, with "" for itself.
  defp ask_choices(%{assigns: %{changing: changing}} = socket, source) do
    at =
      case {changing, source} do
        {%{instance: name}, %{machine: ""}} -> %{source | machine: name}
        _of_here -> source
      end

    start_async(socket, {:choices, login(source)}, fn -> LinkedLogins.choices(at) end)
  end

  defp chosen(socket, answer) do
    choices =
      case answer do
        {:ok, choices} -> AsyncResult.ok(choices)
        {:exit, why} -> AsyncResult.failed(socket.assigns.choices, why)
      end

    params =
      if socket.assigns.changing && choices.ok?,
        do: listed(socket.assigns.params, choices.result.resources),
        else: socket.assigns.params

    assign(socket, choices: choices, params: params)
  end

  defp agents do
    agents = Enum.filter(Schedules.agents(), &is_nil(&1.archived_at))
    default = Schedules.default_agent(agents)
    domains = ThreadGroups.agent_domains(Enum.map(agents, & &1.id))

    for agent <- agents do
      %{
        id: agent.id,
        slug: agent.slug,
        name: agent.name,
        mark: Icon.mark_for(agent),
        domain: nil,
        serves: domains[agent.id] || :work,
        default?: default != nil and agent.id == default.id
      }
    end
  end

  # The chats and threads in the lists of linked machines that are there now.
  defp linked_agents do
    for %{down: false, open: true, ref: nil, instance: machine} = agent <- Remote.agents() do
      %{
        id: agent.key,
        slug: "#{machine}-#{agent.slug}",
        name: "#{agent.name}, on #{machine}",
        mark: agent.mark || :remote,
        domain: nil,
        serves: agent.domain,
        default?: false,
        there: {machine, agent.slug}
      }
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async({:choices, of}, answer, socket) do
    if of == login(socket.assigns.source),
      do: {:noreply, chosen(socket, answer)},
      # Of the login they picked before.
      else: {:noreply, socket}
  end

  def handle_async(:subscribe, {:ok, {:ok, now}}, %{assigns: %{changing: %{} = row}} = socket) do
    was = row.subscription
    words = EventComponents.headline(%{subscription: %{now | source: was.source}})

    text =
      if now.filter == was.filter,
        do: "Changed #{words}.",
        else: "Changed to #{words}. Only what happens from now on counts."

    send(self(), {:subscribe_sheet, {:subscribed, text}})
    {:noreply, socket}
  end

  def handle_async(:subscribe, {:ok, {:ok, subscription}}, socket) do
    row = %{subscription: %{subscription | source: socket.assigns.source}}
    name = agent(socket.assigns).name

    text =
      if subscription.status == :paused,
        do: "#{name} has this subscription already, and it is paused.",
        else: "Subscribed #{name} to #{EventComponents.headline(row)}."

    send(self(), {:subscribe_sheet, {:subscribed, text}})
    {:noreply, socket}
  end

  def handle_async(:subscribe, {:ok, :ok}, socket) do
    %{there: {machine, _slug}, name: name} = agent(socket.assigns)

    send(
      self(),
      {:subscribe_sheet,
       {:subscribed, "Subscribed #{name}. It stands with the watches of #{machine}."}}
    )

    {:noreply, socket}
  end

  def handle_async(:subscribe, {:ok, {:error, why}}, socket) do
    why = if is_binary(why), do: why, else: refused(why, agent(socket.assigns))
    {:noreply, assign(socket, saving?: false, refusal: why)}
  end

  def handle_async(:subscribe, {:exit, _why}, socket),
    do: {:noreply, assign(socket, saving?: false, refusal: "This did not work. Try it again.")}

  @impl Phoenix.LiveComponent
  def handle_event("validate", %{"subscribe" => params}, socket) do
    case Enum.find(socket.assigns.sources, &(&1.id == params["source_id"])) do
      %{id: id} = source when id != socket.assigns.source.id -> {:noreply, pick(socket, source)}
      _same -> {:noreply, assign(socket, params: read(params), refusal: nil)}
    end
  end

  def handle_event("find", %{"find" => typed}, socket),
    do: {:noreply, assign(socket, find: typed)}

  def handle_event("pick_agent", %{"agent_id" => id}, socket),
    do:
      {:noreply,
       socket |> assign(agent_id: id, refusal: nil) |> update(:params, &%{&1 | "crossing" => ""})}

  def handle_event("close", _params, socket) do
    send(self(), {:subscribe_sheet, :closed})
    {:noreply, socket}
  end

  def handle_event("save", _params, %{assigns: %{saving?: true}} = socket), do: {:noreply, socket}

  def handle_event("save", params, %{assigns: %{changing: %{} = row}} = socket) do
    socket = assign(socket, params: read(params["subscribe"] || %{}))
    %{target_type: type, target_id: target_id, id: id, source: source} = row.subscription
    wanted = filter(socket.assigns)

    # A field with nothing in it goes, which `Ontic.Events.update/4` reads from an empty list.
    changes =
      %{filter: Map.new(Events.fields(source), &{&1, wanted[&1] || []})}
      |> Map.merge(in_hours(socket.assigns.params["mute"], :muted_until))
      |> Map.merge(in_hours(socket.assigns.params["ends"], :expires_at))

    {:noreply,
     socket
     |> assign(saving?: true, refusal: nil)
     |> start_async(:subscribe, fn ->
       if row[:instance],
         do: change_there(row, changes),
         else: Events.update({type, target_id}, :owner, id, changes)
     end)}
  end

  def handle_event("save", params, socket) do
    socket = assign(socket, params: read(params["subscribe"] || %{}))
    source = socket.assigns.source

    agent = agent(socket.assigns)

    cond do
      agent == nil ->
        {:noreply, assign(socket, refusal: "Pick the agent that these events wake.")}

      crosses?(agent, source) and socket.assigns.params["crossing"] != "true" ->
        {:noreply,
         assign(socket, refusal: "Confirm that work messages will reach a personal agent.")}

      true ->
        subscribe(socket, agent)
    end
  end

  defp change_there(row, changes) do
    with {:ok, filter} <- LinkedSubscriptions.change(row, changes),
         do: {:ok, %{row.subscription | filter: filter}}
  end

  # The owner, warned, wants work to reach a personal agent.
  defp crosses?(nil, _source), do: false
  defp crosses?(agent, source), do: agent.serves != source.domain

  defp subscribe(%{assigns: %{source: source, agent_id: agent_id}} = socket, agent) do
    wish = %{
      "provider" => source.provider,
      "workspace" => source.workspace,
      "login" => Events.Linked.login(source),
      "machine" => source.machine,
      "crossing" => crosses?(agent, source),
      "filter" => filter(socket.assigns)
    }

    {:noreply,
     socket
     |> assign(saving?: true, refusal: nil)
     |> start_async(:subscribe, fn ->
       Events.turn_on(source)

       case agent do
         %{there: {machine, slug}} -> Remote.subscribe(machine, slug, source, wish["filter"])
         _here -> Events.subscribe({:agent, agent_id}, :owner, wish)
       end
     end)}
  end

  defp in_hours(typed, field) do
    case Integer.parse(typed) do
      {0, ""} -> %{field => nil}
      {hours, ""} -> %{field => DateTime.add(DateTime.utc_now(), hours * @hour)}
      _as_it_is -> %{}
    end
  end

  defp refused({:refused, why}, _agent), do: why

  defp refused(:updating, %{there: {machine, _slug}}),
    do: "#{machine} runs an older Ontic. Update it there, then try again."

  defp refused(_offline_or_timeout, %{there: {machine, _slug}}),
    do: "#{machine} did not answer. Look there before you try again."

  defp read(params) do
    Map.new(@nothing, fn
      {field, []} -> {field, params[field] |> List.wrap() |> Enum.reject(&(&1 == ""))}
      {field, ""} -> {field, params[field] || ""}
    end)
  end

  defp filter(%{params: params}) do
    typed = Map.new(@typed, &{&1, texts(params[&1])})
    resources = Enum.uniq(params["resources"] ++ texts(params["more_resources"]))

    typed
    |> Map.merge(%{"kinds" => params["kinds"], "resources" => resources})
    |> Map.reject(fn {_field, values} -> values == [] end)
  end

  defp texts(typed),
    do: typed |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp agent(%{agents: agents, agent_id: id}), do: Enum.find(agents, &(&1.id == id))

  defp source_words(source),
    do: "#{EventComponents.service(source)}, #{source.workspace}, as #{source.login}"

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        agent: agent(assigns),
        headline:
          EventComponents.headline(%{
            subscription: %{filter: filter(assigns), source: assigns.source}
          })
      )

    ~H"""
    <div id={@id <> "-box"}>
      <.sheet
        id={@id}
        close={JS.push("close", target: @myself)}
        desk={:drawer}
        detents={[:large]}
        pad={false}
        role="dialog"
        aria-labelledby="subscribe-title"
      >
        <.form
          for={to_form(@params, as: :subscribe)}
          id="subscribe-form"
          phx-change="validate"
          phx-submit="save"
          phx-target={@myself}
          class="flex min-h-0 flex-1 flex-col"
        >
          <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
            <h2 id="subscribe-title" class="min-w-0 flex-1 text-body font-semibold text-ink">
              {if @changing, do: "Change subscription", else: "New subscription"}
            </h2>
            <.icon_button
              id="subscribe-close"
              icon="hero-x-mark"
              label="Close"
              phx-click="close"
              phx-target={@myself}
              class="-my-2 -mr-2"
            />
          </header>
          <div class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-5 overflow-y-auto overscroll-contain px-4 pt-4 pb-6">
            <div class="grid min-w-0 gap-1.5">
              <.picker
                :if={length(@sources) > 1}
                id="subscribe-source"
                name="subscribe[source_id]"
                value={@source.id}
                label="Service"
                options={Enum.map(@sources, &{source_words(&1), &1.id})}
                class={nil}
              />
              <span :if={length(@sources) == 1} class="text-meta font-semibold text-ink-2">
                Service
              </span>
              <p class="flex min-w-0 flex-wrap items-center gap-2 text-body-sm text-ink">
                <span :if={length(@sources) == 1} id="subscribe-source" class="min-w-0 wrap-anywhere">
                  {source_words(@source)}
                </span>
                <.domain_tag domain={@source.domain} />
              </p>
            </div>

            <p :if={!@changing and off?(@source)} id="subscribe-off" class="text-meta text-graphite">
              Ontic does not read this login yet. Subscribe turns it on.
            </p>
            <p :for={why <- @away} class="text-meta text-graphite wrap-anywhere">{why}</p>

            <p :if={@changing} class="text-body-sm text-ink wrap-anywhere">
              Wakes {@changing.title}{if @changing[:instance], do: ", on #{@changing.instance}"}
            </p>
            <div :if={!@changing} class="grid min-w-0 gap-1.5">
              <span class="text-meta font-semibold text-ink-2">Agent to wake</span>
              <.agent_pick
                :if={@agents != []}
                id="subscribe-agent"
                label="Wake"
                agents={@agents}
                value={@agent_id}
                target={@myself}
              />
              <p :if={@agents == []} id="subscribe-no-agent" class="text-body-sm text-graphite">
                No agent works in this domain yet.
              </p>
              <p
                :if={why = @silent[@source.machine]}
                id="subscribe-agents-there"
                class="text-meta text-graphite wrap-anywhere"
              >
                {why}
              </p>
            </div>

            <div
              :if={crosses?(@agent, @source)}
              id="subscribe-crossing"
              class="grid min-w-0 gap-2 rounded-xl border border-line bg-well p-3"
            >
              <p class="text-body-sm text-ink">
                Work messages will reach a personal agent. What {@agent.name} hears goes to the
                service its login runs on and stays in its personal conversation on this machine.
              </p>
              <.choice_list id="subscribe-crossing-confirm" multiple>
                <.radio_card
                  id="subscribe-crossing-yes"
                  name="subscribe[crossing]"
                  value="true"
                  label="Let work messages reach it"
                  checked={@params["crossing"] == "true"}
                  multiple
                  in_list
                />
              </.choice_list>
            </div>

            <.async_result :let={choices} assign={@choices}>
              <:loading>
                <p
                  id="subscribe-loading"
                  class="flex items-center gap-2 text-body-sm text-graphite"
                >
                  <.spinner /> Asking {EventComponents.service(@source)} what there is
                </p>
              </:loading>
              <:failed>
                <p id="subscribe-choices-failed" class="text-body-sm text-graphite">
                  Could not read what there is to choose from. Without a filter the agent hears everything.
                </p>
              </:failed>
              <.filters choices={choices} params={@params} source={@source} find={@find} />
            </.async_result>
            <.times :if={@changing} s={@changing.subscription} params={@params} />

            <p id="subscribe-headline" class="text-body-sm text-ink-2 wrap-anywhere">
              Listens for:
              <span class="font-semibold text-ink">{@headline}</span><span :if={@agent}>, and wakes {@agent.name}, {if @agent.serves == :work, do: "Work", else: "Personal"}</span>
            </p>
            <.refusal :if={@refusal} id="subscribe-refusal">{@refusal}</.refusal>
          </div>
          <footer class="flex shrink-0 items-center justify-end gap-2 border-t border-line px-4 pt-3 pb-safe-sheet">
            <.button
              id="subscribe-cancel"
              type="button"
              intent={:tertiary}
              phx-click="close"
              phx-target={@myself}
            >
              Cancel
            </.button>
            <.button
              :if={@agents != [] or @changing}
              id="subscribe-save"
              type="submit"
              intent={:primary}
              disabled={@saving?}
            >
              {cond do
                @changing && @saving? -> "Saving"
                @changing -> "Save"
                @saving? -> "Subscribing"
                true -> "Subscribe"
              end}
            </.button>
          </footer>
        </.form>
        <%!-- Its field stands among the filters. Enter there must not subscribe. --%>
        <form id="subscribe-find-form" phx-change="find" phx-submit="find" phx-target={@myself}>
        </form>
      </.sheet>
    </div>
    """
  end

  attr :s, :any, required: true
  attr :params, :map, required: true

  defp times(assigns) do
    now = DateTime.utc_now()
    muted = if Events.muted?(assigns.s), do: Stamp.at(assigns.s.muted_until, now)
    ends = if assigns.s.expires_at, do: Stamp.stamp(assigns.s.expires_at, now)

    assigns =
      assign(assigns,
        mute:
          kept("Until #{muted}", "Not muted", muted) ++
            [
              {"For 1 hour", "1"},
              {"For 8 hours", "8"},
              {"For a day", "24"},
              {"For a week", "168"}
            ],
        ends:
          kept(ends, "Never", ends) ++
            [{"In a day", "24"}, {"In a week", "168"}, {"In 30 days", "720"}]
      )

    ~H"""
    <.picker
      id="subscribe-mute"
      name="subscribe[mute]"
      value={@params["mute"]}
      label="Mute"
      options={@mute}
      class={nil}
    />
    <.picker
      id="subscribe-ends"
      name="subscribe[ends]"
      value={@params["ends"]}
      label="Ends"
      options={@ends}
      class={nil}
    />
    """
  end

  # What it is now comes first and changes nothing.
  defp kept(_now, none, nil), do: [{none, ""}]
  defp kept(now, none, _set), do: [{now, ""}, {none, "0"}]

  attr :choices, :map, required: true
  attr :params, :map, required: true
  attr :source, :any, required: true
  attr :find, :string, required: true

  defp filters(assigns) do
    %{choices: %{resources: names}, params: %{"resources" => picked}} = assigns
    found = found(names, assigns.find)

    assigns =
      assign(assigns,
        many?: length(names) > @many,
        found: length(found),
        # One that is picked stays, since the form sends what it shows.
        shown:
          for({name, i} <- Enum.with_index(names), name in found or name in picked, do: {name, i})
      )

    ~H"""
    <fieldset :if={@choices.kinds != []} class="grid min-w-0 gap-1.5">
      <legend class="mb-1.5 text-meta font-semibold text-ink-2">What happened</legend>
      <.choice_list id="subscribe-kinds" multiple>
        <.radio_card
          :for={kind <- @choices.kinds}
          id={"subscribe-kind-" <> String.replace(kind, ~r/\W/, "-")}
          name="subscribe[kinds][]"
          value={kind}
          label={EventComponents.capitalized(Events.kind_words(@source.provider, kind))}
          checked={kind in @params["kinds"]}
          multiple
          in_list
        />
      </.choice_list>
      <p id="subscribe-kinds-help" class="text-meta text-graphite">
        With none picked, all of them count<span :if={@choices.asked_kinds != %{}}>, except {Enum.join(Map.values(@choices.asked_kinds), " and ")}</span>.
      </p>
    </fieldset>
    <fieldset :if={"resources" in @choices.fields} class="grid min-w-0 gap-1.5">
      <legend class="mb-1.5 text-meta font-semibold text-ink-2">Where</legend>
      <.choice_list
        :if={@choices.direct? or Filter.direct() in @params["resources"]}
        id="subscribe-direct"
        multiple
      >
        <.radio_card
          id="subscribe-all-direct"
          name="subscribe[resources][]"
          value={Filter.direct()}
          label="All direct messages"
          checked={Filter.direct() in @params["resources"]}
          multiple
          in_list
        />
      </.choice_list>
      <p :if={@choices.direct?} class="text-meta text-graphite">
        Group messages too, as a watch of their own. News in a quiet conversation can take minutes,
        up to 20 when there are 200.
      </p>
      <.input
        :if={@many?}
        bare
        id="subscribe-find"
        form="subscribe-find-form"
        name="find"
        type="search"
        value={@find}
        aria-label="Find a name in this list"
        aria-controls="subscribe-resources"
        placeholder="Find a name"
        autocomplete="off"
        autocapitalize="none"
        spellcheck="false"
        phx-debounce="150"
      />
      <p :if={@many?} id="subscribe-found" role="status" class="text-meta text-graphite">
        {found_words(@find, @found)}
      </p>
      <div :if={@shown != []} class="max-h-combobox overflow-y-auto">
        <.choice_list id="subscribe-resources" multiple>
          <.radio_card
            :for={{name, i} <- @shown}
            id={"subscribe-resource-#{i}"}
            name="subscribe[resources][]"
            value={name}
            label={name}
            checked={name in @params["resources"]}
            multiple
            in_list
          />
        </.choice_list>
      </div>
      <p :if={@choices.left_out} id="subscribe-left-out" class="text-meta text-graphite">
        {@choices.left_out}
      </p>
      <.input
        id="subscribe-more-resources"
        name="subscribe[more_resources]"
        value={@params["more_resources"]}
        label={if @choices.resources == [], do: "Names", else: "Others, by name"}
        autocomplete="off"
        phx-debounce="300"
      />
      <p class="text-meta text-graphite">
        Put a comma between several. {@choices.places_help}
      </p>
      <p :if={@choices.unlisted} id="subscribe-unlisted" class="text-meta text-graphite wrap-anywhere">
        {@choices.unlisted}
      </p>
    </fieldset>
    <.typed
      :for={
        {field, label, help} <- [
          {"text_any", "Says one of", "Words or phrases in the text, with a comma between them."},
          {"subjects", "About", "Such as one issue, by its short name."},
          {"actors", "From", "People, by their name there."}
        ]
      }
      :if={field in @choices.fields}
      field={field}
      label={label}
      help={help}
      value={@params[field]}
    />
    """
  end

  defp found(names, typed) do
    case typed |> String.downcase() |> String.split() do
      [] ->
        names

      words ->
        for n <- names,
            low = String.downcase(n),
            Enum.all?(words, &String.contains?(low, &1)),
            do: n
    end
  end

  defp found_words(typed, found) do
    cond do
      String.trim(typed) == "" -> "#{found} names."
      found == 0 -> "No name here fits. Type it under Others."
      found == 1 -> "1 name fits."
      true -> "#{found} names fit."
    end
  end

  attr :field, :string, required: true
  attr :label, :string, required: true
  attr :help, :string, required: true
  attr :value, :string, required: true

  defp typed(assigns) do
    ~H"""
    <div class="grid min-w-0 gap-1">
      <.input
        id={"subscribe-" <> String.replace(@field, "_", "-")}
        name={"subscribe[#{@field}]"}
        value={@value}
        label={@label}
        autocomplete="off"
        phx-debounce="300"
      />
      <p class="text-meta text-graphite">{@help}</p>
    </div>
    """
  end
end
