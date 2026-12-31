defmodule OnticWeb.ProjectLive.LinkedBackfill do
  @moduledoc """
  The backfill on a linked machine (ontic.web.project.req.linked_backfill): the sessions and
  sources that it reads (ontic.web.project.req.linked_inputs), its run and its digest,
  on the Backfill tab of a project without a handover there and on the Handover tab of one with it.
  The steps are those of the tabs here, drawn from `OnticWeb.LinkedBackfill`.

  A step goes there once, and a second one waits for its answer. While the run goes on the tab
  reads again every few seconds.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [connected?: 1, push_navigate: 2, put_flash: 3, start_async: 3]

  alias Ontic.Fleet.Remote
  alias OnticWeb.LinkedBackfill, as: There
  alias OnticWeb.{LinkedAsk, LinkedCliSessions, LinkedInputs}
  alias OnticWeb.ProjectLive.Backfill, as: BackfillTab
  alias OnticWeb.ProjectLive.Handover, as: HandoverTab
  alias OnticWeb.ProjectLive.WorktreesThere

  @again_ms 5_000
  @toast_ms 30_000

  @steps %{
    "hs-start" => "start",
    "bf-start" => "start",
    "bf-continue" => "continue",
    "hs-retry" => "retry",
    "hs-retry-merge" => "retry-merge",
    "hs-add-board" => "add-board",
    "hs-thumbs-up" => "thumbs-up",
    "hs-merge" => "merge",
    "hs-not-same" => "not-same"
  }
  @events Map.keys(@steps) ++
            ~w(hs-undo hs-undo-merge hs-dismiss-toast bf-refresh backfill-retry
               bf-scan bf-toggle bf-harness bf-open-thread bf-import bf-kind bf-source-change
               bf-add-source bf-remove-source bf-ask-pm hs-ask-pm hs-missed-change hs-missed)

  @doc "The clicks this part takes."
  def events, do: @events

  def new do
    %{
      found: nil,
      failed: nil,
      busy: nil,
      doing: nil,
      scan: nil,
      selected: MapSet.new(),
      harness: "all",
      import?: false,
      kind: nil,
      value: "",
      source_error: nil,
      missed_text: "",
      estimate: nil,
      check?: false,
      toast: nil,
      again?: false
    }
  end

  @doc "Reads the backfill there, unless a question is out or that machine does not send it."
  def read(%{assigns: %{backfill: %{busy: nil}, instance: instance}} = socket) do
    if connected?(socket) and There.sends?(instance),
      do: socket |> change(busy: :read) |> ask(),
      else: socket
  end

  def read(socket), do: socket

  defp ask(%{assigns: %{instance: instance, slug: slug}} = socket),
    do: start_async(socket, :linked_backfill, fn -> There.read(instance, slug) end)

  @doc "The read that a run under way asked for."
  def read_again(socket) do
    socket = change(socket, again?: false)
    if socket.assigns.tab in ~w(backfill handover), do: read(socket), else: socket
  end

  def handle_event("backfill-retry", _params, socket), do: read(socket)
  def handle_event("hs-dismiss-toast", _params, socket), do: change(socket, toast: nil)

  def handle_event("bf-refresh", _params, socket),
    do: change(socket, check?: not socket.assigns.backfill.check?)

  def handle_event(event, %{"change" => token}, socket) when event in ~w(hs-undo hs-undo-merge),
    do: step(socket, %{"step" => "undo", "undo" => token})

  def handle_event("bf-continue", params, socket) do
    refresh? = params["refresh_sources"] == "true" or socket.assigns.backfill.check?
    step(socket, %{"step" => "continue", "refresh" => refresh?})
  end

  def handle_event("bf-scan", _params, socket),
    do: socket |> change(scan: :scanning, selected: MapSet.new()) |> scan(true)

  def handle_event("bf-toggle", %{"key" => key}, socket) do
    %{scan: scan, selected: selected} = socket.assigns.backfill
    change(socket, selected: BackfillTab.toggle(scan, selected, key))
  end

  def handle_event("bf-harness", %{"harness" => harness}, socket)
      when harness in ~w(all claude codex antigravity grok),
      do: change(socket, harness: harness)

  def handle_event("bf-import", _params, socket) do
    %{scan: scan, selected: selected} = socket.assigns.backfill

    case BackfillTab.picked(scan, selected) do
      [] ->
        socket

      sessions ->
        named = LinkedInputs.picked(sessions, socket.assigns.instance)
        step(socket, %{"step" => "import", "sessions" => named})
    end
  end

  # The machine there finds the session by its id and opens it, as on its own page.
  def handle_event("bf-open-thread", %{"key" => key}, socket) do
    %{instance: instance, slug: slug, backfill: %{scan: scan}} = socket.assigns

    case BackfillTab.picked(scan, [key]) do
      [%{host: ^instance} = session] ->
        start_async(socket, :linked_backfill_thread, fn -> thread(instance, slug, session) end)

      _not_its_own ->
        socket
    end
  end

  def handle_event("bf-kind", %{"kind" => kind}, socket),
    do: change(socket, kind: kind, value: "", source_error: nil)

  def handle_event("bf-source-change", %{"source" => %{"value" => value}}, socket),
    do: change(socket, value: value, source_error: nil)

  def handle_event("bf-add-source", %{"source" => %{"value" => value}}, socket) do
    socket = change(socket, value: value, source_error: nil)

    step(socket, %{
      "step" => "add-source",
      "kind" => kind(socket.assigns.backfill),
      "value" => value
    })
  end

  def handle_event("bf-remove-source", %{"i" => i}, socket) do
    case socket.assigns.backfill.found do
      %{inputs: %{list: %{id: id}}} ->
        step(socket, %{"step" => "remove-source", "list" => id, "i" => i})

      _none ->
        socket
    end
  end

  def handle_event(event, _params, socket) when event in ~w(bf-ask-pm hs-ask-pm),
    do: step(socket, %{"step" => "ask-pm"})

  def handle_event("hs-missed-change", %{"missed" => %{"text" => text}}, socket),
    do: change(socket, missed_text: text)

  def handle_event("hs-missed", %{"missed" => %{"text" => text}}, socket) do
    socket = change(socket, missed_text: text)

    if String.trim(text) == "",
      do: socket,
      else: step(socket, %{"step" => "missed", "text" => text})
  end

  def handle_event(event, params, socket) when is_map_key(@steps, event) do
    params = Map.take(params, ~w(chunk item kind a b))
    step(socket, Map.put(params, "step", @steps[event]))
  end

  def handle_event(_event, _params, socket), do: socket

  # A read under way makes room for the step, whose answer has all of it.
  defp step(%{assigns: %{backfill: %{busy: busy}}} = socket, params) when busy in [nil, :read] do
    %{instance: instance, slug: slug} = socket.assigns

    socket
    |> change(busy: :step, doing: params["step"], toast: nil)
    |> start_async(:linked_backfill, fn -> There.act(instance, slug, params) end)
  end

  defp step(socket, _params), do: socket

  # The owner's pick or text goes once it arrived there, and stays when it did not.
  def answered(socket, {:ok, {:ok, found}}) do
    before = socket.assigns.backfill

    socket
    |> change(busy: nil, doing: nil, failed: nil, found: found)
    |> change(if(before.busy == :step, do: taken(before.doing), else: %{}))
    |> brought(before.found, found)
    |> said(found.said)
    |> estimate()
    |> watch()
  end

  def answered(
        %{assigns: %{backfill: %{busy: :step, doing: "add-source"}}} = socket,
        {:ok, {:error, why}}
      ),
      do: change(socket, busy: nil, doing: nil, source_error: why)

  def answered(%{assigns: %{backfill: %{busy: busy}}} = socket, result) do
    case result do
      {:ok, {:closed, why}} ->
        change(socket, Map.put(new(), :failed, why))

      {:ok, {:error, why}} when busy == :step ->
        # What is there now can differ from what the owner pressed on.
        socket |> change(busy: nil, doing: nil) |> put_flash(:error, why) |> read()

      {:ok, {:error, why}} ->
        socket |> change(busy: nil, failed: why) |> watch()

      {:exit, _reason} ->
        change(socket, busy: nil, failed: "That stopped. Try again.")
    end
  end

  defp taken("import"), do: %{selected: MapSet.new(), import?: true}
  defp taken("add-source"), do: %{value: "", source_error: nil, estimate: nil}
  defp taken("remove-source"), do: %{estimate: nil}
  defp taken("missed"), do: %{missed_text: ""}
  defp taken(_other), do: %{}

  # Once an import ended, the count of a first run and the marks of the rows are old.
  defp brought(socket, %{inputs: %{importing?: true}}, %{inputs: %{importing?: false}}) do
    socket = change(socket, estimate: nil, import?: true)
    if is_map(socket.assigns.backfill.scan), do: scan(socket, false), else: socket
  end

  defp brought(socket, _before, %{inputs: %{importing?: true}}), do: change(socket, import?: true)
  defp brought(socket, _before, _found), do: socket

  defp scan(%{assigns: %{instance: instance, slug: slug}} = socket, pick?) do
    start_async(socket, :linked_backfill_scan, fn -> {pick?, There.scan(instance, slug)} end)
  end

  @doc "The sessions that machine found."
  def scanned(socket, {:ok, {pick?, {:ok, hosts}}}) do
    backfill = socket.assigns.backfill

    change(socket,
      scan: %{hosts: hosts},
      selected: if(pick?, do: BackfillTab.preselected(hosts), else: backfill.selected),
      harness: BackfillTab.harness_filter_for(hosts, backfill.harness)
    )
  end

  # A machine that refuses has its backfill leave the page.
  def scanned(socket, {:ok, {_pick?, {:closed, why}}}),
    do: change(socket, Map.put(new(), :failed, why))

  # The rows of the scan before stay when only their marks were asked for again.
  def scanned(socket, {:ok, {false, {:error, _why}}}), do: socket
  def scanned(socket, {:ok, {true, {:error, why}}}), do: change(socket, scan: {:error, why})

  def scanned(socket, _stopped),
    do: change(socket, scan: {:error, "The scan stopped before it finished. Scan again."})

  defp thread(instance, slug, session) do
    with {:ok, %{entries: [entry | _]}} <-
           LinkedCliSessions.ask_find(instance, session.session_id, to_string(session.harness)),
         do: LinkedCliSessions.ask_attach(instance, entry, :native, slug)
  end

  @doc "The session there that opened as a thread, or why it did not."
  def opened(socket, {:ok, {:ok, path}}) when is_binary(path),
    do: push_navigate(socket, to: path)

  def opened(socket, {:ok, {kind, why}}) when kind in [:closed, :error] and is_binary(why),
    do: put_flash(socket, :error, why)

  def opened(socket, _none),
    do: put_flash(socket, :error, "Could not open that session as a thread. Try again.")

  @doc "The count of what a first run would read there."
  def estimated(socket, {:ok, estimate}), do: change(socket, estimate: estimate)
  def estimated(socket, _stopped), do: change(socket, estimate: nil)

  def toast_expired(%{assigns: %{backfill: %{toast: %{id: id}}}} = socket, id),
    do: change(socket, toast: nil)

  def toast_expired(socket, _another), do: socket

  defp said(socket, %{"text" => text, "undo" => undo}) when is_binary(text) do
    id = System.unique_integer([:positive])
    Process.send_after(self(), {:linked_backfill_toast, id}, @toast_ms)
    change(socket, toast: %{id: id, text: text, change_id: undo, undo: undo && "hs-undo-merge"})
  end

  defp said(socket, %{"text" => text} = said) when is_binary(text),
    do: put_flash(socket, if(said["warn"], do: :error, else: :info), text)

  defp said(socket, _nothing), do: socket

  # Counting reads every session there, so it is asked once and only before the first run.
  defp estimate(%{assigns: %{backfill: %{found: found, estimate: nil}}} = socket) do
    if found.run.run == nil and not found.handover? and found.run.missing == [] do
      %{instance: instance, slug: slug} = socket.assigns

      socket
      |> change(estimate: :loading)
      |> start_async(:linked_backfill_estimate, fn -> There.estimated(instance, slug) end)
    else
      socket
    end
  end

  defp estimate(socket), do: socket

  defp watch(%{assigns: %{backfill: %{again?: false, found: %{} = found}}} = socket) do
    if active?(found.run) or match?(%{importing?: true}, found.inputs) do
      Process.send_after(self(), :read_linked_backfill, @again_ms)
      change(socket, again?: true)
    else
      socket
    end
  end

  defp watch(socket), do: socket

  defp active?(run), do: run[:status] in [:starting, :running, :waiting, :merging]

  # The kind of source that the owner picked, else the first that machine takes over this link.
  defp kind(%{kind: kind, found: %{inputs: %{kinds: kinds}}}),
    do: if(kind in kinds, do: kind, else: List.first(kinds))

  defp change(socket, changes), do: update(socket, :backfill, &Map.merge(&1, Map.new(changes)))

  ## Render

  attr :backfill, :map, required: true
  attr :instance, :string, required: true
  attr :name, :string, required: true
  attr :slug, :string, required: true
  attr :lead, :map, default: nil
  attr :target, :string, default: nil, doc: "the step that a link here names"

  @doc "The Backfill tab of a project without a handover."
  def tab(assigns) do
    ~H"""
    <div class="mx-auto w-full max-w-(--o-layout-object)">
      <p
        :if={!@backfill.found and !@backfill.failed}
        id="linked-backfill-loading"
        class="flex items-center gap-2 text-body-sm text-graphite"
      >
        <.spinner size="sm" /> Asking {@instance} for the backfill.
      </p>
      <.failed :if={@backfill.failed} why={@backfill.failed} />
      <ol :if={@backfill.found} id="backfill" class="flex flex-col gap-3">
        <.steps
          backfill={@backfill}
          instance={@instance}
          name={@name}
          slug={@slug}
          lead={@lead}
          target={@target}
        />
      </ol>
      <p
        :if={@backfill.found && !@backfill.found.inputs}
        id="linked-backfill-rest"
        class="mt-3 text-meta text-graphite"
      >
        {LinkedAsk.older(@instance, "sessions and sources")}
      </p>
    </div>
    """
  end

  attr :backfill, :map, required: true
  attr :instance, :string, required: true
  attr :name, :string, required: true
  attr :slug, :string, required: true
  attr :lead, :map, default: nil
  attr :target, :string, default: nil, doc: "the step that a link here names"

  @doc "The steps, inside the list of the tab that has them. The Handover tab has its own sources."
  def steps(assigns) do
    %{found: found, check?: check?} = assigns.backfill

    assigns =
      assign(assigns,
        found: found,
        pending: found.pending && %{found.pending | check?: check?},
        project: %{name: assigns.name, slug: assigns.slug},
        login: found.login || "Claude"
      )

    ~H"""
    <HandoverTab.backfill_step
      :if={@found.handover?}
      project={@project}
      run={@found.run}
      list={nil}
      failed_at={@found.failed_at}
      unlisted={@found.unlisted}
      no_board={@found.no_board}
      now={@found.now}
      from={@found.from}
      target={@target == "backfill"}
      there={@instance}
      login={@login}
    />
    <.inputs
      :if={@found.inputs && !@found.handover?}
      backfill={@backfill}
      project={@project}
      pending={@pending}
      instance={@instance}
      lead={@lead}
      target={@target}
    />
    <BackfillTab.run_step
      :if={!@found.handover?}
      n={if @found.inputs, do: 3, else: 1}
      project={@project}
      run={@found.run}
      list={nil}
      estimate={@backfill.estimate}
      failed_at={@found.failed_at}
      unlisted={@found.unlisted}
      no_board={@found.no_board}
      pending={@pending}
      now={@found.now}
      there={@instance}
      login={@login}
    />
    <HandoverTab.digest_step
      n={if @found.handover?, do: 5, else: if(@found.inputs, do: 4, else: 2)}
      digest={@found.digest}
      stats={@found.states}
      pm={@lead}
      target={@target == "digest"}
    />
    """
  end

  attr :backfill, :map, required: true
  attr :project, :map, required: true
  attr :pending, :map, default: nil
  attr :instance, :string, required: true
  attr :lead, :map, default: nil
  attr :target, :string, default: nil

  defp inputs(assigns) do
    %{found: %{run: run, inputs: inputs}} = assigns.backfill

    # The steps ask of a project if it has a repo and which kinds of source it takes.
    project = Map.merge(assigns.project, %{repo_key: inputs.repo?, domain: inputs.domain})

    assigns =
      assign(assigns,
        inputs: inputs,
        project: project,
        locked: active?(run),
        queued: (run[:queued_behind] || []) != [],
        pending: assigns.pending && %{assigns.pending | sources: inputs.unread},
        pm:
          if(inputs.ask?,
            do: %{name: (assigns.lead && assigns.lead.name) || "The PM", machine: nil}
          )
      )

    ~H"""
    <BackfillTab.sessions_step
      project={@project}
      scan={@backfill.scan}
      selected={@backfill.selected}
      import={if @backfill.import?, do: @inputs.import}
      importing={@inputs.importing?}
      files={@inputs.files}
      locked={@locked}
      queued={@queued}
      base={Remote.project_path(@instance, @project.slug)}
      harness={@backfill.harness}
      there={@instance}
      alone?={@inputs.alone?}
    />
    <BackfillTab.sources_step
      project={@project}
      pm={@pm}
      list={@inputs.list}
      locked={@locked}
      queued={@queued}
      kind={kind(@backfill)}
      value={@backfill.value}
      error={@backfill.source_error}
      resolving={@backfill.doing == "add-source"}
      unlisted={%{}}
      no_board={MapSet.new()}
      pending={@pending}
      target={@target == "sources"}
      there={@instance}
      offers={@inputs.kinds}
    />
    """
  end

  attr :project, :map, required: true

  @doc "On the Backfill tab of a project here: the linked machines that have it, each with a backfill of its own."
  def elsewhere(assigns) do
    assigns =
      assign(assigns,
        places:
          for(
            {name, _slug} = place <- WorktreesThere.places(assigns.project),
            There.sends?(name),
            do: place
          )
      )

    ~H"""
    <p
      :if={@places != []}
      id="backfill-elsewhere"
      class="mx-auto mb-3 w-full max-w-(--o-layout-object) text-body-sm text-graphite"
    >
      Each machine has a backfill of its own. Open the one on
      <.link
        :for={{name, slug} <- @places}
        id={"backfill-on-" <> name}
        navigate={Remote.project_path(name, slug) <> "?tab=backfill"}
        class="font-semibold text-ink hover:underline"
      >
        {name}
      </.link>
    </p>
    """
  end

  attr :why, :string, required: true

  @doc "Why the backfill there did not come, with Retry."
  def failed(assigns) do
    ~H"""
    <p id="linked-backfill-failed" class="mb-3 flex flex-wrap items-center gap-2 text-body-sm">
      {@why}
      <.button id="linked-backfill-retry" size="sm" phx-click="backfill-retry">Retry</.button>
    </p>
    """
  end
end
