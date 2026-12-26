defmodule OnticWeb.CommandSheet do
  @moduledoc """
  The form of a command routine, with Test on the draft (ontic.command_routines.req.page).
  Schedules and the routine's own page show it.

  The parent gives `routine` (nil for a new one), `draft` (params to start from),
  `agents`, `focus` and, when it takes the place of another sheet, that one's id
  as `stand_in`. It passes what it hears from `Ontic.CommandRoutines.topic/0` to
  `hear/1`. The component answers with
  `{:command_sheet, :closed | {:to_prompt, params} | {:saved, routine} | {:deleted, routine}}`,
  where the params are the name and the time, which a switch to a prompt keeps.

  Test runs the draft as it stands, saved or not, and shows how it went above the
  buttons, so the command and its error are on the screen together. The finished
  tests of a new routine become its first runs when it is saved. Whatever closes the
  drawer stops a test that is going on. A lost connection does not.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.CommandComponents,
    only: [command_log: 1, exit_words: 2, limit_words: 1]

  import OnticWeb.Components.ScheduleComponents,
    only: [agent_pick: 1, delivery_pick: 1, sheet_head: 1, what_runs: 1, when_field: 1]

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.{Activity, Agents, CommandRoutines, Paths, Stamp}
  alias Ontic.CommandRoutines.{Environment, Limits, Log, Routine, Run, Tell}
  alias Ontic.Ops.Disk
  alias OnticWeb.{CadenceForm, DomainFocus}

  @id "command-sheet"
  @new_cron "30 8 * * 1-5"
  @test_lines 20

  @fields ~w(name script folder environment time_limit_minutes retries retry_minutes
             agent_id instruction delivery domain)

  # The fields a save can refuse, top to bottom, with what takes the focus.
  @spots [
    script: "#command_script",
    name: "#command_name",
    cron: "#command-cron",
    agent_id: "#command-agent-button",
    instruction: "#command_instruction",
    folder: "#command_folder",
    environment: "#command_environment",
    domain: "#command-domain button"
  ]

  @doc "The component's id. A page shows one at a time."
  @spec id() :: String.t()
  def id, do: @id

  @doc "Hands a routine message from the parent's `handle_info/2` to the open sheet."
  @spec hear(message :: tuple()) :: :ok
  def hear(message) do
    send_update(__MODULE__, id: @id, heard: message)
    :ok
  end

  @doc "What the page says after a save. `run` is the routine's newest run, or nil."
  @spec saved_words(Routine.t(), Run.t() | nil, DateTime.t()) :: String.t()
  def saved_words(routine, run, now \\ DateTime.utc_now()) do
    cond do
      run && Run.open?(run) -> "Saved. The run that is going on keeps the old command."
      routine.cron == nil -> "Saved. It runs when you or an agent starts it."
      not routine.enabled -> "Saved. It is paused."
      run && run.trigger != "test" -> "Saved. Next run #{Stamp.at(routine.next_run_at, now)}."
      true -> "Saved. First run #{Stamp.at(routine.next_run_at, now)}."
    end
  end

  @doc """
  A name from the first words of a script: its first line that does something, up to
  the first option. `"cd ~/app && mix test --stale"` gives "Mix test".
  """
  @spec name_from(String.t()) :: String.t()
  def name_from(script) do
    commands =
      script
      |> String.split(["\r\n", "\n"])
      |> Enum.reject(&String.starts_with?(String.trim(&1), "#"))
      |> Enum.flat_map(&String.split(&1, ["&&", ";"]))
      |> Enum.map(&(&1 |> String.split() |> command()))
      |> Enum.reject(&(&1 == []))

    case Enum.find(commands, &(hd(&1) not in ~w(echo printf sleep))) || List.first(commands) do
      nil ->
        ""

      [program | arguments] ->
        sentence([Path.rootname(Path.basename(program), ".sh") | arguments])
    end
  end

  # The words that run something. A line that only prepares the next ones has none.
  @prepares ~w(set cd export source . if for while until case fi done esac exit })

  defp command([word | rest]) when word in ~w(then do else { !), do: command(rest)
  defp command([word | _rest]) when word in @prepares, do: []

  defp command([word | rest]) do
    if word =~ ~r/\A\w+=/,
      do: command(rest),
      else: [word | rest |> Enum.take_while(&(&1 =~ ~r/\A[\w.]/)) |> Enum.take(3)]
  end

  defp command([]), do: []

  defp sentence(words) do
    {initial, rest} = words |> Enum.join(" ") |> String.split_at(1)
    String.slice(String.upcase(initial) <> rest, 0, Limits.name_characters())
  end

  ## Open

  @impl Phoenix.LiveComponent
  def update(%{heard: message}, socket), do: {:ok, heard(socket, message)}

  def update(assigns, %{assigns: %{params: _open}} = socket),
    do: {:ok, assign(socket, agents: views(assigns.agents), focus: assigns.focus)}

  def update(assigns, socket) do
    routine = assigns.routine
    params = params(routine || %Routine{cron: @new_cron}) |> Map.merge(assigns[:draft] || %{})

    {:ok,
     socket
     |> assign(
       id: assigns.id,
       routine: routine,
       agents: views(assigns.agents),
       focus: assigns.focus,
       stand_in: assigns[:stand_in],
       saved_script: (routine && routine.script) || "",
       named?: params["name"] != "",
       both_domains?: CommandRoutines.place(nil, nil) == {:error, :pick_domain},
       running?: running?(routine),
       starts_with: Environment.base(),
       params: params,
       action: nil,
       unused: %{},
       more?: false,
       folder: nil,
       refusal: nil,
       secret: nil,
       spot: nil,
       leaving?: false,
       test: nil,
       tests: []
     )
     |> pick_domain()
     |> then(&assign(&1, more?: more?(&1.assigns.params)))
     |> refuse_agent()
     |> check_folder()
     |> redraft(%{}, :keep)}
  end

  defp params(%Routine{} = routine) do
    Map.merge(CadenceForm.params(routine.cron), %{
      "name" => routine.name || "",
      "script" => routine.script || "",
      "folder" => routine.folder,
      "environment" => routine.environment,
      "time_limit_minutes" => to_string(routine.time_limit_minutes),
      "retries" => to_string(routine.retries),
      "retry_minutes" => to_string(routine.retry_minutes),
      "agent_id" => routine.agent_id || "",
      "instruction" => routine.instruction || "",
      "delivery" => to_string(routine.delivery),
      "domain" => to_string(routine.domain)
    })
  end

  # A result nobody but the owner hears still counts as work or personal. The focus
  # says which. Under All it is personal, the side no work session can read.
  defp pick_domain(%{assigns: %{params: %{"domain" => ""} = params, focus: focus}} = socket) do
    domain = with :all <- DomainFocus.wall(focus), do: :personal
    assign(socket, params: %{params | "domain" => to_string(domain)})
  end

  defp pick_domain(socket), do: socket

  # The page's own views of its chat agents, or the agents themselves.
  defp views(agents) do
    for agent <- agents do
      case agent do
        %Agents.Agent{} ->
          %{
            id: agent.id,
            slug: agent.slug,
            name: agent.name,
            mark: Agents.Icon.mark_for(agent),
            domain: nil
          }

        view ->
          view
      end
    end
  end

  defp running?(nil), do: false

  defp running?(%Routine{id: id}) do
    case CommandRoutines.latest_runs([id]) do
      %{^id => run} -> Run.open?(run)
      _none -> false
    end
  end

  ## Edit

  @impl Phoenix.LiveComponent
  def handle_event("validate", %{"command" => changes} = event, socket) do
    socket =
      if event["_target"] == ["command", "name"],
        do: assign(socket, named?: String.trim(changes["name"] || "") != ""),
        else: socket

    {:noreply, socket |> redraft(changes, :validate) |> check_folder()}
  end

  def handle_event("pick_kind", %{"kind" => "prompt"}, %{assigns: %{routine: nil}} = socket) do
    kept = Map.take(socket.assigns.params, ["name" | CadenceForm.keys()])
    kept = if kept["preset"] == "started", do: Map.delete(kept, "preset"), else: kept
    kept = if socket.assigns.named?, do: kept, else: Map.delete(kept, "name")
    {:noreply, socket |> stop_test() |> tell({:to_prompt, kept})}
  end

  def handle_event("pick_kind", _params, socket), do: {:noreply, socket}

  def handle_event("pick_cadence", %{"preset" => preset}, socket),
    do: {:noreply, redraft(socket, %{"preset" => preset}, :keep)}

  def handle_event("pick_agent", %{"agent_id" => id}, socket),
    do: {:noreply, socket |> redraft(%{"agent_id" => id}, :keep) |> refuse_agent()}

  def handle_event("pick_delivery", %{"delivery" => delivery}, socket),
    do: {:noreply, redraft(socket, %{"delivery" => delivery}, :keep)}

  def handle_event("pick_domain", %{"domain" => domain}, socket),
    do: {:noreply, redraft(socket, %{"domain" => domain}, :keep)}

  ## Save, delete and close

  def handle_event("save", %{"command" => changes}, socket),
    do: {:noreply, socket |> redraft(changes, :validate) |> save([])}

  def handle_event("save_anyway", _params, socket),
    do: {:noreply, save(socket, allow_secret: true)}

  def handle_event("delete", _params, %{assigns: %{routine: %Routine{} = routine}} = socket) do
    {:ok, routine} = CommandRoutines.delete(routine)
    {:noreply, tell(socket, {:deleted, routine})}
  end

  # A tap beside the drawer or Escape could cost a script nobody saved, so it asks.
  # Cancel, the X and Leave mean it.
  def handle_event("dismiss", _params, socket) do
    if dirty?(socket.assigns),
      do: {:noreply, assign(socket, leaving?: true)},
      else: handle_event("close", %{}, socket)
  end

  def handle_event("stay", _params, socket), do: {:noreply, assign(socket, leaving?: false)}

  def handle_event("close", _params, socket),
    do: {:noreply, socket |> stop_test() |> tell(:closed)}

  ## Test

  def handle_event("test", _params, socket) do
    draft = draft(socket.assigns)
    opts = if routine = socket.assigns.routine, do: [routine_id: routine.id], else: []

    case CommandRoutines.test(attrs(socket.assigns), opts) do
      {:ok, run} ->
        path = run |> Environment.build("/", nil) |> List.keyfind("PATH", 0, {"PATH", nil})

        {:noreply,
         assign(socket,
           test: %{run: run, tail: tail(run), said: nil, draft: draft, path: elem(path, 1)}
         )}

      {:error, {:running, _run}} ->
        {:noreply, assign(socket, test: {:refused, "It is running now. Stop it first or wait."})}

      {:error, {:refused, text}} ->
        {:noreply, assign(socket, test: {:refused, text})}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, socket |> assign(test: nil) |> refuse(changeset)}
    end
  end

  def handle_event("stop_test", _params, socket), do: {:noreply, stop_test(socket)}

  @impl Phoenix.LiveComponent
  def handle_async(:folder, {:ok, found}, socket) do
    {:noreply, update(socket, :folder, fn {folder, _found} -> {folder, found} end)}
  end

  def handle_async(:folder, {:exit, _reason}, socket), do: {:noreply, socket}

  defp tell(socket, message) do
    send(self(), {:command_sheet, message})
    socket
  end

  ## The draft

  # A pick (:keep) leaves the form's action and the fields it has not touched as the
  # last change left them, so a field they have not reached shows no error yet.
  defp redraft(socket, changes, action) do
    %{params: before, routine: routine} = socket.assigns

    {action, unused} =
      case action do
        :keep ->
          {socket.assigns.action, socket.assigns.unused}

        action ->
          {action, Map.filter(changes, fn {key, _} -> String.starts_with?(key, "_unused_") end)}
      end

    params =
      before
      |> Map.merge(Map.take(changes, @fields ++ CadenceForm.keys()))
      |> name(socket.assigns.named?)

    now = DateTime.utc_now()
    socket = assign(socket, params: params, action: action, unused: unused)
    changeset = change(socket.assigns, routine, now)

    assign(socket,
      form: to_form(%{changeset | action: action}, as: "command"),
      preview: CadenceForm.preview(params, now),
      secret: if(params == before, do: socket.assigns.secret),
      leaving?: false,
      test: if(params == before, do: socket.assigns.test, else: outdated(socket.assigns.test))
    )
  end

  defp name(params, true), do: params
  defp name(params, false), do: %{params | "name" => name_from(params["script"])}

  # A change makes "It worked" untrue. An error stays while they fix it.
  defp outdated(%{run: run} = test), do: if(Run.state(run) != :ok, do: test)
  defp outdated(_refused), do: nil

  defp change(assigns, routine, now),
    do:
      CommandRoutines.change(
        routine || %Routine{},
        Map.merge(attrs(assigns), assigns.unused),
        now
      )

  # What the context takes. A routine an agent hears counts as that agent does.
  defp attrs(%{params: params} = assigns) do
    params
    |> Map.take(@fields)
    |> Map.put("cron", CadenceForm.cron(params))
    |> Map.update!("agent_id", &if(&1 != "", do: &1))
    |> Map.put("domain", if(domain?(assigns), do: params["domain"]))
  end

  defp domain?(%{both_domains?: both?, params: params}), do: both? and params["agent_id"] == ""

  defp draft(assigns),
    do: assigns |> change(assigns.routine, DateTime.utc_now()) |> Ecto.Changeset.apply_changes()

  defp dirty?(%{params: params, saved_script: saved}),
    do: String.replace(params["script"], "\r\n", "\n") != saved

  defp refuse_agent(%{assigns: %{params: %{"agent_id" => ""}}} = socket),
    do: assign(socket, refusal: nil)

  defp refuse_agent(%{assigns: %{params: %{"agent_id" => id}}} = socket) do
    case CommandRoutines.place(id, nil) do
      {:error, {:refused, text}} -> assign(socket, refusal: text)
      _placed -> assign(socket, refusal: nil)
    end
  end

  # The disk is asked beside the form, since a folder on a sleeping volume can take
  # seconds to answer.
  defp check_folder(
         %{assigns: %{params: %{"folder" => folder}, folder: {folder, _found}}} = socket
       ),
       do: socket

  defp check_folder(%{assigns: %{params: %{"folder" => folder}}} = socket) do
    path = folder |> String.trim() |> Paths.expand_home(Paths.home())

    socket
    |> assign(folder: {folder, nil})
    |> start_async(:folder, fn ->
      case Disk.stat(path) do
        {:ok, %{type: :directory}} -> :there
        {:ok, _file} -> :missing
        {:error, reason} when reason in [:enoent, :enotdir] -> :missing
        {:error, _no_answer} -> nil
      end
    end)
  end

  defp save(socket, opts) do
    %{routine: routine, tests: tests} = socket.assigns
    attrs = attrs(socket.assigns)

    result =
      if routine,
        do: CommandRoutines.update(routine, attrs, opts),
        else: CommandRoutines.create(attrs, [tests: tests] ++ opts)

    case result do
      {:ok, saved} -> socket |> stop_test() |> tell({:saved, saved})
      {:error, reason} -> refuse(socket, reason)
    end
  end

  defp refuse(socket, %Ecto.Changeset{} = changeset) do
    refused = Enum.find(Keyword.keys(@spots), &Keyword.has_key?(changeset.errors, &1))

    socket
    |> assign(form: to_form(%{changeset | action: :save}, as: "command"))
    |> spot(refused)
  end

  defp refuse(socket, {:secret, field, text}),
    do: socket |> assign(secret: {field, text}) |> spot(field)

  defp refuse(socket, {:refused, text}), do: socket |> assign(refusal: text) |> spot(:agent_id)
  defp refuse(socket, :pick_domain), do: spot(socket, :domain)

  # A new number makes a new element, whose mount moves the focus again.
  defp spot(socket, nil), do: socket

  defp spot(socket, field),
    do: assign(socket, spot: {System.unique_integer([:positive]), @spots[field]})

  ## The test that is going on

  defp heard(socket, {:command_routine, routine_id, run_id}) do
    routine = socket.assigns.routine
    socket = if testing?(socket, run_id), do: read_test(socket), else: socket

    if routine && routine.id == routine_id,
      do: assign(socket, running?: running?(routine)),
      else: socket
  end

  defp heard(socket, {:command_log, run_id, _line}) do
    if testing?(socket, run_id),
      do: update(socket, :test, &%{&1 | tail: tail(&1.run)}),
      else: socket
  end

  defp heard(socket, _other), do: socket

  defp testing?(%{assigns: %{test: %{run: %{id: id}}}}, id), do: true
  defp testing?(_socket, _run_id), do: false

  defp read_test(%{assigns: %{test: test}} = socket) do
    case CommandRoutines.get_run(test.run.id) do
      nil ->
        assign(socket, test: nil)

      run ->
        test = %{test | run: run, tail: tail(run), said: said(test.draft, run)}
        ended = if Run.open?(run), do: [], else: [run.id]
        assign(socket, test: test, tests: Enum.uniq(ended ++ socket.assigns.tests))
    end
  end

  # What the run would have told, had it been no test.
  defp said(%Routine{agent_id: nil}, %Run{result: text}), do: if(text not in [nil, ""], do: text)
  defp said(%Routine{} = draft, run), do: if(Run.state(run) == :ok, do: Tell.preview(draft, run))

  defp stop_test(%{assigns: %{test: %{run: run}}} = socket) do
    if Run.open?(run), do: CommandRoutines.stop(run.id, :owner)
    socket
  end

  defp stop_test(socket), do: socket

  defp tail(run), do: Log.tail(run, @test_lines)

  ## Render

  @impl Phoenix.LiveComponent
  def render(assigns) do
    agent = Enum.find(assigns.agents, &(&1.id == assigns.params["agent_id"]))
    assigns = assign(assigns, agent: agent, blank?: String.trim(assigns.params["script"]) == "")

    ~H"""
    <div id={@id}>
      <.sheet
        id="command-form-sheet"
        close={JS.push("dismiss", target: @myself)}
        stand_in={@stand_in}
        desk={:drawer}
        resizable
        detents={[:large]}
        pad={false}
        focus="#command_script"
        role="dialog"
        aria-labelledby="command-sheet-title"
      >
        <.form
          for={@form}
          id="command-form"
          phx-hook="LeaveGuard"
          data-leave="Leave without saving this command?"
          phx-change="validate"
          phx-submit="save"
          phx-target={@myself}
          class="flex min-h-0 flex-1 flex-col"
        >
          <.sheet_head id="command" new={!@routine} close={JS.push("close", target: @myself)} />
          <div
            id="command-sheet-body"
            class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-5 overflow-y-auto overscroll-contain px-4 pt-4 pb-6"
          >
            <input type="hidden" name="command[agent_id]" value={@params["agent_id"]} />
            <input type="hidden" name="command[delivery]" value={@params["delivery"]} />
            <input type="hidden" name="command[domain]" value={@params["domain"]} />
            <span
              :if={@spot}
              id={"command-spot-#{elem(@spot, 0)}"}
              hidden
              phx-mounted={show_field(elem(@spot, 1))}
            >
            </span>

            <.what_runs
              id="command-kind"
              value="command"
              fixed={@routine != nil}
              phx-target={@myself}
            />

            <div class="grid">
              <.input
                field={@form[:script]}
                value={@params["script"]}
                type="textarea"
                label="Command"
                rows="6"
                class="font-mono"
                phx-debounce="200"
                data-saved={dirty?(assigns) && @saved_script}
                {verbatim()}
              />
              <p class="text-meta text-graphite">
                Runs with bash and stops at the first line that fails. Start with
                <code class="font-mono">#!</code>
                for another language. On a Mac this is bash 3.2, so start with
                <code class="font-mono">#!/usr/bin/env bash</code>
                if you need a newer one.
              </p>
              <.secret_note field={:script} secret={@secret} target={@myself} />
            </div>

            <div class="grid">
              <.input
                field={@form[:name]}
                value={@params["name"]}
                label="Name"
                autocomplete="off"
              />
              <.secret_note field={:name} secret={@secret} target={@myself} />
            </div>

            <.when_field
              id="command"
              params={@params}
              preview={@preview}
              started
              phx-target={@myself}
            >
              Runs up to two hours late if this Mac was asleep, else skips. It does not wake the Mac.
            </.when_field>

            <div class="grid gap-1.5">
              <span class="text-meta font-semibold text-ink-2">Who hears about it</span>
              <.agent_pick
                id="command-agent"
                label="Who hears about it"
                agents={@agents}
                value={@params["agent_id"]}
                owner="Me, on Home"
                target={@myself}
              />
              <.refusal :if={@refusal} id="command-refusal">{@refusal}</.refusal>
              <p id="command-hears" class="text-meta text-graphite">{hears_words(@agent)}</p>
            </div>

            <div :if={@agent} class="grid">
              <.input
                field={@form[:instruction]}
                value={@params["instruction"]}
                type="textarea"
                label="What should they do with it?"
                placeholder="Tell me what it says in a few plain lines."
                rows="2"
                phx-debounce="200"
              />
              <.secret_note field={:instruction} secret={@secret} target={@myself} />
            </div>

            <.delivery_pick
              :if={@agent}
              id="command-delivery"
              label="Where it lands"
              value={@params["delivery"]}
              help={delivery_words(@params["delivery"], @agent)}
              phx-target={@myself}
            />

            <div class="grid gap-1 border-t border-line pt-3">
              <.fold id="command-more" label="More" detail={more_words(assigns)} open={@more?}>
                <.more_fields
                  form={@form}
                  params={@params}
                  folder_missing={match?({_folder, :missing}, @folder)}
                  secret={@secret}
                  starts_with={@starts_with}
                  domain={domain?(assigns)}
                  target={@myself}
                />
              </.fold>
              <.fold id="command-reports" label="How a command reports back">
                <.reports_back />
              </.fold>
            </div>
          </div>

          <div id="command-foot" class="shrink-0 border-t border-line">
            <.leave_note :if={@leaving?} target={@myself} />
            <.test_tray
              :if={!@leaving? && !@blank?}
              test={@test}
              agent={@agent}
              target={@myself}
            />
            <footer :if={!@leaving?} class="flex items-center gap-2 px-4 py-3 pb-safe-sheet">
              <.button
                :if={@routine}
                id="command-delete"
                type="button"
                intent={:tertiary}
                class="-ml-2.5"
                phx-click="delete"
                phx-target={@myself}
              >
                {if @running?, do: "Stop and delete", else: "Delete"}
              </.button>
              <span class="flex-1"></span>
              <.button
                id="command-cancel"
                type="button"
                intent={:tertiary}
                class={@routine && "max-desk:hidden"}
                phx-click="close"
                phx-target={@myself}
              >
                Cancel
              </.button>
              <.button
                id="command-test-run"
                type="button"
                phx-click="test"
                phx-target={@myself}
                phx-disable-with="Starting"
                disabled={@blank? || match?(%{run: %{finished_at: nil}}, @test)}
              >
                Test
              </.button>
              <.button id="command-save" type="submit" intent={:primary} phx-disable-with="Saving">
                Save schedule
              </.button>
            </footer>
          </div>
        </.form>
      </.sheet>
    </div>
    """
  end

  # A phone would capitalize a command and correct its spelling.
  defp verbatim, do: %{autocapitalize: "off", autocorrect: "off", spellcheck: "false"}

  # Opens More when the field sits in it, then focuses it, which scrolls it into view.
  defp show_field(selector) do
    JS.dispatch("click", to: "#command-more:not([open]):has(#{selector}) > summary")
    |> JS.focus(to: selector)
  end

  defp hears_words(nil),
    do: "When the command has something to say, it waits for you on Home. No agent runs."

  defp hears_words(agent),
    do:
      "#{agent.name} gets a message when the command has something to say, when it starts to fail " <>
        "and when it works again. A quiet run costs nothing."

  defp delivery_words("main_chat", agent), do: "Every message lands in #{agent.name}'s main chat."

  defp delivery_words(_own, _agent),
    do: "Every message lands in one thread named after this routine."

  attr :field, :atom, required: true
  attr :secret, :any, required: true, doc: "the field a save found a secret in and what it says"
  attr :target, :any, required: true

  defp secret_note(assigns) do
    ~H"""
    <div :if={match?({field, _text} when field == @field, @secret)} class="mt-2 grid gap-2">
      <.refusal id="command-secret">{elem(@secret, 1)}</.refusal>
      <.button
        id="command-save-anyway"
        type="button"
        size="sm"
        class="justify-self-start"
        phx-click="save_anyway"
        phx-target={@target}
        phx-disable-with="Saving"
      >
        Save anyway
      </.button>
    </div>
    """
  end

  attr :target, :any, required: true

  defp leave_note(assigns) do
    ~H"""
    <div
      id="command-leave"
      role="alert"
      class="flex flex-wrap items-center gap-2 px-4 py-3 pb-safe-sheet"
    >
      <p class="min-w-0 flex-1 text-body-sm text-ink">This command is not saved.</p>
      <.button type="button" intent={:tertiary} phx-click="close" phx-target={@target}>Leave</.button>
      <.button type="button" phx-click="stay" phx-target={@target}>Keep editing</.button>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :detail, :string, default: nil, doc: "what it holds, while it is closed"
  attr :open, :boolean, default: false, doc: "how it starts; the browser holds it after that"
  slot :inner_block, required: true

  defp fold(assigns) do
    ~H"""
    <details id={@id} open={@open} phx-mounted={JS.ignore_attributes("open")} class="min-w-0">
      <summary class="flex min-h-(--o-hit) min-w-0 cursor-pointer list-none items-center gap-1.5 text-meta font-semibold text-ink-2 hover:text-ink desk:min-h-(--o-control-sm) [&::-webkit-details-marker]:hidden">
        <.icon
          name="hero-chevron-right-micro"
          class="-ml-1 size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) [details[open]>summary>&]:rotate-90"
        />
        <span class="shrink-0">{@label}</span>
        <span
          :if={@detail}
          data-detail
          class="min-w-0 truncate font-normal text-graphite [details[open]>summary>&]:hidden"
        >
          {@detail}
        </span>
      </summary>
      <div class="pt-2 pb-3">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  ## More

  @limits [10, 30, 60, 120, 240, 480, 1440]
  @waits [1, 5, 15, 30, 60]

  attr :form, Phoenix.HTML.Form, required: true
  attr :params, :map, required: true
  attr :folder_missing, :boolean, required: true
  attr :secret, :any, required: true
  attr :starts_with, :list, required: true
  attr :domain, :boolean, required: true, doc: "whether the owner says what it counts as"
  attr :target, :any, required: true

  defp more_fields(assigns) do
    ~H"""
    <div class="grid grid-cols-1 gap-4">
      <div class="grid">
        <.input
          field={@form[:folder]}
          value={@params["folder"]}
          label="Folder"
          class="font-mono"
          autocomplete="off"
          phx-debounce="200"
          {verbatim()}
        />
        <p :if={@folder_missing} id="command-folder-missing" class="text-meta text-ink-2">
          That folder is not there right now.
        </p>
      </div>
      <div class="grid">
        <.input
          field={@form[:environment]}
          value={@params["environment"]}
          type="textarea"
          label="Environment"
          rows="3"
          class="font-mono"
          phx-debounce="200"
          {verbatim()}
        />
        <p class="text-meta text-graphite">
          One NAME=value per line. $HOME and $PATH work, everything else is taken as written. Keep passwords out.
        </p>
        <.secret_note field={:environment} secret={@secret} target={@target} />
        <.fold id="command-starts-with" label="What it starts with">
          <dl class="grid gap-1 rounded-md bg-well px-3 py-2 font-mono text-code text-ink">
            <div :for={{name, value} <- @starts_with} class="min-w-0">
              <dt class="text-graphite">{name}</dt>
              <dd :for={line <- value_lines(name, value)} class="wrap-anywhere">{line}</dd>
            </div>
          </dl>
        </.fold>
      </div>
      <div class="grid items-start gap-x-3 gap-y-4 desk:grid-cols-2">
        <div class="grid gap-2">
          <.picker
            id="command-limit"
            name="command[time_limit_minutes]"
            label="Stop it after"
            value={@params["time_limit_minutes"]}
            options={limits(@params["time_limit_minutes"])}
            class={nil}
          />
          <p class="text-meta text-graphite">Counts only while this Mac is awake.</p>
        </div>
        <div class="grid gap-2">
          <.picker
            id="command-retries"
            name="command[retries]"
            label="If it fails"
            value={@params["retries"]}
            options={[
              {"Leave it", "0"},
              {"Try once more", "1"},
              {"Try 2 more times", "2"},
              {"Try 3 more times", "3"}
            ]}
            class={nil}
          />
          <.picker
            :if={@params["retries"] != "0"}
            id="command-wait"
            name="command[retry_minutes]"
            label="After"
            value={@params["retry_minutes"]}
            options={waits(@params["retry_minutes"])}
            class={nil}
          />
        </div>
      </div>
      <div :if={@domain} class="grid gap-1.5">
        <span class="text-meta font-semibold text-ink-2">Counts as</span>
        <.segmented
          id="command-domain"
          label="Counts as"
          value={@params["domain"]}
          name="domain"
          on_pick="pick_domain"
          options={[%{value: "work", label: "Work"}, %{value: "personal", label: "Personal"}]}
          phx-target={@target}
        />
      </div>
    </div>
    """
  end

  defp value_lines("PATH", value), do: String.split(value, ":", trim: true)
  defp value_lines(_name, value), do: [value]

  # A routine an agent proposed can hold a number that is not on the list.
  defp limits(current), do: for(m <- with_current(@limits, current), do: {limit_words(m), "#{m}"})
  defp waits(current), do: for(m <- with_current(@waits, current), do: {"#{m} min", "#{m}"})

  defp with_current(minutes, current),
    do: [String.to_integer(current) | minutes] |> Enum.uniq() |> Enum.sort()

  # Closed, More says what it holds, and it opens by itself when that is not usual.
  defp more_words(%{params: params} = assigns) do
    [
      if(params["folder"] in ["", "~"], do: "Home folder", else: params["folder"]),
      count(environment_names(params), "variable"),
      limit_words(String.to_integer(params["time_limit_minutes"])) <> " limit",
      if(params["retries"] == "0",
        do: "no retries",
        else: count(params["retries"], "retry", "retries")
      ),
      domain?(assigns) && "counts as " <> params["domain"]
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  defp more?(params) do
    usual = params(%Routine{})
    Enum.any?(~w(folder environment time_limit_minutes retries), &(params[&1] != usual[&1]))
  end

  defp environment_names(params),
    do: params["environment"] |> Environment.names() |> String.split("\n", trim: true) |> length()

  defp count(n, one, many \\ nil)
  defp count(0, _one, _many), do: nil
  defp count(n, one, _many) when n in [1, "1"], do: "1 " <> one
  defp count(n, one, many), do: "#{n} #{many || one <> "s"}"

  ## How a command reports back

  @example ~S(echo "3 suites failed: a, b, c" >> "${ONTIC_RESULT:-/dev/null}")

  defp reports_back(assigns) do
    assigns = assign(assigns, :example, @example)

    ~H"""
    <div class="grid gap-2">
      <div class="flex min-w-0 items-start gap-1 rounded-md bg-well py-1.5 pr-1.5 pl-3">
        <code
          id="command-example"
          class="min-w-0 flex-1 py-1 font-mono text-code text-ink wrap-anywhere"
        >
          {@example}
        </code>
        <.button type="button" intent={:tertiary} size="xs" data-copy={@example}>
          <span data-copy-label>Copy</span>
        </.button>
      </div>
      <p class="text-meta text-graphite">
        Write only when there is something to say, and name what changed. The first line is the
        headline. The same text is not sent twice within 6 days.
      </p>
    </div>
    """
  end

  ## Test

  attr :test, :any, required: true
  attr :agent, :any, required: true
  attr :target, :any, required: true

  defp test_tray(%{test: nil} = assigns) do
    ~H"""
    <p id="command-test" class="px-4 pt-3 text-meta text-graphite">
      Test really runs it once, now, with the same bare environment as at night.
    </p>
    """
  end

  defp test_tray(%{test: {:refused, _text}} = assigns) do
    ~H"""
    <div id="command-test" class="px-4 pt-3">
      <.refusal id="command-test-refused">{elem(@test, 1)}</.refusal>
    </div>
    """
  end

  defp test_tray(assigns) do
    run = assigns.test.run
    assigns = assign(assigns, run: run, state: Run.state(run), open?: Run.open?(run))

    ~H"""
    <section
      id="command-test"
      aria-label="Test"
      class="grid max-h-72 grid-cols-1 gap-2 overflow-y-auto overscroll-contain px-4 pt-3 desk:max-h-96"
    >
      <div class="flex min-w-0 items-center justify-between gap-2">
        <p id="command-test-state" role="status" class="min-w-0 text-body-sm text-ink">
          <.test_words run={@run} state={@state} />
        </p>
        <.button
          :if={@open?}
          id="command-test-stop"
          type="button"
          size="sm"
          phx-click="stop_test"
          phx-target={@target}
          disabled={@state == :stopping}
        >
          Stop
        </.button>
      </div>
      <.said :if={@state == :ok} agent={@agent} text={@test.said} />
      <.missing_program
        :if={@state == :failed && @run.exit_code == 127}
        folders={@run.exit_code |> exit_words(@test.path) |> elem(1)}
      />
      <.test_log :if={@state != :ok} run={@run} tail={@test.tail} />
      <.fold
        :if={@state == :ok && @test.tail.text != ""}
        id="command-test-printed"
        label="What it printed"
      >
        <.test_log run={@run} tail={@test.tail} />
      </.fold>
    </section>
    """
  end

  attr :run, Run, required: true
  attr :tail, :map, required: true

  defp test_log(assigns) do
    ~H"""
    <.command_log
      id="command-test-log"
      run={@run}
      tail={@tail}
      following?={Run.open?(@run)}
      class="[&_[data-log-box]]:max-h-36 desk:[&_[data-log-box]]:max-h-56"
    />
    """
  end

  attr :run, Run, required: true
  attr :state, :atom, required: true

  defp test_words(%{state: :stopping} = assigns) do
    ~H"""
    <.lamp kind="live" variant={:text} size="body" class="align-bottom">Stopping</.lamp>
    It gets 30 seconds to clean up.
    """
  end

  defp test_words(%{state: state} = assigns) when state in [:starting, :running, :waiting] do
    ~H"""
    <.lamp kind="live" variant={:text} size="body" class="align-bottom">
      Testing for
      <OnticWeb.ThreadComponents.clock
        id={"command-test-clock-" <> @run.id}
        since={@run.started_at || @run.inserted_at}
        long
      />
    </.lamp>
    """
  end

  defp test_words(%{state: :ok} = assigns) do
    ~H"""
    <.lamp kind="done" variant={:text} size="body" class="align-bottom">It worked.</.lamp>
    {took(@run)}exit code 0.
    """
  end

  defp test_words(%{state: :stopped} = assigns) do
    ~H"""
    <.lamp kind="quiet" variant={:text} size="body" class="align-bottom">You stopped it.</.lamp>
    """
  end

  defp test_words(assigns) do
    {head, meaning} = broke(assigns.run)
    assigns = assign(assigns, head: head, meaning: meaning)

    ~H"""
    <.lamp kind="stuck" variant={:text} size="body" class="align-bottom whitespace-normal!">
      {@head}
    </.lamp>
    {@meaning}
    """
  end

  defp took(%Run{started_at: %DateTime{} = from, finished_at: %DateTime{} = to}),
    do: Activity.duration(max(DateTime.diff(to, from, :millisecond), 100)) <> ", "

  defp took(_run), do: ""

  # The code once, then what it means when it means more than a failure.
  defp broke(%Run{outcome: "failed", exit_code: code}) when is_integer(code) do
    {words, _folders} = exit_words(code, nil)

    meaning =
      if words != "Exit code #{code}.", do: String.replace(words, " (exit code #{code})", "")

    {"It failed with exit code #{code}.", meaning}
  end

  defp broke(%Run{reason: reason}), do: {reason || "It failed.", nil}

  attr :agent, :any, required: true
  attr :text, :string, required: true

  defp said(%{text: nil} = assigns) do
    ~H"""
    <p id="command-test-said" class="text-body-sm text-ink-2">It had nothing to say.</p>
    """
  end

  defp said(assigns) do
    ~H"""
    <div id="command-test-said" class="grid gap-1">
      <p class="text-body-sm text-ink-2">
        {if @agent, do: "It would tell #{@agent.name}:", else: "It would tell you on Home:"}
      </p>
      <pre
        tabindex="0"
        class="max-h-56 overflow-y-auto rounded-md bg-well px-3 py-2 font-sans text-meta wrap-anywhere whitespace-pre-wrap text-ink"
        phx-no-format
      >{@text}</pre>
    </div>
    """
  end

  attr :folders, :list, required: true

  defp missing_program(assigns) do
    ~H"""
    <div :if={@folders != []} id="command-test-path" class="grid gap-1">
      <p class="text-body-sm text-ink-2">It looked in:</p>
      <ul class="max-h-20 overflow-y-auto rounded-md bg-well px-3 py-2 font-mono text-caption text-ink desk:max-h-28 desk:text-meta">
        <li :for={folder <- @folders} class="wrap-anywhere">{folder}</li>
      </ul>
    </div>
    """
  end
end
