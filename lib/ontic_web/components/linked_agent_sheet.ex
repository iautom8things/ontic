defmodule OnticWeb.Components.LinkedAgentSheet do
  @moduledoc """
  Edit agent on a thread of a linked machine (ontic.web.threads.req.linked_agent): the
  instructions, the login, the model, the effort, Run free, the tools, the skills and the MCP
  servers, read from that machine as the
  sheet opens and saved there as the agent's next version. Archive agent and Restore act at once,
  as on the agent's own page there.

  `thread` is the slug there, or `{:agent, slug}` for an agent by itself, whose page gets
  `:edit_agent_gone` when that machine lets this one change it no more. Closing sends the page
  `:edit_agent_closed`. A close with an edit
  that is not saved asks first.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.LinkedAgentFields,
    only: [autonomy_fold: 1, definition_fields: 1, holds_fields: 1, is_pick: 1]

  import OnticWeb.Components.Marks, only: [instance_tag: 1]
  import OnticWeb.ShellComponents, only: [archived_agent: 2, lamp: 1]

  alias Ontic.Fleet.Remote
  alias OnticWeb.Components.LinkedAgentFields
  alias OnticWeb.ThreadLive.RemoteAgent

  @fields ~w(instructions login model effort permission host)

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       agent: nil,
       form: %{},
       dirty?: false,
       busy: nil,
       leaving?: false,
       stale: nil,
       receipt: nil,
       error: nil
     )}
  end

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    opened? = socket.assigns[:thread] != nil
    socket = assign(socket, assigns)
    {:ok, if(opened?, do: socket, else: load(socket))}
  end

  defp load(%{assigns: %{instance: instance, thread: slug}} = socket) do
    socket
    |> assign(busy: :load, error: nil, stale: nil, leaving?: false)
    |> start_async(:load, fn -> RemoteAgent.load(instance, slug) end)
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", params, socket), do: {:noreply, change(socket, params)}

  def handle_event("pick_permission", %{"permission" => permission}, socket)
      when permission in ~w(run_free ask),
      do: {:noreply, change(socket, %{"permission" => permission})}

  def handle_event(event, params, socket) when is_pick(event) do
    picked = LinkedAgentFields.pick(socket.assigns.form, event, params)
    socket = put_form(socket, picked)

    # Only an add that landed clears the box (the .ChipInput hook).
    {:noreply,
     if(event == "add_item" and picked != %{},
       do: push_event(socket, "chip-added", %{field: params["field"]}),
       else: socket
     )}
  end

  def handle_event("save", params, %{assigns: %{busy: nil, stale: nil}} = socket) do
    socket = change(socket, params)

    {:noreply,
     if(socket.assigns.dirty?, do: send_edit(socket, socket.assigns.form), else: socket)}
  end

  def handle_event(
        "undo",
        _params,
        %{assigns: %{busy: nil, receipt: %{archived?: true}}} = socket
      ),
      do: {:noreply, archive(socket, false)}

  def handle_event("undo", _params, %{assigns: %{busy: nil, receipt: %{undo?: true}}} = socket),
    do: {:noreply, send_edit(socket, %{"undo" => true})}

  # An edit that is not saved is never lost to it.
  def handle_event("archive", _params, %{assigns: %{busy: nil, dirty?: false}} = socket)
      when is_boolean(socket.assigns.agent.archived?),
      do: {:noreply, archive(socket, not socket.assigns.agent.archived?)}

  def handle_event("reload", _params, %{assigns: %{busy: nil}} = socket),
    do: {:noreply, load(socket)}

  def handle_event("stay", _params, socket), do: {:noreply, assign(socket, leaving?: false)}
  def handle_event("discard", _params, socket), do: {:noreply, close(socket)}

  def handle_event("close", _params, %{assigns: %{dirty?: true, leaving?: false}} = socket),
    do: {:noreply, assign(socket, leaving?: true)}

  def handle_event("close", _params, socket), do: {:noreply, close(socket)}
  def handle_event(_busy, _params, socket), do: {:noreply, socket}

  defp close(socket) do
    send(self(), :edit_agent_closed)
    socket
  end

  defp change(socket, params), do: put_form(socket, Map.take(params, @fields))

  defp put_form(%{assigns: %{agent: nil}} = socket, _changed), do: socket

  defp put_form(%{assigns: %{agent: agent, form: was}} = socket, changed) do
    form = LinkedAgentFields.change(was, changed, agent)
    dirty? = not LinkedAgentFields.same?(form, saved(agent))
    assign(socket, form: form, dirty?: dirty?, leaving?: false)
  end

  defp saved(agent) do
    Map.merge(LinkedAgentFields.holds(agent), %{
      "instructions" => agent.instructions,
      "login" => agent.login,
      "model" => agent.model,
      "effort" => agent.effort,
      "permission" => to_string(agent.permission)
    })
  end

  defp send_edit(%{assigns: %{instance: instance, thread: slug, agent: agent}} = socket, body) do
    body = Map.put(body, "version", agent.version)

    socket
    |> assign(busy: :save, error: nil, leaving?: false)
    |> start_async({:save, agent.version, body["undo"] == true, socket.assigns.form}, fn ->
      RemoteAgent.save(instance, slug, body)
    end)
  end

  defp archive(%{assigns: %{instance: instance, thread: slug}} = socket, archive?) do
    socket
    |> assign(busy: :archive, error: nil)
    |> start_async({:archive, socket.assigns.form}, fn ->
      RemoteAgent.save(instance, slug, %{"archive" => archive?})
    end)
  end

  @impl Phoenix.LiveComponent
  def handle_async({:archive, sent}, {:ok, {:ok, agent}}, socket),
    do: {:noreply, socket |> show(agent, sent) |> assign(receipt: %{archived?: agent.archived?})}

  def handle_async(:load, {:ok, {:ok, agent}}, socket),
    do: {:noreply, socket |> show(agent) |> assign(receipt: nil)}

  def handle_async({:save, was, undo?, sent}, {:ok, {:saved, n, agent}}, socket) do
    socket = socket |> show(agent, sent) |> assign(receipt: %{n: n, was: was, undo?: not undo?})
    {:noreply, socket}
  end

  def handle_async({:save, _was, _undo?, sent}, {:ok, {:ok, agent}}, socket),
    do: {:noreply, show(socket, agent, sent)}

  def handle_async({:save, _was, _undo?, _sent}, {:ok, {:stale, n}}, socket),
    do: {:noreply, assign(socket, busy: nil, stale: n, receipt: nil)}

  def handle_async(_name, {:ok, :gone}, socket) do
    send(self(), :edit_agent_gone)
    {:noreply, socket}
  end

  def handle_async(_name, {:ok, {:error, words}}, socket),
    do: {:noreply, assign(socket, busy: nil, error: words)}

  def handle_async(_name, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, busy: nil, error: "Ontic could not do that. Try again.")}

  defp show(socket, agent),
    do: assign(socket, agent: agent, form: saved(agent), dirty?: false, busy: nil, stale: nil)

  # What they typed while it was saved stays, as an edit to the new version.
  defp show(%{assigns: %{form: sent}} = socket, agent, sent), do: show(socket, agent)

  defp show(%{assigns: %{form: form}} = socket, agent, sent) do
    typed = for {field, value} <- form, value != sent[field], into: %{}, do: {field, value}
    socket |> show(agent) |> put_form(typed)
  end

  # What starts on the Host of this agent (ontic.agents.host, ontic.workers.host).
  defp starts(%{kind: :chat}), do: :chats
  defp starts(agent), do: if(Ontic.Workers.Host.template?(agent), do: :workers)

  # The program it is saved with, which the switch is for.
  defp harness(agent), do: Enum.find(agent.logins, &(&1.value == agent.login)).harness

  defp receipt(%{archived?: true}, agent),
    do: archived_agent(agent.name, agent.threads_left)

  defp receipt(%{archived?: _back}, agent), do: "Restored #{agent.name}."
  defp receipt(%{undo?: true, n: n}, _agent), do: "Saved as v#{n}."
  defp receipt(%{n: n, was: was}, _agent), do: "Undone. v#{n} is v#{was - 1} again."

  attr :id, :string, required: true
  attr :instance, :string, required: true
  attr :thread, :string, required: true

  attr :own_picks, :boolean,
    required: true,
    doc: "a thread with a login, a model and a permission of its own"

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        id="edit-agent"
        width={:panel}
        desk={:dialog}
        detents={[:large]}
        pad={false}
        role="dialog"
        aria-labelledby="edit-agent-title"
        back={@dirty? and not @leaving?}
        close={JS.push("close", target: @myself)}
      >
        <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 py-3">
          <div class="min-w-0 flex-1">
            <h2
              id="edit-agent-title"
              class="truncate text-body leading-body-sm font-semibold text-ink"
            >
              Edit {(@agent && @agent.name) || "agent"}
            </h2>
            <p class="flex min-w-0 items-center gap-1.5 text-meta text-graphite">
              <span :if={@agent} id="edit-agent-version" class="shrink-0">v{@agent.version} on</span>
              <.instance_tag name={@instance} class="min-w-0" />
              <.lamp
                :if={@agent && @agent.archived?}
                id="edit-agent-archived"
                kind="quiet"
                variant={:text}
                class="shrink-0"
              >
                Archived
              </.lamp>
            </p>
          </div>
          <.icon_button
            id="edit-agent-close"
            icon="hero-x-mark"
            label="Close"
            phx-click="close"
            phx-target={@myself}
            class="-mr-2"
          />
        </header>
        <div :if={@agent} class="flex min-h-0 flex-1 flex-col">
          <div class="grid min-h-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 py-3">
            <form
              id="edit-agent-form"
              phx-change="change"
              phx-submit="save"
              phx-target={@myself}
              phx-hook="LeaveGuard"
              data-leave="Leave and lose your edit to the agent?"
              class="grid min-w-0 grid-cols-1 gap-4"
            >
              <%!-- What is changed outside a field, such as a switch, for the guard. --%>
              <input type="hidden" id="edit-agent-dirty" data-saved="" value={@dirty? && "edited"} />
              <.definition_fields
                id="edit-agent"
                form={@form}
                choices={@agent}
                saved={@agent}
                starts={starts(@agent)}
                target={@myself}
              />
            </form>
            <div class="grid grid-cols-1">
              <.holds_fields
                :if={@agent.offers}
                id="edit-agent"
                form={@form}
                choices={@agent}
                target={@myself}
              />
              <.autonomy_fold
                :if={@agent.autonomy}
                id="edit-agent"
                form={@form}
                inherits={@agent.inherits}
                target={@myself}
              />
              <.fold :if={@agent.own_servers} id="edit-agent-own-servers" label="Your MCP servers">
                <.live_component
                  module={OnticWeb.OwnServersSwitch}
                  id="edit-agent-own-servers-switch"
                  remote={%{instance: @instance, agent: @thread, state: @agent.own_servers}}
                  harness={harness(@agent)}
                />
                <p class="mt-3 text-caption text-graphite">This switch saves right away.</p>
              </.fold>
            </div>
            <p id="edit-agent-note" class="text-caption text-graphite">
              {if @own_picks,
                do:
                  "This thread keeps its own login, model, effort and Run free. A new thread takes these. Running sessions keep the old instructions until they restart.",
                else:
                  "Run free and autonomy apply at once. For the rest, running sessions keep the old version until they restart."}
              <span :if={!@agent.offers}>
                To change tools and skills from here, update Ontic on {@instance}.
              </span>
              <.link
                :if={@agent.slug && is_binary(@thread)}
                id="edit-agent-history"
                navigate={Remote.agent_path(@instance, @agent.slug)}
                class="font-semibold text-ink underline underline-offset-2"
              >
                Version history and Restore
              </.link>
            </p>
          </div>
          <footer class="grid shrink-0 gap-3 border-t border-line px-4 pt-3 pb-safe-sheet desk:pb-3">
            <.refusal :if={@error} id="edit-agent-error">{@error}</.refusal>
            <div :if={@stale} class="flex flex-wrap items-center gap-2">
              <.refusal id="edit-agent-stale" class="min-w-0 flex-1">
                Nothing saved. The agent is at v{@stale} on {@instance} now. Loading that drops your edit.
              </.refusal>
              <.button
                id="edit-agent-reload"
                type="button"
                intent={:secondary}
                phx-click="reload"
                phx-target={@myself}
              >
                Load v{@stale}
              </.button>
            </div>
            <div :if={@leaving? or !@stale} class="flex items-center justify-end gap-2">
              <%= cond do %>
                <% @leaving? -> %>
                  <p id="edit-agent-leaving" role="alert" class="mr-auto text-meta text-ink">
                    Close and lose your edit?
                  </p>
                  <.button
                    id="edit-agent-stay"
                    type="button"
                    intent={:tertiary}
                    phx-click="stay"
                    phx-target={@myself}
                  >
                    Keep editing
                  </.button>
                  <.button
                    id="edit-agent-discard"
                    type="button"
                    intent={:secondary}
                    phx-click="discard"
                    phx-target={@myself}
                  >
                    Discard edit
                  </.button>
                <% @receipt && !@dirty? -> %>
                  <p id="edit-agent-saved" role="status" class="mr-auto text-meta text-ink">
                    {receipt(@receipt, @agent)}
                  </p>
                  <.button
                    :if={@receipt[:undo?] || @receipt[:archived?]}
                    id="edit-agent-undo"
                    type="button"
                    intent={:tertiary}
                    disabled={@busy != nil}
                    phx-click="undo"
                    phx-target={@myself}
                  >
                    Undo
                  </.button>
                  <.button
                    id="edit-agent-done"
                    type="button"
                    intent={:secondary}
                    phx-click="close"
                    phx-target={@myself}
                  >
                    Done
                  </.button>
                <% true -> %>
                  <.button
                    :if={@agent.archived? != nil and !@dirty?}
                    id="edit-agent-archive"
                    type="button"
                    intent={if @agent.archived?, do: :recovery, else: :secondary}
                    disabled={@busy != nil}
                    class="mr-auto"
                    phx-click="archive"
                    phx-target={@myself}
                  >
                    <.icon :if={!@agent.archived?} name="hero-archive-box-mini" class="size-4" />
                    {if @agent.archived?, do: "Restore", else: "Archive agent"}
                  </.button>
                  <.button
                    id="edit-agent-save"
                    type="submit"
                    form="edit-agent-form"
                    intent={:primary}
                    disabled={!@dirty? or @busy != nil}
                  >
                    {if @busy == :save, do: "Saving", else: "Save as v#{@agent.version + 1}"}
                  </.button>
              <% end %>
            </div>
          </footer>
        </div>
        <div :if={!@agent} class="grid gap-3 px-4 py-4 pb-safe-sheet">
          <p :if={!@error} role="status" class="text-body-sm text-graphite">
            Reading the agent on {@instance}.
          </p>
          <.refusal :if={@error} id="edit-agent-error">{@error}</.refusal>
          <.button
            :if={@error}
            id="edit-agent-again"
            type="button"
            intent={:secondary}
            class="justify-self-start"
            phx-click="reload"
            phx-target={@myself}
          >
            Retry
          </.button>
        </div>
      </.sheet>
    </div>
    """
  end
end
