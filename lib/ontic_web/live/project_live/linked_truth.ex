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
  alias OnticWeb.LinkedTruth
  alias OnticWeb.ProjectLive.Truth

  def new, do: %{date: nil, changes?: false, found: nil, silent: nil}

  @doc "Takes the day from the page's address. Another one starts empty."
  def pick(truth, params) do
    date = if Truth.at(params["date"]), do: params["date"]
    changes? = date != nil and params["view"] == "changes"

    if {date, changes?} == {truth.date, truth.changes?},
      do: truth,
      else: %{new() | date: date, changes?: changes?}
  end

  @doc "Reads it when the project there was read and is not only shared with this machine."
  def read(%{assigns: %{instance: name, slug: slug, project: %{} = project} = assigns} = socket) do
    %{date: date, changes?: changes?} = assigns.truth

    if connected?(socket) and project["shared"] != true,
      do:
        start_async(socket, :linked_truth, fn -> LinkedTruth.read(name, slug, date, changes?) end),
      else: socket
  end

  def read(socket), do: socket

  def answered(socket, {:ok, {:ok, found}}), do: change(socket, found: found, silent: nil)
  def answered(socket, {:ok, {:gone, why}}), do: change(socket, found: nil, silent: why)
  def answered(socket, {:ok, {:error, why}}), do: change(socket, silent: why)

  def answered(socket, {:exit, _reason}),
    do: change(socket, silent: "That did not work. Try again.")

  defp change(socket, changes), do: update(socket, :truth, &Map.merge(&1, Map.new(changes)))

  @doc "The page's address with the fact `ref` of that machine open, or with none."
  def path(instance, slug, tab, truth, ref \\ nil) do
    query =
      [
        tab: if(tab != "overview", do: tab),
        date: if(tab == "truth", do: truth.date),
        view: if(tab == "truth" and truth.changes?, do: "changes"),
        fact: ref
      ]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    base = Remote.project_path(instance, slug)
    if query == [], do: base, else: base <> "?" <> URI.encode_query(query)
  end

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
      %{ref: ref} -> path(assigns.instance, assigns.slug, "truth", truth, ref)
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
              empty?: found.rows == []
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
      />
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
