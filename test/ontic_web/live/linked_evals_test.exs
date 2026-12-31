defmodule OnticWeb.LinkedEvalsTest do
  # The Studio's pages about a linked machine: the same ones, to read and to start runs there.
  # async: false -- the example stands in for stored trials through the application environment
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages
  @moduletag spec: "ontic.studio.linked"

  import Phoenix.LiveViewTest

  alias Ontic.FleetStub
  alias OnticWeb.{LinkedEvals, LinkedJudges, StudioExample}

  setup :register_and_log_in_owner

  setup do
    Ontic.TestEnv.put(:studio_source, StudioExample)
    FleetStub.use_stub!()
    :ok
  end

  @both [:work, :personal]
  @snapshot %{"capabilities" => %{"experiments" => true}}

  # The other machine answers as this Ontic would, over JSON and back.
  defp annex!(change \\ & &1), do: FleetStub.online!("annex", @snapshot, answers(change))

  # From now on it answers with a page that `change` made another.
  defp annex_sends!(change),
    do: FleetStub.serve(&FleetStub.snapshot_json(&1, @snapshot), answers(change))

  defp answers(change) do
    fn conn ->
      assert conn.request_path == "/peer/v1/operator/experiments"

      answer =
        if conn.method == "GET",
          do: LinkedEvals.answer(Plug.Conn.fetch_query_params(conn).query_params, @both),
          else: conn |> Req.Test.raw_body() |> Jason.decode!() |> LinkedEvals.run(@both)

      case answer do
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

  @tag spec: "ontic.studio.linked_judges"
  test "judges of a pair are asked there, on the logins that the button names", %{conn: conn} do
    annex!()
    view = open(conn, "/instances/annex/evals/shorter/first/1?view=judges")
    refute has_element?(view, "#pair-judges-ask")
    test_again = "Test again on annex with Codex acme, 40 short runs"
    assert has_element?(view, "#pair-judges-codex-test", test_again)
    first = "Test it on annex with Claude acme, 40 short runs"
    view |> element("#pair-judges-claude-test", first) |> render_click()
    render_async(view)
    look(view, {"shorter", "first", 1})
    assert has_element?(view, "#pair-judges-refusal", "This is an example.")
    assert has_element?(view, "#pair-judges-claude-test")

    # A judge there that spends another login now is not asked.
    tap = %{"ask" => "judges", "id" => "asks-first", "task" => "first", "n" => "1"}
    old = Map.merge(tap, %{"who" => "all", "logins" => ["Claude cedar", "Codex acme"]})
    assert {:error, "The judges there changed" <> _} = LinkedEvals.run(old, @both)
    assert {:error, _gone} = LinkedEvals.run(%{old | "logins" => []}, [:work])
  end

  @tag spec: "ontic.studio.linked_judges"
  test "a tap that comes twice asks once, and the page waits for the judges there", %{conn: conn} do
    annex!()
    path = "/instances/annex/evals/asks-first/first/1?view=judges"
    early = open(conn, path)
    test = self()
    place = {"asks-first", "first", 1}

    :ok =
      LinkedJudges.start(place, "all", fn ->
        send(test, {:reads, self()})
        receive do: (:done -> :ok)
      end)

    assert_receive {:reads, judges}
    ask = "Ask again on annex with Claude acme and Codex acme, 4 short runs"
    early |> element("#pair-judges-ask", ask) |> render_click()
    render_async(early)
    late = open(conn, path)

    for view <- [early, late] do
      assert has_element?(view, "#pair-judges", "The judges read both runs")
      refute has_element?(view, "#pair-judges-ask")
    end

    other = open(conn, "/instances/annex/evals/shorter/first/1?view=judges")
    other |> element("#pair-judges-claude-test") |> render_click()
    render_async(other)
    assert has_element?(other, "#pair-judges-refusal", "at work on something else")

    # That machine is away for a moment, and the page keeps what it shows.
    FleetStub.serve(&Plug.Conn.send_resp(&1, 404, ""))
    look(late, place)
    assert has_element?(late, "#pair-judges", "The judges read both runs")
    annex_sends!(& &1)

    ref = Process.monitor(judges)
    send(judges, :done)
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}

    for view <- [early, late] do
      look(view, place)
      assert has_element?(view, "#pair-judges-ask")
      refute has_element?(view, "#pair-judges-refusal")
    end
  end

  # What the page does every few seconds while judges are at work.
  defp look(view, place) do
    send(view.pid, {:judges, place})
    render(view)
    render_async(view)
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
    older = "annex runs an older Ontic, so its experiments are not shown."
    assert conn |> open("/instances/annex/evals") |> has_element?("#studio-away-why", older)
    FleetStub.peer!("annex", %{status: :offline, snapshot: %{}})
    away = "annex is out of reach, so its experiments are not shown."
    assert conn |> open("/instances/annex/evals") |> has_element?("#studio-away-why", away)
  end
end
