defmodule OnticWeb.Peer.EvalsPageTest do
  # Evals of this machine in a frame on a linked one: its own pages, with all that they can do.
  # async: false -- the example stands in for stored trials through the application environment
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages
  @moduletag spec: "ontic.studio.framed"

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FleetStub, Instances, TestTmp}
  alias Ontic.Evals.Sweeps
  alias Ontic.Fleet.Peer
  alias OnticWeb.StudioExample

  setup do
    Ontic.TestEnv.put(:studio_source, StudioExample)
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", Ecto.UUID.generate(), :operator)
    # One more linked machine, which no page in a frame names.
    FleetStub.peer!("attic", %{status: :online, snapshot: FleetStub.snapshot()})

    entry = %{
      name: "annex",
      ssh_target: "me@annex",
      allowed_domains: ~w(work personal),
      whole_machine: true
    }

    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
    :ok
  end

  defp open(path) do
    {:ok, view, _html} =
      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header(
        "authorization",
        "Bearer " <> File.read!(Peer.key_path("annex", :operator))
      )
      |> put_req_header("x-ontic-domains", "work,personal")
      |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/page" <> path)
      |> live()

    view
  end

  defp prefix, do: "/peer-ui/" <> Instances.name()

  test "the list chooses no machine, and its links and questions keep the prefix" do
    view = open("/evals")
    refute has_element?(view, "#studio-machine")
    assert has_element?(view, "#experiment-greeting[href='#{prefix()}/evals/greeting']")

    view |> element("#studio-question-time") |> render_click()
    assert_patch(view, prefix() <> "/evals?of=time")
    assert has_element?(view, "#trend-release a[href='#{prefix()}/evals/c']")
  end

  test "judges are asked about a pair and take their test, as on the machine itself" do
    view = open("/evals/asks-first/first/1?view=judges")
    view |> element("#pair-judges-ask") |> render_click()
    render_async(view)
    assert has_element?(view, "#pair-judges-refusal", "This is an example.")

    view = open("/evals/shorter/first/1?view=judges")
    view |> element("#pair-judges-claude-test", "Test it") |> render_click()
    render_async(view)
    assert has_element?(view, "#pair-judges-refusal", "This is an example.")

    view |> element("#pair-view-text") |> render_click()
    assert_patch(view, prefix() <> "/evals/shorter/first/1?view=text")
  end

  test "the button that starts runs names the machine and the login that they spend" do
    view = open("/evals/planned?start=1")
    on = "on #{Instances.name()} with Claude acme"
    assert has_element?(view, "#studio-start-go", on)
    refute has_element?(view, "#studio-stays")
    # The owner sits at another machine.
    assert has_element?(open("/evals/elsewhere?start=1"), "#studio-machines")
    refute has_element?(open("/evals/elsewhere?start=1"), "#studio-machines", "This machine")

    view |> element("#studio-start-close") |> render_click()
    assert_patch(view, prefix() <> "/evals/planned")
  end

  test "a change is written from the text of an agent and opens its plan" do
    view = open("/evals/new?agent=helper")
    view |> form("#studio-plan", %{"text" => "Say hello first."}) |> render_change()
    view |> form("#studio-plan") |> render_submit()
    assert_redirect(view, prefix() <> "/evals/planned-first?start=1")
  end

  test "a sweep is set up, and the page stays to say so" do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "shop-#{System.unique_integer([:positive])}",
        name: "Shop",
        kind: :chat,
        harness: :claude,
        model: "a-model",
        profile: "personal",
        permission: :ask,
        instructions: "Look after the shop.\n\n- Mumble slowly.\n"
      })

    folder = TestTmp.dir!("framed-sweep")
    whole!(folder)
    view = open("/evals/sweeps/" <> agent.slug)
    view |> element("#sweep-form") |> render_change(%{"folder" => folder, "cron" => "0 3 * * *"})
    view |> element("#sweep-part-1") |> render_click()
    view |> element("#sweep-sure") |> render_click()
    assert has_element?(view, "#sweep-save", "on #{Instances.name()} with Claude personal")
    view |> element("#sweep-save") |> render_click()

    assert has_element?(view, "#toasts", "Set up. Nothing has run yet.")
    assert has_element?(view, "#sweep-now", "Tasks from")
    assert Sweeps.of_agent(agent.id)
  end

  defp whole!(folder) do
    main = [{"greet", nil, nil}, {"same", "known same", "Keep notes."}]
    planted = {"planted", "known planted", "Keep notes.\nEnd with quill."}
    safe = for n <- 1..5, do: {"safe#{n}", "safety", nil}

    for {name, role, changed} <- main ++ [planted | safe] do
      role = role && "## Role\n\n#{role}\n\n"
      texts = changed && "## Text today\n\nKeep notes.\n\n## Text changed\n\n#{changed}\n\n"

      File.write!(
        Path.join(folder, name <> ".md"),
        "# #{name}\n\n#{role}#{texts}## Prompt\n\nHello?\n\n## Main check\n\n- reply has \"hello\"\n"
      )
    end
  end
end
