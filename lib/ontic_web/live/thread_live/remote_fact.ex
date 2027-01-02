defmodule OnticWeb.ThreadLive.RemoteFact do
  @moduledoc """
  A fact that a thread of a linked machine cites, opened from its chip
  (ontic.web.threads.req.linked_facts), both ends of it.

  With `project` in place of `slug` it is a fact that the page of a project there leads to
  (ontic.web.project.req.linked_truth), with Confirm, Correct and Retract as that machine allows
  them (ontic.web.project.req.linked_decide). After each the page gets `:linked_fact_changed`.

  That machine answers with the statement, how it stands and its sources (`json/2`), as far as the
  link may read them. This component asks it and draws the fact panel of a project's page without
  what acts on the fact, which is done on Memory.
  """
  use OnticWeb, :live_component

  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Ledger.Change
  alias Ontic.Ontology
  alias Ontic.Ontology.Fact
  alias Ontic.Projects.Shared
  alias Ontic.Repo
  alias OnticWeb.{DomainFocus, FactComponents, LinkedAsk, LinkedMemory, LinkedTruth, MemoryFacts}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ProjectComponents
  alias OnticWeb.ProjectLive.Facts
  alias OnticWeb.SessionComponents
  alias OnticWeb.ThreadLive.Thread

  @fields ~w(ref status review agent_changed retired_at end_reason predicate qualifiers)a

  @acts ~w(confirm correct retire)a

  ## The machine that runs the thread

  @doc """
  The fact `ref` as JSON, or nil for one that `focus`, what the asking key serves, does not reach.
  For a fact of a project that is opened to the link `focus` is that project's domain, and `reach`
  says what the link may hear of besides.
  """
  @spec json(String.t(), DomainFocus.focus() | :none, Scope.reach()) :: map() | nil
  def json(ref, focus, reach \\ nil)
  def json(_ref, :none, _reach), do: nil

  def json(ref, focus, reach) do
    with %{^ref => %{fact: fact}} <- Thread.facts([ref], nil, focus),
         {:ok, panel} <- Facts.panel(fact.ref, if(focus == :work, do: :work, else: :personal)) do
      only = reach || if focus in [:work, :personal], do: focus

      panel.fact
      |> Map.take(@fields)
      |> Map.merge(%{
        id: fact.id,
        kind: panel.fact.subject.kind_key,
        statement: panel.fact |> told(only) |> statement(),
        source_gone: panel.fact.source_gone,
        needs_review: FactComponents.needs_review?(panel.fact),
        ended_there: panel.fact.ended_there,
        changed_by: changed_by(panel.fact, only),
        now: now(panel.now, focus, only),
        sources: panel.sources |> shared(only) |> Enum.map(&source_json(&1, only))
      })
    else
      _unknown -> nil
    end
  end

  defp statement(%{subject: %{kind_key: "decision"}} = fact),
    do: Facts.decision_statement(fact, Facts.labels())

  defp statement(fact), do: Facts.statement(fact, Facts.labels())

  # A conversation goes by its title, which is its session's: over a link that may not know of
  # that session it has none.
  defp told(fact, only) do
    [fact] = Facts.name_conversations([fact])
    %{fact | subject: veiled(fact.subject, only), object_node: veiled(fact.object_node, only)}
  end

  defp veiled(%{kind_key: "conversation", props: %{"session_id" => id}} = node, only),
    do: if(Scope.session?(only, id), do: node, else: %{node | name: "A conversation"})

  defp veiled(node, _only), do: node

  # The name of an agent that the link may not hear of stays here.
  defp changed_by(fact, only) do
    with %Change{actor_kind: :agent, actor_id: id} = change <- Facts.agent_change(fact),
         %{id: agent} <- Agents.get(id),
         false <- agent in Shared.unnamed(one(only), [agent]) do
      Facts.who(change)
    else
      # Another machine never reads the name of a third one.
      %Change{actor_kind: :remote_agent} when only != nil -> nil
      %Change{} = change -> Facts.who(change)
      _unknown -> nil
    end
  end

  defp one({:opened, only}), do: only
  defp one(only), do: only

  defp now(nil, _focus, _only), do: nil

  # The fact that took its place can be about a thing of a closed project.
  defp now(%{id: id} = fact, _focus, {:opened, _domain} = reach),
    do: if(MemoryFacts.get(id, reach), do: fact |> told(reach) |> Facts.value())

  defp now(%{ref: ref} = fact, focus, only) do
    if is_map_key(Thread.facts([ref], nil, focus), ref), do: fact |> told(only) |> Facts.value()
  end

  # A Personal fact can rest on a source of Work, which a link for Personal alone may not read.
  defp shared(sources, :personal) do
    ids = for %{source: source} <- sources, do: source.id
    work = Repo.all(from s in Ontology.visible_sources(:work), where: s.id in ^ids, select: s.id)
    Enum.reject(sources, &(&1.source.id in work))
  end

  defp shared(sources, {:opened, _only} = reach) do
    seen = Facts.seen_source_ids(for(%{source: %{id: id}} <- sources, do: id), reach)
    Enum.filter(sources, &(&1.source.id in seen))
  end

  defp shared(sources, _only), do: sources

  defp source_json(%{source: source, excerpt: excerpt, gone: gone}, only) do
    %{
      id: source.id,
      label: Facts.source_label(source),
      at: Facts.source_at(source),
      excerpt: excerpt,
      gone: gone,
      turn: turn(source, only),
      url: web(source.url)
    }
  end

  defp turn(source, only) do
    with "/sessions/" <> turn <- SessionComponents.turn_href(source),
         true <- Scope.session?(only, source.locator["session_id"]),
         do: turn,
         else: (_none -> nil)
  end

  ## The machine the owner looks from

  @doc "`facts` for the chips of the thread `slug` of `instance`, where a known one opens."
  @spec open(map(), String.t(), String.t() | nil) :: map()
  def open(facts, _instance, nil), do: facts

  def open(facts, instance, slug) do
    path = Fleet.thread_path(instance, slug)

    Map.new(facts, fn
      {ref, %{opens?: true} = fact} ->
        {ref, %{fact | href: path <> "?" <> URI.encode_query(fact: ref)}}

      other ->
        other
    end)
  end

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       ref: nil,
       panel: nil,
       here: nil,
       error: nil,
       correcting: nil,
       busy?: false,
       said: nil
     )}
  end

  @impl Phoenix.LiveComponent
  def update(%{ref: ref} = assigns, socket) do
    changed? = ref != socket.assigns.ref
    socket = assign(socket, assigns)

    if changed?,
      do: {:ok, socket |> assign(panel: nil, here: nil, correcting: nil, said: nil) |> read()},
      else: {:ok, socket}
  end

  @impl Phoenix.LiveComponent
  def handle_event("retry", _params, socket), do: {:noreply, read(socket)}

  def handle_event("correct", _params, %{assigns: %{panel: %{value: value}}} = socket),
    do: {:noreply, assign(socket, correcting: correction(value))}

  def handle_event("cancel-correct", _params, socket),
    do: {:noreply, assign(socket, correcting: nil)}

  def handle_event("save-correction", %{"correction" => %{"value" => value}}, socket) do
    # What was typed stays until that machine took it.
    socket = assign(socket, correcting: correction(value))
    {:noreply, act(socket, "Corrected", %{ask: "correct", value: value})}
  end

  def handle_event("confirm", _params, socket),
    do: {:noreply, act(socket, "Confirmed", %{ask: "confirm"})}

  def handle_event("retract", _params, socket) do
    done =
      if match?(%{fact: %{predicate: "agreement"}}, socket.assigns.panel),
        do: "Retired",
        else: "Retracted"

    {:noreply, act(socket, done, %{ask: "retire"})}
  end

  def handle_event("undo", _params, %{assigns: %{said: %{undo: "" <> change}}} = socket),
    do: {:noreply, act(socket, "Undone", %{ask: "undo", change: change})}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp correction(value), do: to_form(%{"value" => value}, as: :correction)

  # One tap goes out at a time, and none twice.
  defp act(%{assigns: %{busy?: false, panel: %{} = panel}} = socket, done, params) do
    %{instance: instance, ref: ref} = socket.assigns
    params = Map.merge(params, %{id: panel.fact.id, seen: panel.seen})

    socket
    |> assign(busy?: true, said: nil)
    |> start_async({:act, ref, done}, fn -> LinkedMemory.act(instance, params) end)
  end

  defp act(socket, _done, _params), do: socket

  defp read(%{assigns: %{instance: instance, ref: ref} = assigns} = socket) do
    from = Map.take(assigns, [:project, :slug])

    socket
    |> assign(error: nil)
    |> start_async({:read, ref}, fn -> ask(instance, from, ref) end)
  end

  defp ask(instance, %{project: slug}, ref), do: LinkedTruth.fact(instance, slug, ref)
  defp ask(instance, %{slug: slug}, ref), do: Fleet.read_thread(instance, slug, ["facts", ref])

  @impl Phoenix.LiveComponent
  def handle_async({:act, ref, done}, answer, socket) do
    # What was undone once has no Undo of its own.
    {said, correcting} =
      case answer do
        {:ok, {:ok, change}} ->
          undo = if done != "Undone", do: change
          {%{text: "#{done} on #{socket.assigns.instance}.", undo: undo}, nil}

        {:ok, {:error, why}} ->
          {%{text: why, undo: nil}, socket.assigns.correcting}

        {:exit, _reason} ->
          text = "That did not finish. Look at the fact before you try again."
          {%{text: text, undo: nil}, socket.assigns.correcting}
      end

    send(self(), :linked_fact_changed)
    socket = assign(socket, busy?: false)

    if ref == socket.assigns.ref,
      do: {:noreply, socket |> assign(said: said, correcting: correcting) |> read()},
      else: {:noreply, socket}
  end

  def handle_async({:read, ref}, _late, %{assigns: %{ref: other}} = socket) when ref != other,
    do: {:noreply, socket}

  def handle_async({:read, _ref}, {:ok, {:ok, json}}, socket) do
    case panel(json, socket.assigns.instance) do
      nil -> {:noreply, assign(socket, error: :unread)}
      panel -> {:noreply, assign(socket, panel: panel, here: LinkedMemory.here([json["id"]]))}
    end
  end

  # Why a project there gives no answer, in words.
  def handle_async({:read, _ref}, {:ok, {:error, why}}, socket) when is_binary(why),
    do: {:noreply, assign(socket, error: why)}

  # It is not there, or that machine keeps it to itself.
  def handle_async({:read, _ref}, {:ok, {:error, why}}, socket)
      when why == :not_found or elem(why, 0) in [:refused, :closed],
      do: {:noreply, assign(socket, error: :gone, panel: nil, correcting: nil)}

  def handle_async({:read, _ref}, _failed, socket),
    do: {:noreply, assign(socket, error: :unread)}

  @doc "The fact that `instance` sent as `OnticWeb.FactComponents.fact_panel/1` draws it, or nil."
  @spec panel(map(), String.t()) :: map() | nil
  def panel(%{"ref" => "" <> _, "statement" => "" <> statement} = json, instance) do
    fact = LinkedAsk.struct_of(%Fact{id: json["id"]}, json, @fields)

    %{
      fact: %{
        fact
        | source_gone: json["source_gone"] == true,
          needs_review: json["needs_review"] == true,
          ended_there: word(json["ended_there"])
      },
      statement: statement,
      glyph: Map.get(Facts.glyphs(), json["kind"], :note),
      changed_by: word(json["changed_by"]),
      now: word(json["now"]),
      acts: Enum.filter(@acts, &(to_string(&1) in List.wrap(json["acts"]))),
      seen: word(json["seen"]),
      value: word(json["value"]) || "",
      conflict: nil,
      links: [],
      sources:
        for(
          %{"id" => "" <> id, "label" => "" <> label} = source <- List.wrap(json["sources"]),
          do: %{
            id: id,
            label: label,
            at: ProjectComponents.day(time(source["at"])),
            excerpt: word(source["excerpt"]),
            gone: source["gone"] == true,
            href: href(source, instance)
          }
        )
    }
  end

  def panel(_unreadable, _instance), do: nil

  # A turn opens in its session's page there, and only a web address opens as it is.
  defp href(%{"turn" => "" <> turn}, instance) do
    [id | place] = String.split(turn, "#", parts: 2)

    with {:ok, id} <- Ecto.UUID.cast(id),
         do: Enum.join([Fleet.session_path(instance, id) | place], "#"),
         else: (:error -> nil)
  end

  defp href(source, _instance), do: web(source["url"])

  # A file's address stays on its machine, and neither side takes one for a link.
  defp web("" <> url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: "" <> _}} when scheme in ["http", "https"] -> url
      _other -> nil
    end
  end

  defp web(_none), do: nil

  defp word("" <> _ = word) when word != "", do: word
  defp word(_none), do: nil

  defp time("" <> text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <FactComponents.fact_panel
        :if={@panel}
        panel={@panel}
        close={@close}
        readonly
        acts={if @here[@panel.fact.id], do: [], else: @panel.acts}
        target={@myself}
        correcting={@correcting}
        memory={@here[@panel.fact.id] && ~p"/memory?#{[fact: @here[@panel.fact.id]]}"}
      >
        <:note>
          <div
            :if={@said}
            id="fact-said"
            role="status"
            class="mb-3 flex flex-wrap items-center gap-3 rounded-lg bg-well px-3 py-2 text-body-sm text-ink"
          >
            <span class="min-w-0 flex-1 wrap-anywhere">{@said.text}</span>
            <.button
              :if={@said.undo}
              id="fact-undo"
              intent={:recovery}
              size="sm"
              phx-click="undo"
              phx-target={@myself}
            >
              Undo
            </.button>
          </div>
        </:note>
      </FactComponents.fact_panel>
      <.sheet
        :if={!@panel}
        id="fact-panel"
        close={JS.patch(@close)}
        desk={:drawer}
        detents={[:medium, :large]}
        key={@ref}
        role="dialog"
        aria-label="Fact"
      >
        <div class="flex min-h-(--o-hit) items-center gap-2">
          <p
            :if={!@error}
            id="fact-loading"
            role="status"
            class="flex flex-1 items-center gap-2 text-body-sm text-graphite"
          >
            <.spinner size="sm" /> Asking {@instance}
          </p>
          <p :if={@error == :gone} id="fact-gone" class="flex-1 text-body-sm text-graphite">
            {@instance} does not show this fact here.
          </p>
          <p
            :if={@error == :unread or is_binary(@error)}
            id="fact-unread"
            role="alert"
            class="flex-1 text-body-sm text-graphite"
          >
            {if is_binary(@error), do: @error, else: "#{@instance} did not answer."}
          </p>
          <.button
            :if={@error == :unread or is_binary(@error)}
            id="fact-retry"
            size="sm"
            intent={:secondary}
            phx-click="retry"
            phx-target={@myself}
          >
            Retry
          </.button>
          <.icon_button
            patch={@close}
            id="fact-close"
            icon="hero-x-mark-mini"
            label="Close"
            size="sm"
          />
        </div>
      </.sheet>
    </div>
    """
  end
end
