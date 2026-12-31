defmodule OnticWeb.Components.LinkedAgentSheet do
  @moduledoc """
  Edit agent on a thread of a linked machine (ontic.web.threads.req.linked_agent): the
  instructions, the login, the model, the effort and Run free, read from that machine as the
  sheet opens and saved there as the agent's next version. Archive agent and Restore act at once,
  as on the agent's own page there.

  `thread` is the slug there, or `{:agent, slug}` for an agent by itself, whose page gets
  `:edit_agent_gone` when that machine lets this one change it no more. Closing sends the page
  `:edit_agent_closed`. A close with an edit
  that is not saved asks first.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.Marks, only: [instance_tag: 1]
  import OnticWeb.ShellComponents, only: [archived_agent: 2, lamp: 1]

  alias Ontic.Harness.Models
  alias OnticWeb.ThreadLive.RemoteAgent

  @fields ~w(instructions login model effort permission)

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

  defp change(%{assigns: %{agent: nil}} = socket, _params), do: socket

  defp change(%{assigns: %{agent: agent, form: was}} = socket, params) do
    form = was |> Map.merge(Map.take(params, @fields)) |> Map.update!("instructions", &lines/1)
    form = if form["login"] == was["login"], do: form, else: fit(form, agent)
    assign(socket, form: form, dirty?: form != saved(agent), leaving?: false)
  end

  # What the picked login does not offer goes to what it does.
  defp fit(form, agent) do
    login = login(agent, form["login"])
    model = if Enum.any?(login.models, &(&1.id == form["model"])), do: form["model"]
    effort = if form["effort"] in login.efforts, do: form["effort"], else: ""
    first = with [first | _] <- login.models, do: first.id, else: ([] -> "")
    Map.merge(form, %{"login" => login.value, "model" => model || first, "effort" => effort})
  end

  defp login(agent, value),
    do:
      Enum.find(agent.logins, &(&1.value == value)) ||
        Enum.find(agent.logins, &(&1.value == agent.login))

  # A browser sends a field's line breaks as CRLF.
  defp lines(text), do: String.replace(text, "\r\n", "\n")

  defp saved(agent),
    do: %{
      "instructions" => agent.instructions,
      "login" => agent.login,
      "model" => agent.model,
      "effort" => agent.effort,
      "permission" => to_string(agent.permission)
    }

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
    socket |> show(agent) |> change(typed)
  end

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
    assigns =
      assign(assigns, :login, assigns.agent && login(assigns.agent, assigns.form["login"]))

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
        <form
          :if={@agent}
          id="edit-agent-form"
          phx-change="change"
          phx-submit="save"
          phx-target={@myself}
          phx-hook="LeaveGuard"
          data-leave="Leave and lose your edit to the agent?"
          class="flex min-h-0 flex-1 flex-col"
        >
          <div class="grid min-h-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 py-3">
            <div>
              <label for="edit-agent-instructions" class="mb-1 block text-meta font-semibold text-ink">
                Instructions
              </label>
              <.input
                bare
                type="textarea"
                id="edit-agent-instructions"
                name="instructions"
                value={@form["instructions"]}
                data-saved={@agent.instructions}
                rows="10"
                phx-debounce="200"
                dirty={@form["instructions"] != @agent.instructions}
                class="px-3 py-2 text-body-sm"
              />
            </div>
            <div class="grid grid-cols-2 gap-3">
              <.picker
                id="edit-agent-login"
                name="login"
                label="Login"
                value={@login.value}
                saved={@agent.login}
                options={for l <- @agent.logins, do: {l.label, l.value}}
                dirty={@login.value != @agent.login}
                class="col-span-full"
                label_class="mb-1 block text-meta font-semibold text-ink"
              />
              <.picker
                id="edit-agent-model"
                name="model"
                label="Model"
                value={@form["model"]}
                saved={@agent.model}
                options={for m <- @login.models, do: {m.label, m.id}}
                dirty={@form["model"] != @agent.model}
                class=""
                label_class="mb-1 block text-meta font-semibold text-ink"
              />
              <.picker
                id="edit-agent-effort"
                name="effort"
                label="Effort"
                value={@form["effort"]}
                saved={@agent.effort}
                options={
                  for level <- [nil | @login.efforts], do: {Models.effort_label(level), level || ""}
                }
                dirty={@form["effort"] != @agent.effort}
                class=""
                label_class="mb-1 block text-meta font-semibold text-ink"
              />
            </div>
            <div class="flex items-center justify-between gap-4">
              <div class="min-w-0">
                <label
                  for="edit-agent-permission"
                  class="cursor-pointer text-meta font-semibold text-ink"
                >
                  Run free
                </label>
                <p class="text-caption text-graphite">
                  {if @form["permission"] == "run_free",
                    do: "Tools run without asking you.",
                    else: "Tool calls wait for you to allow them."}
                </p>
              </div>
              <.switch
                id="edit-agent-permission"
                on={@form["permission"] == "run_free"}
                label="Run free"
                phx-click="pick_permission"
                phx-target={@myself}
                phx-value-permission={
                  if @form["permission"] == "run_free", do: "ask", else: "run_free"
                }
              />
            </div>
            <p id="edit-agent-note" class="text-caption text-graphite">
              {if @own_picks,
                do:
                  "This thread keeps its own login, model, effort and Run free. A new thread takes these. Running sessions keep the old instructions until they restart.",
                else:
                  "Run free applies at once. For the rest, running sessions keep the old version until they restart."} Tools and skills are on {@instance}.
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
                    intent={:primary}
                    disabled={!@dirty? or @busy != nil}
                  >
                    {if @busy == :save, do: "Saving", else: "Save as v#{@agent.version + 1}"}
                  </.button>
              <% end %>
            </div>
          </footer>
        </form>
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
