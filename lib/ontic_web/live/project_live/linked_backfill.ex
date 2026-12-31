defmodule OnticWeb.ProjectLive.LinkedBackfill do
  @moduledoc """
  The run and the digest of a backfill on a linked machine (ontic.web.project.req.linked_backfill),
  on the Backfill tab of a project without a handover there and on the Handover tab of one with it.
  The steps are those of the tabs here, drawn from `OnticWeb.LinkedBackfill`.

  A step goes there once, and a second one waits for its answer. While the run goes on the tab
  reads again every few seconds.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3, start_async: 3]

  alias Ontic.Fleet.Remote
  alias OnticWeb.LinkedBackfill, as: There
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
  @events Map.keys(@steps) ++ ~w(hs-undo hs-undo-merge hs-dismiss-toast bf-refresh backfill-retry)

  @doc "The clicks this part takes."
  def events, do: @events

  def new do
    %{
      found: nil,
      failed: nil,
      busy: nil,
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

  def handle_event(event, params, socket) when is_map_key(@steps, event) do
    params = Map.take(params, ~w(chunk item kind a b))
    step(socket, Map.put(params, "step", @steps[event]))
  end

  def handle_event(_event, _params, socket), do: socket

  # A read under way makes room for the step, whose answer has all of it.
  defp step(%{assigns: %{backfill: %{busy: busy}}} = socket, params) when busy in [nil, :read] do
    %{instance: instance, slug: slug} = socket.assigns

    socket
    |> change(busy: :step, toast: nil)
    |> start_async(:linked_backfill, fn -> There.act(instance, slug, params) end)
  end

  defp step(socket, _params), do: socket

  def answered(socket, {:ok, {:ok, found}}) do
    socket
    |> change(busy: nil, failed: nil, found: found)
    |> said(found.said)
    |> estimate()
    |> watch()
  end

  def answered(%{assigns: %{backfill: %{busy: busy}}} = socket, result) do
    case result do
      {:ok, {:closed, why}} ->
        change(socket, Map.put(new(), :failed, why))

      {:ok, {:error, why}} when busy == :step ->
        # What is there now can differ from what the owner pressed on.
        socket |> change(busy: nil) |> put_flash(:error, why) |> read()

      {:ok, {:error, why}} ->
        socket |> change(busy: nil, failed: why) |> watch()

      {:exit, _reason} ->
        change(socket, busy: nil, failed: "That stopped. Try again.")
    end
  end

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

  defp said(socket, %{"text" => text}) when is_binary(text), do: put_flash(socket, :info, text)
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

  defp watch(%{assigns: %{backfill: %{again?: false, found: %{run: %{status: status}}}}} = socket)
       when status in [:starting, :running, :waiting, :merging] do
    Process.send_after(self(), :read_linked_backfill, @again_ms)
    change(socket, again?: true)
  end

  defp watch(socket), do: socket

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
      <p :if={@backfill.found} id="linked-backfill-rest" class="mt-3 text-meta text-graphite">
        The sessions and the sources it reads are on this project's page on {@instance}.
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

  @doc "The two steps, inside the list of the tab that has them."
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
    <BackfillTab.run_step
      :if={!@found.handover?}
      n={1}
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
      n={if @found.handover?, do: 5, else: 2}
      digest={@found.digest}
      stats={@found.states}
      pm={@lead}
      target={@target == "digest"}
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
