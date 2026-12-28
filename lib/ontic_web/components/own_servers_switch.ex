defmodule OnticWeb.OwnServersSwitch do
  @moduledoc """
  The switch for a program's own MCP servers (ontic.runtime.own_servers): on, off, or
  as the default. It stands on Settings, Harnesses and MCP, for all of Ontic, on an agent's page, and in
  Session info for a thread, a worker or a helper, also one on a linked machine. It
  saves the owner's pick itself, there through `OnticWeb.ThreadLive.Act`.

  Give it `chain` (`Ontic.OwnServers.chain/1`), or `remote` with the `instance`, the
  `slug` and the `state` that machine sent.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.Marks, only: [harness_text: 1]

  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.OwnServers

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
  def json(%{version: %{}} = thread), do: thread |> chain() |> OwnServers.state() |> encode()
  def json(_thread), do: nil

  defp encode(%{pick: pick, default: default, on?: on?}),
    do: %{"pick" => pick, "default" => default, "on" => on?}

  @doc "Saves `pick` (on, off or default) for `thread`, as a linked machine asked."
  @spec act(map(), term()) :: {:ok, map()} | {:error, String.t()}
  def act(%{version: %{}} = thread, pick) when pick in ~w(on off default) do
    chain = chain(thread)

    case OwnServers.set({:owner, "a linked machine"}, hd(chain), value(pick)) do
      :ok -> {:ok, chain |> OwnServers.state() |> encode()}
      {:error, _reason} -> {:error, not_saved()}
    end
  end

  def act(_thread, _pick), do: {:error, not_saved()}

  defp value("on"), do: true
  defp value("off"), do: false
  defp value("default"), do: nil

  defp not_saved, do: "Ontic could not save the switch. Pick again."

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    before = Map.take(socket.assigns, [:chain, :remote])
    socket = socket |> assign_new(:error, fn -> nil end) |> assign(defaults(assigns))

    if Map.take(socket.assigns, [:chain, :remote]) == before,
      do: {:ok, socket},
      else: {:ok, assign(socket, state: state(socket.assigns), error: nil)}
  end

  defp defaults(assigns),
    do: Map.merge(%{chain: [], remote: nil, harness: nil, servers: nil}, assigns)

  defp state(%{remote: %{state: %{} = json}}), do: decode(json)
  defp state(%{chain: chain}), do: OwnServers.state(chain)

  defp decode(json),
    do: %{pick: json["pick"], default: json["default"] == true, on?: json["on"] == true}

  @impl Phoenix.LiveComponent
  def handle_event("pick", %{"servers" => pick}, %{assigns: %{remote: nil}} = socket)
      when pick in ~w(on off default) do
    %{chain: chain} = socket.assigns

    case OwnServers.set(:owner, hd(chain), value(pick)) do
      :ok -> {:noreply, assign(socket, state: OwnServers.state(chain), error: nil)}
      {:error, _reason} -> {:noreply, assign(socket, error: not_saved())}
    end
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

  @impl Phoenix.LiveComponent
  def handle_async(:pick, {:ok, {:ok, %{"on" => _} = json}}, socket),
    do: {:noreply, assign(socket, state: decode(json), error: nil)}

  def handle_async(:pick, _failed, socket) do
    {:noreply,
     assign(socket, error: "#{socket.assigns.remote.instance} did not save it. Pick again.")}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    own =
      for %{own?: true} = server <- (assigns.servers && assigns.servers[:servers]) || [],
          do: server

    assigns =
      assign(assigns,
        why_not: assigns.harness && OwnServers.why_not(assigns.harness),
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
        <p class="text-meta text-pretty text-graphite">
          {what(@harness)} {OwnServers.words()}
        </p>
        <p :if={@count > 0} id={@id <> "-count"} class="text-meta text-ink">
          {count(@count)}
        </p>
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

  defp what(nil),
    do:
      "Sessions also load the MCP servers and connectors you set up in Claude, and the MCP servers you set up in Codex. A project's own servers and ChatGPT apps stay off in Codex for now."

  defp what(:codex),
    do:
      "Also loads the MCP servers you set up in Codex. A project's own servers and ChatGPT apps stay off for now."

  defp what(harness),
    do: "Also loads the MCP servers and connectors you set up in #{harness_text(harness)}."

  defp count(1), do: "This session runs 1 of your servers."

  defp count(n),
    do: "This session runs #{n} of your servers. Each session starts its own copy."
end
