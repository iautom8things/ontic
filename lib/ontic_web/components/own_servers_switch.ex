defmodule OnticWeb.OwnServersSwitch do
  @moduledoc """
  The switch for a program's own MCP servers (ontic.runtime.own_servers): on, off, or
  as the default. It stands on Settings, Harnesses and MCP, for all of Ontic, on an agent's page, and in
  Session info for a thread, a worker or a helper, also one on a linked machine. It
  saves the owner's pick itself, there through `OnticWeb.ThreadLive.Act`.

  Under it stand the servers the owner allowed in the thread, with a session live or not,
  each with Ask again, which takes that back (ontic.runtime.own_servers.thread_allow).

  An agent of a linked machine has it in Edit agent, with `agent` in `remote` in place of `slug`.

  Give it `chain` (`Ontic.OwnServers.chain/1`), with `thread?` in a thread and `servers`
  while a session is live, or `remote` with the `instance`, the `slug` and the `state` that machine sent.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.Marks, only: [harness_text: 1]

  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.OwnServers
  alias Ontic.OwnServers.Allowances
  alias OnticWeb.ThreadLive.RemoteAgent

  @doc "The chain of a thread of this machine, nearest first."
  @spec chain(map()) :: [OwnServers.thing()]
  def chain(%{kind: :helper} = thread),
    do: OwnServers.chain(%{kind: :helper, id: thread.slug, agent_id: agent_id(thread)})

  def chain(%{kind: :worker} = thread),
    do: OwnServers.chain(%{kind: :worker, ticket_ref: thread.ref, agent_id: agent_id(thread)})

  def chain(thread),
    do:
      OwnServers.chain(%{
        kind: :chat,
        thread_id: thread.record && thread.record.id,
        agent_id: agent_id(thread)
      })

  defp agent_id(%{agent: %{id: id}}), do: id
  defp agent_id(%{version: %{agent_id: id}}), do: id

  @doc "A thread's switch as a linked machine draws it, or nil where there is none."
  @spec json(map()) :: map() | nil
  def json(%{version: %{}} = thread) do
    with [own | _] = chain <- chain(thread),
         do:
           chain |> OwnServers.state() |> encode() |> Map.put("allowed", Allowances.allowed(own)),
         else: ([] -> nil)
  end

  def json(_thread), do: nil

  defp encode(%{pick: pick, default: default, on?: on?}),
    do: %{"pick" => pick, "default" => default, "on" => on?}

  @doc "Saves `pick` (on, off or default) for `thread`, as a linked machine asked."
  @spec act(map(), term()) :: {:ok, map()} | {:error, String.t()}
  def act(%{version: %{}} = thread, pick) when pick in ~w(on off default) do
    with [own | _] <- chain(thread),
         :ok <- OwnServers.set({:owner, "a linked machine"}, own, value(pick)) do
      {:ok, json(thread)}
    else
      _none_or_error -> {:error, not_saved()}
    end
  end

  def act(_thread, _pick), do: {:error, not_saved()}

  @doc "Takes back Allow in this thread for `server`, as a linked machine asked."
  @spec ask_again(map(), term()) :: {:ok, map()} | {:error, String.t()}
  def ask_again(%{version: %{}} = thread, server) when is_binary(server) do
    with [own | _] <- chain(thread),
         :ok <- Allowances.ask_again({:owner, "a linked machine"}, own, server) do
      {:ok, json(thread)}
    else
      _none_or_error -> {:error, not_saved()}
    end
  end

  def ask_again(_thread, _server), do: {:error, not_saved()}

  defp value("on"), do: true
  defp value("off"), do: false
  defp value("default"), do: nil

  defp not_saved, do: "Ontic could not save the switch. Pick again."

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    before = Map.take(socket.assigns, [:chain, :remote])
    socket = socket |> assign_new(:error, fn -> nil end) |> assign(defaults(assigns))

    socket =
      if Map.take(socket.assigns, [:chain, :remote]) == before,
        do: socket,
        else: assign(socket, state: state(socket.assigns), error: nil)

    {:ok, assign(socket, allowed: allowed(socket.assigns))}
  end

  defp defaults(assigns),
    do: Map.merge(%{chain: [], remote: nil, harness: nil, thread?: false, servers: nil}, assigns)

  defp state(%{remote: %{state: %{} = json}}), do: decode(json)
  defp state(%{chain: chain}), do: OwnServers.state(chain)

  defp allowed(%{remote: %{}, state: state}), do: state.allowed
  defp allowed(%{thread?: true, chain: [own | _]}), do: Allowances.allowed(own)
  defp allowed(_setting_or_agent), do: []

  defp decode(json),
    do: %{
      pick: json["pick"],
      default: json["default"] == true,
      on?: json["on"] == true,
      allowed: for("" <> name <- List.wrap(json["allowed"]), do: name)
    }

  @impl Phoenix.LiveComponent
  def handle_event("pick", %{"servers" => pick}, %{assigns: %{remote: nil}} = socket)
      when pick in ~w(on off default) do
    %{chain: chain} = socket.assigns

    case OwnServers.set(:owner, hd(chain), value(pick)) do
      :ok -> {:noreply, socket |> assign(state: OwnServers.state(chain), error: nil) |> listed()}
      {:error, _reason} -> {:noreply, assign(socket, error: not_saved())}
    end
  end

  # An agent there, by the address of the sheet that shows it.
  def handle_event("pick", %{"servers" => pick}, %{assigns: %{remote: %{agent: agent}}} = socket)
      when pick in ~w(on off default) do
    instance = socket.assigns.remote.instance
    save = fn -> RemoteAgent.save(instance, agent, %{"own_servers" => pick}) end
    {:noreply, start_async(socket, :pick, save)}
  end

  def handle_event("pick", %{"servers" => pick}, %{assigns: %{remote: remote}} = socket)
      when pick in ~w(on off default) do
    %{instance: instance, slug: slug} = remote

    {:noreply,
     start_async(socket, :pick, fn ->
       Fleet.thread_act(instance, slug, "own_servers", %{"pick" => pick})
     end)}
  end

  def handle_event("pick", _params, socket), do: {:noreply, socket}

  def handle_event("ask_again", %{"server" => server}, %{assigns: %{remote: nil}} = socket) do
    case Allowances.ask_again(:owner, hd(socket.assigns.chain), server) do
      :ok -> {:noreply, socket |> assign(error: nil) |> listed()}
      {:error, _reason} -> {:noreply, assign(socket, error: not_saved())}
    end
  end

  def handle_event("ask_again", %{"server" => server}, %{assigns: %{remote: remote}} = socket) do
    %{instance: instance, slug: slug} = remote

    {:noreply,
     start_async(socket, :pick, fn ->
       Fleet.thread_act(instance, slug, "own_servers", %{"ask_again" => server})
     end)}
  end

  @impl Phoenix.LiveComponent
  def handle_async(:pick, {:ok, {:ok, %{"on" => _} = json}}, socket),
    do: {:noreply, socket |> assign(state: decode(json), error: nil) |> listed()}

  def handle_async(:pick, {:ok, {:ok, %{own_servers: %{} = json}}}, socket),
    do: {:noreply, assign(socket, state: decode(json), error: nil)}

  # That machine lets this one change the agent no more.
  def handle_async(:pick, {:ok, :gone}, socket) do
    send(self(), :edit_agent_gone)
    {:noreply, socket}
  end

  def handle_async(:pick, _failed, socket) do
    {:noreply,
     assign(socket, error: "#{socket.assigns.remote.instance} did not save it. Pick again.")}
  end

  defp listed(socket), do: assign(socket, allowed: allowed(socket.assigns))

  # A worker on a ticket from Sentry (`Ontic.Sentry.Narrow`).
  defp why_not(%{remote: nil, chain: []}),
    do: "This ticket comes from Sentry, so its worker loads none of your MCP servers."

  defp why_not(%{harness: harness}), do: harness && OwnServers.why_not(harness)

  @impl Phoenix.LiveComponent
  def render(assigns) do
    own =
      for %{own?: true} = server <- (assigns.servers && assigns.servers[:servers]) || [],
          do: server

    assigns =
      assign(assigns,
        why_not: why_not(assigns),
        setting?: assigns.chain == [:all],
        count: length(own)
      )

    ~H"""
    <div id={@id} class="grid min-w-0 gap-2">
      <p :if={@why_not} id={@id <> "-why-not"} class="text-meta text-pretty text-graphite">
        {@why_not}
      </p>
      <div :if={!@why_not} class="grid min-w-0 gap-2">
        <.segmented
          id={@id <> "-pick"}
          label="Your MCP servers"
          name="servers"
          value={lit(@state, @setting?)}
          on_pick={JS.push("pick", target: @myself)}
          options={options(@state, @setting?)}
          class="justify-self-start"
        />
        <.words id={@id} harness={@harness} />
        <p :if={@count > 0} id={@id <> "-count"} class="text-meta text-ink">
          {count(@count)}
        </p>
        <div :if={@allowed != []} id={@id <> "-allowed"} class="grid min-w-0 gap-1 text-meta">
          <p class="text-pretty text-graphite">
            Allowed in this thread until you take it back. A server whose setup changed asks again.
          </p>
          <ul class="grid min-w-0 gap-1">
            <li
              :for={{server, at} <- Enum.with_index(@allowed)}
              class="flex min-w-0 flex-wrap items-center gap-x-2"
            >
              <span class="min-w-0 font-mono text-ink wrap-anywhere">{server}</span>
              <.button
                id={"#{@id}-ask-again-#{at}"}
                type="button"
                intent={:tertiary}
                size="xs"
                phx-click={JS.push("ask_again", value: %{server: server}, target: @myself)}
                aria-label={"Ask again for #{server}"}
              >
                Ask again
              </.button>
            </li>
          </ul>
        </div>
        <div :if={@error} role="alert">
          <.field_error>{@error}</.field_error>
        </div>
      </div>
    </div>
    """
  end

  defp lit(state, true), do: if(state.on?, do: "on", else: "off")
  defp lit(%{pick: nil}, false), do: "default"
  defp lit(%{pick: pick}, false), do: if(pick, do: "on", else: "off")

  defp options(_state, true), do: [%{value: "off", label: "Off"}, %{value: "on", label: "On"}]

  defp options(state, false) do
    default = if state.default, do: "Default (on)", else: "Default (off)"
    [%{value: "default", label: default} | options(state, true)]
  end

  # What each mode asks and what stays risky, in sight. The rest of what a program does
  # with its servers is a tap away. It promises nothing more than the gate does
  # (ontic.runtime.own_servers.words).
  attr :id, :string, required: true
  attr :harness, :atom, required: true

  defp words(assigns) do
    ~H"""
    <p class="text-meta text-pretty text-ink">{what(@harness)}</p>
    <dl class="grid min-w-0 grid-cols-rows gap-x-3 gap-y-1 text-meta">
      <%= for {mode, says} <- modes(@harness) do %>
        <dt class="font-semibold text-ink">{mode}</dt>
        <dd class="text-pretty text-graphite">{says}</dd>
      <% end %>
    </dl>
    <div class="grid min-w-0 justify-items-start gap-1">
      <.disclosure_button
        id={@id <> "-more"}
        controls={@id <> "-details"}
        show="Show details"
        hide="Hide details"
        display="grid"
      />
      <ul
        id={@id <> "-details"}
        class="hidden max-w-(--o-measure) list-disc gap-1 pl-5 text-meta text-pretty text-graphite"
      >
        <li :for={line <- details(@harness)}>{line}</li>
      </ul>
    </div>
    """
  end

  defp what(nil),
    do: "On lets agents use the MCP servers you set up in Claude, Codex and Antigravity."

  defp what(harness), do: "On lets it use the MCP servers you set up in #{harness_text(harness)}."

  defp modes(harness),
    do: [{"Ask me", ask_me(harness)}, {"Run free", run_free(harness)}, {"Risk", risk()}]

  defp ask_me(:antigravity),
    do: "Asks before every tool, since Antigravity does not say which ones only read."

  defp ask_me(_harness),
    do: "Reads without asking. Asks before a tool sends or changes something."

  defp run_free(:antigravity),
    do: "Servers from your settings do not ask. A plugin's server with a web address does."

  defp run_free(:codex), do: "Servers from your settings do not ask."

  defp run_free(_harness),
    do: "Servers from your settings do not ask. Connectors of your account do."

  defp risk do
    "What an agent reads can carry instructions. One that controls your screen can click " <>
      "Allow and Approve too."
  end

  defp details(harness), do: program(harness) ++ ["Ontic cannot see what a shell command does."]

  defp program(nil) do
    Enum.flat_map([:claude, :codex, :antigravity], &program/1) ++
      ["Antigravity does not say which tools only read, so on Ask me it asks before every tool."]
  end

  defp program(:claude), do: ["Claude also brings the connectors of your account."]

  defp program(:codex),
    do: ["Codex: a project's own servers and ChatGPT apps stay off for now."]

  defp program(:antigravity) do
    [
      "Antigravity: a plugin's server that a command starts counts as one of your own settings, " <>
        "and one with a web address asks each time.",
      "Antigravity also starts a project's own servers, and Ontic refuses their calls."
    ]
  end

  defp program(_other), do: []

  defp count(1), do: "This session runs 1 of your servers."

  defp count(n),
    do: "This session runs #{n} of your servers. Each session starts its own copy."
end
