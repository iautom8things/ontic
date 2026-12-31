defmodule OnticWeb.ProjectLive.LinkedTruth do
  @moduledoc """
  The map, the brief and the look at an earlier day on the Decisions tab of a project on a linked
  machine (ontic.web.project.req.linked_truth), drawn by the parts of a project here
  (`OnticWeb.ProjectLive.Truth`). Without a day the decisions of today stand below them.

  It is asked when the tab opens, for each other day and when that machine sends something new.
  What stands there stays until the next answer.
  """
  use OnticWeb, :html

  import OnticWeb.FactComponents, only: [fact_row: 1]
  import Phoenix.LiveView, only: [connected?: 1, start_async: 3]

  alias Ontic.Fleet.Remote
  alias Ontic.Stamp
  alias OnticWeb.{LinkedProjects, LinkedTruth}
  alias OnticWeb.ProjectLive.Truth

  def new,
    do: %{date: nil, changes?: false, list: "current", found: nil, silent: nil, impact: nil}

  @doc """
  Takes the day, or which decisions to list, from the page's address. Another day starts empty.
  """
  def pick(truth, params) do
    date = if Truth.at(params["date"]), do: params["date"]
    changes? = date != nil and params["view"] == "changes"

    truth =
      if {date, changes?} == {truth.date, truth.changes?},
        do: truth,
        else: %{new() | date: date, changes?: changes?}

    list = if date == nil and params["view"] in ~w(attention history), do: params["view"]
    %{truth | list: list || "current"}
  end

  @doc "Reads it when the project there was read and is not only shared with this machine."
  def read(%{assigns: %{instance: name, slug: slug, project: %{} = project} = assigns} = socket) do
    %{date: date, changes?: changes?} = assigns.truth

    if connected?(socket) and LinkedProjects.whole?(project),
      do:
        start_async(socket, :linked_truth, fn -> LinkedTruth.read(name, slug, date, changes?) end),
      else: socket
  end

  def read(socket), do: socket

  @doc "Asks what the changed decision `ref` affects there, one at a time."
  def scan(%{assigns: %{instance: name, slug: slug, truth: truth}} = socket, ref) do
    if truth.impact != :loading and List.keymember?(revisions(truth), ref, 0),
      do:
        socket
        |> change(impact: :loading)
        |> start_async({:linked_impact, ref}, fn -> LinkedTruth.impact(name, slug, ref) end),
      else: socket
  end

  # The day or the decision can be another one by now.
  def scanned(%{assigns: %{truth: %{impact: :loading} = truth}} = socket, ref, answer) do
    impact =
      with true <- List.keymember?(revisions(truth), ref, 0), {:ok, {_ok, report}} <- answer do
        report
      else
        false -> :stale
        {:exit, _reason} -> "That did not work. Try again."
      end

    change(socket, impact: impact)
  end

  def scanned(socket, _ref, _late), do: socket

  @doc "The changed decisions there. An older Ontic names none and takes no new one."
  def revisions(%{found: %{revisions: [_ | _] = revisions}}), do: revisions
  def revisions(_none), do: []

  def decides?(%{found: %{revisions: revisions}}), do: is_list(revisions)
  def decides?(_unread), do: false

  def answered(socket, {:ok, {:ok, found}}), do: change(socket, found: found, silent: nil)

  def answered(socket, {:ok, {:gone, why}}),
    do: change(socket, found: nil, silent: why, impact: nil)

  def answered(socket, {:ok, {:error, why}}), do: change(socket, silent: why)

  def answered(socket, {:exit, _reason}),
    do: change(socket, silent: "That did not work. Try again.")

  defp change(socket, changes), do: update(socket, :truth, &Map.merge(&1, Map.new(changes)))

  @doc "The page's address at `tab`, with `more` such as the ref of a `fact` there to open."
  def path(instance, slug, tab, truth, more \\ []) do
    place = [
      tab: if(tab != "overview", do: tab),
      date: if(tab == "truth", do: truth.date),
      view: if(tab == "truth", do: view(truth))
    ]

    query = for {_key, value} = pair <- place ++ more, value != nil, do: pair

    base = Remote.project_path(instance, slug)
    if query == [], do: base, else: base <> "?" <> URI.encode_query(query)
  end

  defp view(%{changes?: true}), do: "changes"
  defp view(%{list: "current"}), do: nil
  defp view(%{list: list}), do: list

  attr :truth, :map, required: true
  attr :instance, :string, required: true
  attr :slug, :string, required: true
  attr :name, :string, required: true
  attr :glyphs, :map, required: true
  attr :open, :string, required: true, doc: "the ref of the fact that is open, or nil"

  def tab(%{truth: %{found: found} = truth} = assigns) do
    # A fact that both machines keep opens on this one, as everywhere.
    href = fn
      %{here: "" <> here} -> ~p"/memory?#{%{"fact" => here}}"
      %{ref: ref} -> path(assigns.instance, assigns.slug, "truth", truth, fact: ref)
    end

    assigns =
      assign(assigns,
        base: Remote.project_path(assigns.instance, assigns.slug),
        shown:
          found &&
            %{
              form: Truth.date_form(truth.date),
              at: Truth.at(truth.date),
              changes?: truth.changes?,
              brief: found.brief,
              capped?: found.capped?,
              empty?: found.rows == [],
              health: found.health
            },
        links:
          for link <- (found && found.links) || [] do
            Map.merge(link, %{
              glyph: Map.get(assigns.glyphs, link.kind, :note),
              href: if(!link.fold, do: href.(link))
            })
          end,
        rows:
          for %{fact: fact} = row <- (found && found.rows) || [] do
            Map.merge(row, %{
              glyph: Map.get(assigns.glyphs, row.kind, :note),
              sub: row.change || Stamp.stamp(fact.inserted_at),
              href: href.(%{here: row.here, ref: fact.ref})
            })
          end
      )

    ~H"""
    <section
      :if={@truth.found || @truth.silent || @truth.date}
      id="linked-truth"
      class="grid min-w-0 grid-cols-1 gap-4 px-2"
    >
      <p
        :if={@truth.silent}
        id="linked-truth-silent"
        class="text-body-sm wrap-anywhere text-graphite"
      >
        {@truth.silent}
      </p>
      <p
        :if={!@shown and !@truth.silent}
        id="linked-truth-loading"
        class="flex items-center gap-2 text-body-sm text-graphite"
      >
        <.spinner size="sm" /> Asking {@instance}
      </p>
      <Truth.compare
        :if={@shown}
        truth={@shown}
        base={@base}
        name={@name}
        links={@links}
        phx-mounted={JS.ignore_attributes("open")}
      >
        <Truth.health :if={@shown.health} stats={@shown.health} base={@base} />
      </Truth.compare>
      <section :if={@shown && @shown.at} class="min-w-0">
        <Truth.heading truth={@shown} />
        <div id="truth-rows" data-rows>
          <.fact_row
            :for={row <- @rows}
            fact={row.fact}
            statement={row.statement}
            glyph={row.glyph}
            sub={row.sub}
            href={row.href}
            open={row.fact.ref == @open}
          />
        </div>
      </section>
    </section>
    """
  end
end
