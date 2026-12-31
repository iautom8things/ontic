defmodule OnticWeb.LinkedEvalsTest do
  # The Studio's pages about a linked machine: the same ones, to read and to start runs there.
  # async: false -- the example stands in for stored trials through the application environment
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages
  @moduletag spec: "ontic.studio.linked"

  import Phoenix.LiveViewTest

  alias Ontic.FleetStub
  alias OnticWeb.{LinkedEvals, StudioExample}

  setup :register_and_log_in_owner

  setup do
    Ontic.TestEnv.put(:studio_source, StudioExample)
    FleetStub.use_stub!()
    :ok
  end

  @snapshot %{"capabilities" => %{"experiments" => true}}

  # The other machine answers as this Ontic would, over JSON and back.
  defp annex!(change \\ & &1), do: FleetStub.online!("annex", @snapshot, answers(change))

  # From now on it answers with a page that `change` made another.
  defp annex_sends!(change),
    do: FleetStub.serve(&FleetStub.snapshot_json(&1, @snapshot), answers(change))

  defp answers(change) do
    fn conn ->
      assert %{method: "GET", request_path: "/peer/v1/operator/experiments"} = conn
      %{query_params: params} = Plug.Conn.fetch_query_params(conn)

      case LinkedEvals.answer(params, [:work, :personal]) do
        {:ok, page} -> Req.Test.json(conn, change.(page))
        {:error, why} -> conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{error: why})
      end
    end
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  test "the list, one experiment and a pair read as here, and an older Ontic starts nothing", %{
    conn: conn
  } do
    annex!(&Map.delete(&1, "acts"))
    view = open(conn, ~p"/evals")
    refute has_element?(view, "#studio-not-listed")
    view |> element("#studio-machine-annex") |> render_click()
    assert_redirect(view, "/instances/annex/evals")

    view = open(conn, "/instances/annex/evals")
    assert has_element?(view, "#experiment-greeting[href='/instances/annex/evals/greeting']")
    assert has_element?(view, "#experiment-greeting [data-counts]", "19 of 20")
    view |> element("#studio-question-time") |> render_click()
    render_async(view)
    assert has_element?(view, "#trend-release a[href='/instances/annex/evals/c']")

    view = open(conn, "/instances/annex/evals/planned?start=1")
    assert has_element?(view, "#studio-standing", "Planned. No run has started.")
    assert has_element?(view, "#studio-stays", "Start, stop and change them there.")
    assert has_element?(view, "#studio-stays a[href='/instances?item=annex']")

    for id <- ~w(studio-open-start studio-step studio-start),
        do: refute(has_element?(view, "##{id}"))

    view = open(conn, "/instances/annex/evals/asks-first")
    here = open(conn, "/evals/asks-first")
    for id <- ~w(#studio-result #studio-endings), do: assert(text(view, id) == text(here, id))
    mark = "#matrix a[href='/instances/annex/evals/asks-first/first/1']"
    view |> element(mark) |> render_click()
    render_async(view)
    assert has_element?(view, "#pair-timeline")

    view = open(conn, "/instances/annex/evals/asks-first/first/1?view=judges")
    assert has_element?(view, "#pair-judges")
    refute has_element?(view, "#pair-judges button")
    # A tap that is made up starts nothing here either.
    assert render_click(view, "ask", %{}) =~ "pair-judges"
  end

  @tag spec: "ontic.studio.linked_runs"
  test "the button names the machine that runs go to and the login there", %{conn: conn} do
    annex!()
    view = open(conn, "/instances/annex/evals/planned")
    refute has_element?(view, "#studio-stays", "there")
    view |> element("#studio-open-start") |> render_click()
    assert_patch(view, "/instances/annex/evals/planned?start=1")
    render_async(view)
    label = "Start up to 40 runs on annex with Claude acme"
    assert has_element?(view, "#studio-start-go", label)
    view |> element("#studio-start-close") |> render_click()
    assert_patch(view, "/instances/annex/evals/planned")

    view = open(conn, "/instances/annex/evals/elsewhere?start=1")
    assert has_element?(view, "#studio-start-go", "on buildbox with Claude acme")
    refute has_element?(view, "#studio-machines", "This machine")
  end

  defp text(view, id),
    do: view |> element(id) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

  test "each reason why there is nothing to read is said on the page", %{conn: conn} do
    annex!()
    gone = open(conn, "/instances/annex/evals/none-such")
    assert has_element?(gone, "#studio-away-why", "That is not there any more.")

    # A page of another shape, and one with a name this Ontic never heard of.
    other = "annex runs another version of Ontic. Update both."
    annex_sends!(&%{&1 | "shape" => 99})
    assert conn |> open("/instances/annex/evals") |> has_element?("#studio-away-why", other)
    strange = <<131, 119, 12, "never_heard_">>
    annex_sends!(&%{&1 | "page" => Base.encode64(strange)})
    assert conn |> open("/instances/annex/evals") |> has_element?("#studio-away-why", other)

    FleetStub.peer!("annex", %{status: :online, snapshot: %{"capabilities" => %{}}})
    FleetStub.older!("annex")
    older = "annex runs an older Ontic, so its experiments are not shown."
    assert conn |> open("/instances/annex/evals") |> has_element?("#studio-away-why", older)
    FleetStub.peer!("annex", %{status: :offline, snapshot: %{}})
    away = "annex is out of reach, so its experiments are not shown."
    assert conn |> open("/instances/annex/evals") |> has_element?("#studio-away-why", away)
  end
end
