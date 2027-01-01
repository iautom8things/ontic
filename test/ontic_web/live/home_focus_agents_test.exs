Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.HomeFocusAgentsTest do
  # Home's Working agents and Your agents place a worker by its project first,
  # as the sidebar and Running workers do (ontic.attention.domain_focus), and
  # the lead line keeps its words apart (ontic.web.shell.req.home_hero).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ontic.WorkersHelpers, only: [insert_worker!: 1, worker_session!: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Attention, FleetStub, Ledger, Projects, Repo, ToolsHelpers}
  alias Ontic.Pending.Item
  alias OnticWeb.DomainFocus

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.seed!()
    FleetStub.use_stub!()
    :ok
  end

  defp worker!(ref, project, attrs) do
    insert_worker!(%{
      ticket_ref: ref,
      repo: project.slug,
      status: :started,
      project_id: project.id
    })

    worker_session!(ref, Map.put(attrs, :project_id, project.id))
  end

  defp home(conn) do
    {:ok, view, _html} = live(conn, "/")
    render_async(view)
    view
  end

  defp focus(view, focus) do
    DomainFocus.set(focus)
    render(view)
    render_async(view)
    view |> render() |> LazyHTML.from_fragment()
  end

  defp text(html, selector) do
    html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end

  defp refs(html, selector, prefix) do
    for id <- html |> LazyHTML.query(selector) |> LazyHTML.attribute("id"),
        ref = String.replace_prefix(id, prefix, ""),
        ref in ~w(plant-beds water-timer berth-list hull-check),
        do: ref
  end

  @tag spec: ["ontic.attention.domain_focus", "ontic.attention.live_operations_strip"]
  test "a worker of a personal project counts as personal in every place, whatever login it runs on",
       %{conn: conn} do
    {:ok, harbor} = Projects.create(:owner, %{name: "Harbor", domain: :work})
    {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})

    worker!("plant-beds", garden, %{domain: :work})
    worker!("water-timer", garden, %{domain: :personal})
    worker!("berth-list", harbor, %{domain: :work})

    # It crashed, so it needs the owner and shows under every focus.
    worker!("hull-check", harbor, %{
      domain: :work,
      status: :ended,
      end_reason: :crashed,
      ended_at: DateTime.utc_now()
    })

    here = Ontic.Instances.name()
    view = home(conn)

    for {focus, working} <- [
          personal: ~w(plant-beds water-timer),
          work: ~w(berth-list),
          all: ~w(berth-list plant-beds water-timer)
        ] do
      html = focus(view, focus)
      count = to_string(length(working))

      assert text(html, "#live-ops-agents [data-tone=quiet]") == count
      assert text(html, "#live-ops-workers [data-tone=quiet]") == count
      assert text(html, "#your-agents > header") =~ "#{count} working"

      assert [_] =
               Enum.to_list(LazyHTML.query(html, ~s(#rail-machines [title="#{count} working"])))

      assert text(html, ~s(#live-ops-fleet [data-host="#{here}"])) =~ "#{count} worker"

      shown = Enum.sort(["hull-check" | working])
      assert Enum.sort(refs(html, "#your-agents li", "agent-state-")) == shown
      assert Enum.sort(refs(html, "#rail [id^=thread-row-]", "thread-row-")) == shown
      assert text(html, "#agent-state-hull-check") =~ "Open thread"
      assert text(html, "#your-agents") =~ "Chief of staff"
    end
  end

  defp report!(summary) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "Raised a report", fn _change ->
        {:ok, Repo.insert!(%Item{kind: :agent_changed, summary: summary, refs: %{}})}
      end)

    item
  end

  # The words as the page's own HTML gives them. has_element?/3 reads another
  # tree, which keeps the spaces that render/1 leaves out.
  defp lead(html), do: html |> LazyHTML.from_document() |> text("#home-lead")

  @tag spec: "ontic.web.shell.req.home_hero"
  test "the lead line keeps a space after the count, at first and after the count changes",
       %{conn: conn} do
    report!("The seeds came")
    Attention.refresh()
    n = Attention.count()

    view = home(conn)
    assert view |> render() |> lead() =~ ~r/\b#{n} things? needs? you\.$/

    report!("The timer runs")
    :ok = Attention.broadcast()
    render_async(view)
    assert view |> render() |> lead() =~ ~r/\b#{n + 1} things need you\.$/
  end
end
