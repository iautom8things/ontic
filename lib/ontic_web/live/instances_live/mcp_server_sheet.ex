defmodule OnticWeb.InstancesLive.McpServerSheet do
  @moduledoc """
  The sheet that adds a local MCP server or changes one
  (ontic.platform.local_mcp_servers). `server` is the one it changes, nil for a
  new one. It asks the server for its tools, and the owner ticks the ones
  agents may read with. It tells the page
  `{:mcp_server, :closed | {:saved, name} | {:removed, name}}`.
  """
  use OnticWeb, :live_component

  alias Ontic.Mcp.Servers
  alias OnticWeb.Paths

  require Logger

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:form, fn -> form(assigns.server, assigns.domains) end)
     |> assign_new(:tools, fn -> saved_tools(assigns.server) end)
     |> assign_new(:errors, fn -> %{} end)
     |> assign_new(:asking?, fn -> false end)}
  end

  defp form(nil, domains),
    do: %{name: "", run: "", domains: Enum.map(domains, &to_string/1), reads: []}

  defp form(server, _domains) do
    %{
      name: server.name,
      # It can hold a key, and none crosses a link (ontic.web.shell.req.linked_mcp_servers).
      run: if(Paths.framed?(), do: "", else: server.run),
      domains: Enum.map(server.domains, &to_string/1),
      reads: Map.keys(server.reads)
    }
  end

  # What starts it: what was typed, or in a frame the saved one, which the field does not show.
  defp run(%{form: %{run: ""}, server: %{run: saved}}),
    do: if(Paths.framed?(), do: saved, else: "")

  defp run(%{form: %{run: run}}), do: run

  # Until the server answers, a saved one shows the reads it has.
  defp saved_tools(nil), do: nil

  defp saved_tools(server) do
    for {name, schema} <- Enum.sort(server.reads),
        do: %{name: name, description: "", schema: schema, read_only?: false}
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", %{"server" => params}, socket) do
    form = merge(socket.assigns.form, params, socket.assigns.tools)
    # Another command is another server, so its tools have to be asked for.
    tools = if form.run == socket.assigns.form.run, do: socket.assigns.tools
    {:noreply, assign(socket, form: form, tools: tools, errors: %{})}
  end

  def handle_event("submit", %{"server" => params}, socket) do
    socket = update(socket, :form, &merge(&1, params, socket.assigns.tools))
    if socket.assigns.tools == nil, do: ask(socket), else: save(socket)
  end

  def handle_event("ask", _params, socket), do: ask(socket)

  def handle_event("remove", _params, %{assigns: %{server: %{name: name}}} = socket) do
    case Servers.remove(name) do
      :ok ->
        send(self(), {:mcp_server, {:removed, name}})
        {:noreply, socket}

      {:error, text} ->
        {:noreply, assign(socket, errors: %{base: text})}
    end
  end

  def handle_event("close", _params, socket) do
    send(self(), {:mcp_server, :closed})
    {:noreply, socket}
  end

  defp ask(socket) do
    case Servers.parse(run(socket.assigns)) do
      {:ok, transport} ->
        run = socket.assigns.form.run

        {:noreply,
         socket
         |> assign(asking?: true, errors: %{})
         |> start_async(:tools, fn -> {run, Servers.tools(transport)} end)}

      {:error, text} ->
        {:noreply, assign(socket, errors: %{run: text})}
    end
  end

  defp save(%{assigns: %{form: form, tools: tools, server: server}} = socket) do
    reads = for tool <- tools, tool.name in form.reads, into: %{}, do: {tool.name, tool.schema}

    form = %{form | run: run(socket.assigns), reads: reads, name: String.trim(form.name)}

    case Servers.save(server == nil, form) do
      :ok ->
        send(self(), {:mcp_server, {:saved, String.trim(form.name)}})
        {:noreply, socket}

      {:error, errors} ->
        {:noreply, assign(socket, errors: errors)}
    end
  end

  @impl Phoenix.LiveComponent
  # The command changed while the server was answering, so the answer is old.
  def handle_async(:tools, {:ok, {run, _answer}}, %{assigns: %{form: %{run: now}}} = socket)
      when run != now,
      do: {:noreply, assign(socket, asking?: false)}

  def handle_async(:tools, {:ok, {_run, {:ok, tools}}}, socket) do
    first? = socket.assigns.tools == nil
    hinted = for tool <- tools, first? and tool.read_only?, do: tool.name

    {:noreply,
     socket
     |> assign(asking?: false, tools: Enum.sort_by(tools, & &1.name))
     |> update(:form, &%{&1 | reads: Enum.uniq(&1.reads ++ hinted)})}
  end

  def handle_async(:tools, {:ok, {_run, {:error, text}}}, socket),
    do: {:noreply, assign(socket, asking?: false, errors: %{run: text})}

  def handle_async(:tools, {:exit, _reason}, socket) do
    Logger.error("asking a local MCP server for its tools crashed")
    {:noreply, assign(socket, asking?: false, errors: %{run: "It did not answer. Try again."})}
  end

  # The form sends no ticks at all when none is set, and none before the tools show.
  defp merge(form, params, tools) do
    %{
      name: if(is_binary(params["name"]), do: params["name"], else: form.name),
      run: if(is_binary(params["run"]), do: params["run"], else: form.run),
      domains: for(d <- List.wrap(params["domains"]), d in ["work", "personal"], do: d),
      reads:
        if(tools == nil,
          do: form.reads,
          else: params["reads"] |> List.wrap() |> Enum.filter(&is_binary/1)
        )
    }
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div>
      <.sheet
        id="mcp-server-sheet"
        desk={:drawer}
        detents={[:large]}
        close={JS.push("close", target: @myself)}
        pad={false}
        role="dialog"
        aria-labelledby="mcp-server-title"
      >
        <.form
          for={%{}}
          as={:server}
          id="mcp-server-form"
          phx-change="change"
          phx-submit="submit"
          phx-target={@myself}
          autocomplete="off"
          class="grid min-h-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 pt-2 pb-safe-sheet desk:pt-3.5 desk:pb-4"
        >
          <header class="flex items-center justify-between gap-2">
            <h2 id="mcp-server-title" class="min-w-0 text-title font-semibold break-words text-ink">
              {if @server, do: @server.name, else: "Add an MCP server"}
            </h2>
            <.icon_button
              id="mcp-server-close"
              icon="hero-x-mark-mini"
              label="Close"
              size="sm"
              phx-click={JS.push("close", target: @myself)}
            />
          </header>
          <div :if={@errors[:base]} id="mcp-server-error" role="alert">
            <.field_error>{@errors[:base]}</.field_error>
          </div>

          <.input
            :if={@server == nil}
            id="mcp-server-name"
            name="server[name]"
            value={@form.name}
            label="Name"
            placeholder="notes"
            autocapitalize="none"
            spellcheck="false"
            errors={List.wrap(@errors[:name])}
          />
          <div class="grid grid-cols-1 gap-1">
            <.input
              id="mcp-server-run"
              name="server[run]"
              value={@form.run}
              label="Command or address"
              placeholder={
                if @server && Paths.framed?(),
                  do: "Saved. Type to replace it.",
                  else: "notes-mcp --stdio"
              }
              autocapitalize="none"
              spellcheck="false"
              errors={List.wrap(@errors[:run])}
            />
            <p class="text-meta text-graphite">
              A program on {Paths.this_machine()}, or an address such as http://127.0.0.1:8000/mcp. This shows here again, so keep keys in a script the command starts.
            </p>
          </div>

          <.domains_field domains={@domains} form={@form} errors={@errors} />
          <.tools_field :if={@tools} tools={@tools} form={@form} />

          <div class="flex flex-wrap items-center gap-2">
            <.button
              :if={@server}
              id="mcp-server-remove"
              type="button"
              intent={:tertiary}
              phx-click="remove"
              phx-target={@myself}
            >
              Remove
            </.button>
            <.button
              :if={@tools}
              id="mcp-server-ask"
              type="button"
              intent={:secondary}
              phx-click="ask"
              phx-target={@myself}
              disabled={@asking?}
              class="ml-auto"
            >
              {if @asking?, do: "Asking", else: "Get its tools again"}
            </.button>
            <.button
              id="mcp-server-submit"
              type="submit"
              intent={:primary}
              disabled={@asking?}
              class={@tools == nil && "ml-auto"}
            >
              {cond do
                @tools -> "Save"
                @asking? -> "Asking"
                true -> "Get its tools"
              end}
            </.button>
          </div>
        </.form>
      </.sheet>
    </div>
    """
  end

  @doc "The domains whose agents may use the server."
  attr :domains, :list, required: true
  attr :form, :map, required: true
  attr :errors, :map, required: true

  def domains_field(assigns) do
    ~H"""
    <div class="grid grid-cols-1">
      <.radio_list id="mcp-server-domains" legend="Agents that may use it">
        <.radio_card
          :for={domain <- @domains}
          id={"mcp-server-domain-#{domain}"}
          name="server[domains][]"
          value={to_string(domain)}
          label={if domain == :work, do: "Work", else: "Personal"}
          checked={to_string(domain) in @form.domains}
          multiple
          in_list
        />
      </.radio_list>
      <.field_error :if={@errors[:domains]}>{@errors[:domains]}</.field_error>
    </div>
    """
  end

  @doc "The server's tools, with a tick at each that agents may read with."
  attr :tools, :list, required: true
  attr :form, :map, required: true

  def tools_field(assigns) do
    ~H"""
    <div id="mcp-server-tools" class="grid grid-cols-1 gap-2">
      <p :if={@tools == []} class="text-body-sm text-graphite">This server lists no tools.</p>
      <.radio_list :if={@tools != []} id="mcp-server-reads" legend="Tools that only read">
        <.radio_card
          :for={{tool, i} <- Enum.with_index(@tools)}
          id={"mcp-server-read-#{i}"}
          name="server[reads][]"
          value={tool.name}
          label={tool.name}
          description={describe(@form.name, tool)}
          checked={tool.name in @form.reads}
          disabled={not Servers.readable?(@form.name, tool.name)}
          multiple
          in_list
        />
      </.radio_list>
      <p class="text-meta text-graphite">
        Tick only tools that change nothing, because agents call them without asking. Then turn them on for an agent on its own page.
      </p>
    </div>
    """
  end

  defp describe(server, tool) do
    cond do
      Ontic.Holds.Draft.outbound_tool?(tool.name) -> "Sends something, so it is no read."
      not Servers.readable?(server, tool.name) -> "Its name is too long for a harness."
      true -> tool.description |> String.split("\n") |> hd() |> String.slice(0, 160)
    end
  end
end
