defmodule OnticWeb.LinkedSettingsLive.ServerSheet do
  @moduledoc """
  The sheet that adds a local MCP server to a linked machine or changes one there
  (ontic.web.shell.req.linked_mcp_servers), after the one on that machine's own page. `server` is
  the one it changes, nil for a new one.

  The command the owner types stays in their browser until they send it. It goes to `machine` once,
  its field is empty from then on, and no assign and no log holds it. It tells the page
  `{:mcp_server, :closed | {:closed, :asked} | {:saved, name} | {:removed, name}}`.
  """
  use OnticWeb, :live_component

  import OnticWeb.InstancesLive.McpServerSheet, only: [domains_field: 1, tools_field: 1]

  alias Ontic.Mcp.Servers
  alias OnticWeb.LinkedServers

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(Map.take(assigns, [:id, :machine, :domains]))
     |> assign_new(:server, fn -> assigns.server end)
     |> assign_new(:form, fn -> form(assigns.server, assigns.domains) end)
     |> assign_new(:tools, fn -> saved_tools(assigns.server) end)
     |> assign_new(:errors, fn -> %{} end)
     |> assign_new(:busy?, fn -> false end)
     |> assign_new(:typed?, fn -> false end)
     |> assign_new(:asked?, fn -> false end)
     |> assign_new(:sent, fn -> 0 end)}
  end

  defp form(nil, domains), do: %{name: "", domains: Enum.map(domains, &to_string/1), reads: []}

  defp form(server, _domains),
    do: %{
      name: server.name,
      domains: Enum.map(server.domains, &to_string/1),
      reads: server.reads
    }

  # Until the server answers, a saved one shows the reads it has.
  defp saved_tools(nil), do: nil

  defp saved_tools(server) do
    for name <- Enum.sort(server.reads),
        do: %{name: name, description: "", schema: nil, read_only?: false}
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", %{"server" => params}, socket) do
    typed? = params["run_token"] not in [nil, ""]
    form = merge(socket.assigns.form, params, socket.assigns.tools)
    {:noreply, assign(socket, form: form, typed?: typed?, errors: %{})}
  end

  def handle_event("submit", _params, %{assigns: %{busy?: true}} = socket), do: {:noreply, socket}

  def handle_event("submit", %{"server" => params}, socket) do
    socket = update(socket, :form, &merge(&1, params, socket.assigns.tools))

    case params["run_token"] do
      "" <> _ = run when run != "" -> ask(socket, run)
      _none when socket.assigns.tools == nil -> ask(socket, nil)
      _none -> save(socket)
    end
  end

  def handle_event("ask", _params, %{assigns: %{busy?: false}} = socket), do: ask(socket, nil)

  def handle_event("remove", _params, %{assigns: %{busy?: false, server: %{} = server}} = socket) do
    params = %{set: "remove", name: server.name, seen: server.seen}
    {:noreply, change(socket, {:removed, server.name}, params)}
  end

  def handle_event("close", _params, socket) do
    send(self(), {:mcp_server, if(socket.assigns.asked?, do: {:closed, :asked}, else: :closed)})
    {:noreply, socket}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # What can be said here is said before the command leaves its field.
  defp ask(%{assigns: %{form: form, server: server, machine: machine}} = socket, run) do
    checked = Servers.check(form)

    cond do
      checked != :ok ->
        {:error, errors} = checked
        {:noreply, assign(socket, errors: errors)}

      run == nil and server == nil ->
        {:noreply,
         assign(socket,
           errors: %{run: "Enter the command that starts it, or its address on that machine."}
         )}

      true ->
        params = %{name: form.name, domains: form.domains, seen: server && server.seen}
        params = if run, do: Map.put(params, :run_token, run), else: params

        {:noreply,
         socket
         |> assign(busy?: true, typed?: false, errors: %{})
         |> update(:sent, &(&1 + 1))
         |> start_async(:ask, fn -> LinkedServers.ask(machine, params) end)}
    end
  end

  defp save(%{assigns: %{form: form, tools: tools, server: server}} = socket) do
    case Servers.check(form) do
      :ok ->
        reads =
          for tool <- tools, tool.name in form.reads, into: %{}, do: {tool.name, tool.schema}

        params = %{
          set: "save",
          name: server.name,
          seen: server.seen,
          domains: form.domains,
          reads: reads
        }

        {:noreply, change(socket, {:saved, server.name}, params)}

      {:error, errors} ->
        {:noreply, assign(socket, errors: errors)}
    end
  end

  defp change(%{assigns: %{machine: machine}} = socket, done, params) do
    socket
    |> assign(busy?: true, errors: %{})
    |> start_async({:change, done}, fn -> LinkedServers.change(machine, params) end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:ask, {:ok, {:ok, server, tools}}, socket) do
    first? = socket.assigns.tools == nil
    hinted = for tool <- tools, first? and tool.read_only?, do: tool.name

    {:noreply,
     socket
     |> assign(busy?: false, asked?: true, server: server)
     |> assign(tools: Enum.sort_by(tools, & &1.name))
     |> update(:form, &%{&1 | name: server.name, reads: Enum.uniq(&1.reads ++ hinted)})}
  end

  def handle_async(:ask, {:ok, {:error, errors}}, socket),
    do: {:noreply, assign(socket, busy?: false, errors: errors)}

  def handle_async({:change, done}, {:ok, :ok}, socket) do
    send(self(), {:mcp_server, done})
    {:noreply, socket}
  end

  def handle_async({:change, _done}, {:ok, {:error, errors}}, socket),
    do: {:noreply, assign(socket, busy?: false, errors: errors)}

  def handle_async(_name, {:exit, _reason}, socket) do
    why = "Asking #{socket.assigns.machine} went wrong. Try again."
    {:noreply, assign(socket, busy?: false, errors: %{base: why})}
  end

  # The form sends no ticks at all when none is set, and none before the tools show.
  defp merge(form, params, tools) do
    %{
      name: if(is_binary(params["name"]), do: String.trim(params["name"]), else: form.name),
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
              {if @server, do: @server.name, else: "Add an MCP server to " <> @machine}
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
            <%!-- A new id empties it: what was sent does not stay on the page. --%>
            <div id={"mcp-server-run-#{run_id(@sent, @server)}"} phx-update="ignore">
              <.input
                id={"mcp-server-run-token-#{run_id(@sent, @server)}"}
                name="server[run_token]"
                value=""
                label="Command or address"
                placeholder={if @server, do: "Saved. Type to replace it.", else: "notes-mcp --stdio"}
                autocomplete="off"
                autocapitalize="none"
                spellcheck="false"
              />
            </div>
            <.field_error :if={@errors[:run]}>{@errors[:run]}</.field_error>
            <p :if={@server} id="mcp-server-runs" class="text-meta wrap-anywhere text-graphite">
              {started_by(@server)}
            </p>
            <p class="text-meta text-graphite">
              A program on {@machine}, or an address there such as http://127.0.0.1:8000/mcp. {@machine} saves it when you get its tools. It never shows here again.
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
              disabled={@busy?}
            >
              Remove
            </.button>
            <.button
              :if={@tools && not @typed?}
              id="mcp-server-ask"
              type="button"
              intent={:secondary}
              phx-click="ask"
              phx-target={@myself}
              disabled={@busy?}
              class="ml-auto"
            >
              Get its tools again
            </.button>
            <.button
              id="mcp-server-submit"
              type="submit"
              intent={:primary}
              disabled={@busy?}
              class={(@tools == nil or @typed?) && "ml-auto"}
            >
              {cond do
                @busy? -> "Asking " <> @machine
                @tools && not @typed? -> "Save"
                true -> "Get its tools"
              end}
            </.button>
          </div>
        </.form>
      </.sheet>
    </div>
    """
  end

  defp run_id(sent, nil), do: "#{sent}-new"
  defp run_id(sent, _saved), do: "#{sent}-saved"

  defp started_by(%{runs: runs, sets: []}), do: "Runs #{runs}."

  defp started_by(%{runs: runs, sets: sets}),
    do: "Runs #{runs} with #{Enum.join(sets, ", ")} set."
end
