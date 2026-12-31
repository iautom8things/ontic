defmodule OnticWeb.AgentLive.Linked do
  @moduledoc """
  The agents of linked machines on /agents (ontic.agents.linked_pages), a list for each machine
  that is switched on. The page asks each one as it opens, and a machine that does not answer
  says so in its own list and holds up no other.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [start_async: 3]

  alias Ontic.Fleet.Remote
  alias OnticWeb.{DomainFocus, LinkedAgents, ShellComponents}

  @doc "Asks each linked machine for its agents. What was read of one stays until it answers."
  def read(socket) do
    machines = ShellComponents.linked_machines()
    was = Map.new(socket.assigns[:linked] || [])
    linked = for machine <- machines, do: {machine, was[machine] || :loading}
    Enum.reduce(machines, assign(socket, linked: linked), &ask/2)
  end

  @doc "Asks `machine` again."
  def retry(socket, machine) do
    if List.keymember?(socket.assigns.linked, machine, 0),
      do: machine |> ask(put(socket, machine, :loading)),
      else: socket
  end

  @doc "Opens New agent on `machine`, which has answered."
  def new(socket, machine) do
    if match?({_machine, {:ok, _rows}}, List.keyfind(socket.assigns.linked, machine, 0)),
      do: assign(socket, new_on: machine),
      else: socket
  end

  @doc "Closes New agent. On `:gone` the machine lets this one in no more, so its list is asked for."
  def new_closed(socket, :closed, _machine), do: assign(socket, new_on: nil)
  def new_closed(socket, :gone, machine), do: socket |> assign(new_on: nil) |> retry(machine)

  defp ask(machine, socket),
    do: start_async(socket, {:linked_agents, machine}, fn -> LinkedAgents.read_list(machine) end)

  @doc "Keeps what `machine` answered."
  def answered(socket, machine, {:ok, answer}), do: put(socket, machine, answer)
  def answered(socket, machine, {:exit, _reason}), do: put(socket, machine, {:error, :timeout})

  defp put(socket, machine, answer),
    do: update(socket, :linked, &List.keyreplace(&1, machine, 0, {machine, answer}))

  @doc "How many archived agents the machines named."
  def archived(linked),
    do: linked |> Enum.flat_map(&rows/1) |> Enum.count(& &1.archived?)

  @doc "How many of their agents the domain focus hides."
  def hidden(linked, focus) do
    {_shown, hidden} =
      linked
      |> Enum.flat_map(&rows/1)
      |> Enum.reject(& &1.archived?)
      |> DomainFocus.split(focus, & &1.domain)

    hidden
  end

  defp rows({_machine, {:ok, rows}}), do: rows
  defp rows(_other), do: []

  attr :linked, :list, required: true
  attr :focus, :any, required: true
  attr :archived?, :boolean, required: true

  def lists(assigns) do
    ~H"""
    <section
      :for={{machine, answer} = one <- @linked}
      id={"linked-agents-" <> machine}
      aria-labelledby={"linked-agents-" <> machine <> "-h"}
      class="mt-7"
    >
      <div class="mb-2 flex flex-wrap items-center justify-between gap-2 px-1">
        <h2
          id={"linked-agents-" <> machine <> "-h"}
          class="flex min-w-0 items-center gap-1.5 text-meta font-semibold text-graphite"
        >
          Agents on <.instance_tag name={machine} />
        </h2>
        <.button
          :if={match?({:ok, _rows}, answer)}
          id={"linked-agents-" <> machine <> "-new"}
          type="button"
          intent={:tertiary}
          size="sm"
          phx-click="new_linked_agent"
          phx-value-machine={machine}
          aria-haspopup="dialog"
          aria-label={"New agent on " <> machine}
        >
          <.icon name="hero-plus-mini" class="size-4" /> New agent
        </.button>
      </div>
      <.machine_list
        machine={machine}
        answer={answer}
        rows={shown(rows(one), @focus, @archived?)}
      />
    </section>
    """
  end

  defp shown(rows, focus, archived?) do
    {shown, _hidden} = DomainFocus.split(rows, focus, & &1.domain)
    {archived, active} = Enum.split_with(shown, & &1.archived?)
    {chat, others} = Enum.split_with(active, &(&1.kind == :chat))
    chat ++ others ++ if(archived?, do: archived, else: [])
  end

  attr :machine, :string, required: true
  attr :answer, :any, required: true
  attr :rows, :list, required: true

  defp machine_list(%{answer: :loading} = assigns) do
    ~H"""
    <p class="flex items-center gap-2 px-1 text-body-sm text-graphite" aria-busy="true">
      <.spinner size="sm" /> Asking {@machine}
    </p>
    """
  end

  defp machine_list(%{answer: {:error, why}} = assigns) do
    assigns = assign(assigns, why: why)

    ~H"""
    <div class="flex flex-wrap items-center gap-3 px-1">
      <p
        id={"linked-agents-" <> @machine <> "-away"}
        role="status"
        class="text-body-sm text-graphite"
      >
        {LinkedAgents.why(@why, @machine, "its agents are")}
      </p>
      <.button
        :if={@why != :updating}
        id={"linked-agents-" <> @machine <> "-retry"}
        type="button"
        intent={:secondary}
        size="sm"
        phx-click="retry_linked_agents"
        phx-value-machine={@machine}
      >
        Try again
      </.button>
    </div>
    """
  end

  defp machine_list(%{rows: []} = assigns) do
    ~H"""
    <p class="px-1 text-body-sm text-graphite">No agents to show.</p>
    """
  end

  defp machine_list(assigns) do
    ~H"""
    <div class="overflow-hidden rounded-xl border border-line bg-raised shadow-hairline">
      <.link
        :for={agent <- @rows}
        navigate={opens(@machine, agent)}
        id={"linked-agent-" <> Remote.key(@machine, agent.slug)}
        class="group flex min-h-(--o-row-lg) items-center gap-3 border-t border-line px-4 py-2.5 transition-colors duration-(--o-dur-fast) first:border-t-0 hover:bg-hover"
      >
        <.agent_mark mark={Ontic.Agents.Icon.mark_for(agent)} />
        <span class="flex min-w-0 flex-1 flex-col gap-0.5">
          <span class="flex flex-wrap items-center gap-2">
            <b class="truncate text-body-sm leading-meta font-semibold">{agent.name}</b>
            <ShellComponents.lamp
              :if={agent.archived?}
              kind="quiet"
              variant={:text}
              class="shrink-0"
            >
              Archived
            </ShellComponents.lamp>
          </span>
          <.runs_on :if={agent.runs} {agent.runs} class="truncate text-meta text-graphite" />
        </span>
        <span class="shrink-0 rounded-xs bg-well px-2 py-0.5 text-caption font-semibold text-graphite max-desk:hidden">
          {tag(agent)}
        </span>
        <.icon
          name="hero-chevron-right-mini"
          class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-hover:translate-x-0.5"
        />
      </.link>
    </div>
    """
  end

  # Of an agent of an opened project only its thread is open to this machine.
  defp opens(machine, %{shared?: true, slug: slug}), do: Remote.thread_path(machine, slug)
  defp opens(machine, %{slug: slug}), do: Remote.agent_path(machine, slug)

  defp tag(%{kind: :worker_template}), do: "Worker template"
  defp tag(%{kind: :system}), do: "System agent"
  defp tag(%{project: %{name: name}}), do: name
  defp tag(_agent), do: "No project"
end
