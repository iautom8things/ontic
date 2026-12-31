defmodule OnticWeb.SentryTabTest do
  # The Sentry tab of a work project, here and on the linked machine annex. Sentry is made up.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.sentry_tab"

  import Ontic.SentryStub, only: [issue: 3, put!: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Projects, Repo, Sentry, SentryChartRows, TestEnv}
  alias Ontic.Fleet.Line
  alias Ontic.Sentry.{Chart, Incident, Link}
  alias OnticWeb.{AgentEndpoint, LinkedSentry}
  alias OnticWeb.ProjectLive.SentryTab

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    n = System.unique_integer([:positive])
    fields = %{name: "Checkout #{n}", slug: "checkout-#{n}", domain: :work}
    {:ok, project} = Projects.create(:owner, fields)
    now = DateTime.utc_now()

    issues =
      for {id, title} <- SentryChartRows.titles(), do: issue(id, now, %{"title" => title})

    put!(issues: issues)
    {:ok, project: project, now: now, path: "/projects/#{project.slug}?tab=sentry"}
  end

  defp seed!(c, more \\ %{}) do
    link = SentryChartRows.link!(c.project, c.now, more)
    SentryChartRows.rows!(link, c.now)
    link
  end

  defp opened(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 5_000)
    view
  end

  defp lane(link, n), do: "#sentry-lane-" <> Repo.get_by!(Incident, link_id: link.id, n: n).id

  test "shows who has each error, and first the one that needs the owner", %{conn: conn} = c do
    link = seed!(c)
    view = opened(conn, c.path)

    assert has_element?(view, "#tab-sentry [data-count]", "1")
    assert has_element?(view, "#sentry-needs[data-needs='1']", "1 needs you")
    assert has_element?(view, "#sentry-lanes li:first-child " <> lane(link, 28))
    assert has_element?(view, lane(link, 28) <> "[data-group=you]", "Nobody is on it")
    assert has_element?(view, lane(link, 31), "PM until")
    assert has_element?(view, lane(link, 29), "Worker, PR 1158")
    assert has_element?(view, lane(link, 24), "Merged. Live?")
    assert has_element?(view, lane(link, 26) <> "[data-group=quiet]", "Closes")
    assert has_element?(view, lane(link, 22) <> "[data-group=closed]", "Closed")
    assert has_element?(view, "[data-release='0.312.0']")

    # Who had it, one after the other.
    for who <- ~w(pm you), do: assert(has_element?(view, lane(link, 28) <> " [data-who=#{who}]"))

    for who <- ~w(pm fix quiet),
        do: assert(has_element?(view, lane(link, 26) <> " [data-who=#{who}]"))

    view |> element(lane(link, 28)) |> render_click()
    assert has_element?(view, "#sentry-details-title", "Tax rates did not come in time")

    for words <- ["CHECKOUT-28", "Ticket filed", "chk-5c1"],
        do: assert(has_element?(view, "#sentry-details", words))

    assert has_element?(view, "#sentry-link[href='https://sentry.test/issues/28/']")

    view |> element(lane(link, 31)) |> render_click()
    assert has_element?(view, "#sentry-details", "Asked the PM")

    view |> element(lane(link, 29)) |> render_click()
    assert has_element?(view, "#sentry-pr[href='https://github.com/acme/checkout/pull/1158']")
  end

  test "the owner answers for the PM, once", %{conn: conn} = c do
    link = seed!(c)
    view = opened(conn, c.path)
    view |> element(lane(link, 28)) |> render_click()
    assert has_element?(view, "#sentry-answers", "Checkout has no PM")
    refute has_element?(view, "#sentry-answers", "worker")
    assert has_element?(view, "#sentry-details", "Nobody was asked")
    refute has_element?(view, "#sentry-details", "Asked the PM")
    view |> element("#sentry-answer-noise") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#sentry-said", "noise for 90 days")
    refute has_element?(view, "#sentry-answers")
    assert has_element?(view, "#sentry-needs[data-needs='0']")
    assert %{state: :known_noise} = Repo.get_by!(Incident, link_id: link.id, n: 28)

    view |> element(lane(link, 29)) |> render_click()
    refute has_element?(view, "#sentry-answers")
    refute has_element?(view, "#sentry-said")
  end

  @tag spec: "ontic.sentry.titles"
  test "a title comes from Sentry when the tab opens, and is kept nowhere", %{conn: conn} = c do
    link = seed!(c)
    view = opened(conn, c.path)
    title = SentryChartRows.titles()["31"]
    assert has_element?(view, lane(link, 31), title)
    # Sentry has no title for it, so its short id stands there.
    assert has_element?(view, lane(link, 5), "CHECKOUT-5")

    kept = inspect({Repo.all(Link), Repo.all(Incident), Chart.read(c.project)}, limit: :infinity)
    refute kept =~ title

    put!(answer: {:error, {:error, "Sentry does not answer."}})
    view = opened(conn, c.path)
    assert has_element?(view, lane(link, 31), "CHECKOUT-31")
    assert has_element?(view, "#sentry-tab [data-silent]")
  end

  @tag spec: "ontic.sentry.titles"
  test "titles are asked for once, and again for a new error after a minute", %{conn: conn} = c do
    link = seed!(c)
    view = opened(conn, c.path)
    assert_received {:asked, _mount, %{"project" => ["1"]}}

    again = fn ->
      send(view.pid, :sentry_again)
      render_async(view, 5_000)
    end

    again.()
    refute_received {:asked, _mount, _params}

    Repo.get_by!(Incident, link_id: link.id, n: 5)
    |> Ecto.Changeset.change(sentry_issue_id: "new")
    |> Repo.update!()

    again.()
    refute_received {:asked, _mount, _params}

    :sys.replace_state(view.pid, fn state ->
      update_in(state.socket.assigns.sentry.asked_at, &(&1 - to_timeout(minute: 1)))
    end)

    again.()
    assert_received {:asked, _mount, _params}
  end

  test "a watch that only looks needs nobody, and can be turned on after its days",
       %{conn: conn} = c do
    link = seed!(c, %{status: :shadow, shadow_at: DateTime.add(c.now, -1, :day)})
    view = opened(conn, c.path)
    assert has_element?(view, "#sentry-needs[data-needs='0']", "Nothing needs you")
    assert has_element?(view, "#sentry-trial-" <> link.id, "It asks nobody and files nothing")
    assert has_element?(view, lane(link, 28) <> "[data-group=pm]", "Would be asked")
    refute has_element?(view, "#sentry-lanes [data-who=you]")
    button = "#sentry-turn-on-" <> link.id
    refute has_element?(view, button)

    # Three days are over, but nobody would get a question yet.
    Repo.update!(Ecto.Changeset.change(link, shadow_at: DateTime.add(c.now, -4, :day)))
    refute has_element?(opened(conn, c.path), button)

    TestEnv.put(Sentry, sends: true)
    view = opened(conn, c.path)
    view |> element(button) |> render_click()
    render_async(view, 5_000)
    assert Repo.get!(Link, link.id).status == :active
    refute has_element?(view, "#sentry-trial-" <> link.id)
  end

  test "without a watch it offers one, and says why it can't start", %{conn: conn} = c do
    view = opened(conn, c.path)
    view |> element("#sentry-begin") |> render_click()
    assert has_element?(view, "#sentry-setup", "Sentry project and environment")
    assert has_element?(view, "#sentry-no-login")

    view
    |> element("#sentry-watch-form")
    |> render_submit(%{"place" => "checkout-api/production"})

    render_async(view, 5_000)

    assert has_element?(view, "#sentry-setup-error", "Pick a Sentry login and a board.")
    assert Repo.all(Link) == []
  end

  test "the setup opens while another machine still has to say its logins", %{conn: conn} = c do
    FleetStub.peer!("annex")
    FleetStub.link!("annex")
    test = self()

    # It holds its event stream open here and takes its time with the answer.
    start_supervised!(
      {Task,
       fn ->
         Line.open("annex", Line.kinds())
         send(test, :open)
         receive do: ({:line_question, text} -> send(test, {:asked_there, Jason.decode!(text)}))
         receive do: (:never -> :ok)
       end}
    )

    assert_receive :open
    view = opened(conn, c.path)
    view |> element("#sentry-begin") |> render_click()
    assert has_element?(view, "#sentry-asking", "annex")
    refute has_element?(view, "#sentry-no-login")

    assert_receive {:asked_there, %{"id" => id, "kind" => "events"}}, 5_000
    login = %{"provider" => "sentry", "workspace" => "sentry.test/northstar", "login" => "sentry"}
    assert :ok = Line.take("annex", id, 200, %{"logins" => [login]})
    render_async(view, 5_000)
    refute has_element?(view, "#sentry-asking")
    assert has_element?(view, "#sentry-watch-form", "sentry.test/northstar on annex")
  end

  test "a start that fails after the sheet was closed says so on the page" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, sentry: SentryTab.new()}}
    failed = {:exit, :killed}
    assert {:halt, socket} = SentryTab.handle_async({:sentry_act, "watch"}, failed, socket)
    assert %{said: "That did not work" <> _, setup: nil, busy?: false} = socket.assigns.sentry
  end

  test "a personal project has no such tab", %{conn: conn} do
    n = System.unique_integer([:positive])
    fields = %{name: "Garden #{n}", slug: "garden-#{n}", domain: :personal}
    {:ok, project} = Projects.create(:owner, fields)
    {:ok, view, _html} = live(conn, "/projects/#{project.slug}?tab=sentry")
    refute has_element?(view, "#tab-sentry")
    refute has_element?(view, "#sentry-tab")
  end

  describe "a project of a linked machine" do
    @caps ~w(project_sentry)

    # annex is this machine too, so its page reads what the real endpoint answers.
    # An `older?` one sends its chart without saying that it takes acts.
    defp annex!(project, caps, older? \\ false) do
      there = %{"slug" => project.slug, "name" => project.name, "domain" => "work", "lead" => nil}
      capabilities = Map.new(caps, &{&1, true})

      snapshot =
        Map.merge(FleetStub.snapshot(), %{"leads" => [there], "capabilities" => capabilities})

      page = "/peer/v1/projects/" <> project.slug

      FleetStub.online!("annex", snapshot, fn
        %{request_path: ^page} = conn ->
          Req.Test.json(conn, Map.merge(there, %{"workers" => [], "boards" => []}))

        conn ->
          answer =
            conn
            |> put_req_header("x-ontic-peer", "homebox")
            |> AgentEndpoint.call(AgentEndpoint.init([]))

          if older? and String.ends_with?(conn.request_path, "/sentry"),
            do: Req.Test.json(conn, answer.resp_body |> Jason.decode!() |> Map.delete("acts")),
            else: answer
      end)

      # The page asks with the key it has for annex, and annex knows it as homebox's.
      FleetStub.link!("homebox")
      FleetStub.write_key!("homebox", "key-for-annex")
    end

    test "looks as it does there, with the titles from the machine that has the login",
         %{conn: conn} = c do
      link = seed!(c)
      annex!(c.project, @caps)
      view = opened(conn, "/instances/annex/projects/#{c.project.slug}?tab=sentry")
      render_async(view, 5_000)
      assert has_element?(view, "#sentry-needs", "1 needs you")
      assert has_element?(view, lane(link, 31), SentryChartRows.titles()["31"])
    end

    test "takes the owner's answer, Turn on and Stop", %{conn: conn} = c do
      link = seed!(c)
      annex!(c.project, @caps)
      path = "/instances/annex/projects/#{c.project.slug}?tab=sentry"
      view = opened(conn, path)
      render_async(view, 5_000)
      view |> element(lane(link, 28)) |> render_click()
      view |> element("#sentry-answer-noise") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#sentry-said", "noise for 90 days")
      assert %{state: :known_noise} = Repo.get_by!(Incident, link_id: link.id, n: 28)

      TestEnv.put(Sentry, sends: true)
      days = DateTime.add(c.now, -4, :day)
      Repo.update!(Ecto.Changeset.change(Repo.reload!(link), status: :shadow, shadow_at: days))
      view = opened(conn, path)
      render_async(view, 5_000)
      view |> element("#sentry-turn-on-" <> link.id) |> render_click()
      render_async(view, 5_000)
      assert %{status: :active} = Repo.reload!(link)

      view |> element("#sentry-gear") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#sentry-watch-form")
      view |> element("#sentry-watched-#{link.id} button") |> render_click()
      render_async(view, 5_000)
      # Its claims board is made up, so the watch rests until the board answers.
      assert %{status: :paused} = Repo.reload!(link)
      assert has_element?(view, "#sentry-setup-error")
    end

    test "shows the errors of an older Ontic and says where to act", %{conn: conn} = c do
      link = seed!(c)
      annex!(c.project, @caps, true)
      view = opened(conn, "/instances/annex/projects/#{c.project.slug}?tab=sentry")
      render_async(view, 5_000)
      view |> element(lane(link, 28)) |> render_click()
      assert has_element?(view, "#sentry-answers", "Answer it on annex.")
      refute has_element?(view, "#sentry-answer-noise")
      view |> element("#sentry-details-close") |> render_click()
      view |> element("#sentry-gear") |> render_click()
      assert has_element?(view, "#sentry-setup", "Change this on annex.")
      refute has_element?(view, "#sentry-watch-form")
    end

    test "an act that comes twice is done once, and only over a link that serves the project",
         c do
      TestEnv.put(Sentry, sends: true)
      days = DateTime.add(c.now, -4, :day)
      link = seed!(c, %{status: :shadow, shadow_at: days})
      act = &LinkedSentry.run(c.project.slug, Map.put(&1, "id", link.id), &2)

      on = %{"act" => "turn_on"}
      assert :none = act.(on, [:personal])
      assert %{status: :shadow} = Repo.reload!(link)
      assert {:ok, %{"said" => nil}} = act.(on, [:work])
      %{active_at: at} = Repo.reload!(link)
      assert {:ok, %{"said" => nil}} = act.(on, [:work])
      assert %{active_at: ^at} = Repo.reload!(link)

      assert {:error, "This watch is not there" <> _} =
               LinkedSentry.run(c.project.slug, %{"act" => "stop", "id" => "nobody"}, [:work])

      # A link for work alone hears of no other machine.
      FleetStub.peer!("shed")
      slug = c.project.slug
      assert {:ok, %{"machines" => []}} = LinkedSentry.answer_choices(slug, %{}, [:work])
      both = [:work, :personal]
      assert {:ok, %{"machines" => ["shed"]}} = LinkedSentry.answer_choices(slug, %{}, both)
    end

    test "says that an older Ontic needs an update", %{conn: conn} = c do
      seed!(c)
      annex!(c.project, [])
      view = opened(conn, "/instances/annex/projects/#{c.project.slug}?tab=sentry")
      assert has_element?(view, "#sentry-note", "annex runs an older Ontic")
    end

    @tag spec: "ontic.sentry.titles"
    test "gives its titles only for a login and a domain that the link serves", c do
      seed!(c)

      asked = %{
        "workspace" => "sentry.test/northstar",
        "login" => "sentry",
        "project" => "1",
        "environment" => "production"
      }

      assert {:ok, %{"titles" => %{"28" => _title}}} = LinkedSentry.answer_login(asked, [:work])
      assert {:error, _why} = LinkedSentry.answer_login(asked, [:personal])
      assert {:error, _why} = LinkedSentry.answer_login(%{asked | "login" => "other"}, [:work])
      assert :none = LinkedSentry.answer(c.project.slug, [:personal])
      assert :none = LinkedSentry.answer_titles(c.project.slug, [:personal])
    end
  end
end
