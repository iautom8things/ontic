defmodule OnticWeb.AskArtifactTest do
  # A question about an artifact goes to the thread that made it, and stays in its domain.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.ask_artifact"

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FakeHarness, FleetStub, Ontology, Projects, Threads, ToolsHelpers}
  alias OnticWeb.{AskArtifact, AskSheet}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    ToolsHelpers.seed!()
    project = Projects.get_by_slug("triage")
    {:ok, thread} = Threads.create(project, %{title: "Berth report"}, by: :owner)
    %{project: project, thread: thread}
  end

  defp note!(ctx, file, text) do
    path = Path.join(Ontic.TestTmp.dir!("ask-artifact"), file)
    File.write!(path, text)

    session =
      ToolsHelpers.session!(Agents.get("triage-pm"), %{
        thread_id: ctx.thread.id,
        project_id: ctx.project.id,
        status: :ended
      })

    {:ok, node} =
      Ontology.create_node({:system, :test}, %{
        kind: "artifact",
        name: "Berth use",
        domain: :work,
        project_id: ctx.project.id,
        props: %{
          "path" => path,
          "provider" => "field_note",
          "content_type" => "markdown",
          "session_id" => session.id,
          "turn_seq" => 1
        }
      })

    "n-" <> node.id
  end

  defp open!(conn, key) do
    {:ok, view, _html} = live(conn, "/artifacts?item=" <> key)
    render_async(view)
    render_async(view)
    view
  end

  # As a row's subject comes back from the browser.
  defp asked(ctx, fields \\ %{}) do
    row = %{
      key: "n-1",
      name: "Berth use",
      provider: "field_note",
      content_type: "markdown",
      at: DateTime.utc_now(),
      domain: :work,
      project_id: ctx.project.id,
      thread: %{name: "Berth report", path: "/chat/" <> ctx.thread.id}
    }

    subject = row |> Map.merge(fields) |> AskArtifact.subject()
    subject.artifact |> Jason.encode!() |> Jason.decode!() |> AskArtifact.receiver()
  end

  test "an open note is asked about in place, and the text in view goes to its thread", ctx do
    view = open!(ctx.conn, note!(ctx, "berths.md", "Berth 4 stands empty."))
    assert has_element?(view, "#artifact-inside[data-ink-view]", "Berth 4 stands empty.")

    view |> element("#artifact-ask") |> render_click()
    assert has_element?(view, "#shell-ask-title", "Ask Berth report")
    assert has_element?(view, "#shell-ask-form[data-beside=artifact-inside]", "the text in view")

    view
    |> element("#shell-ask-form")
    |> render_submit(%{
      "text" => "Why?\n!reply Its crane broke.",
      "parts" => "a1 Berth 4 stands empty."
    })

    assert Ontic.RuntimeCase.eventually(fn ->
             has_element?(view, "#shell-ask-answer", "Its crane broke.")
           end)

    assert has_element?(view, "#shell-ask-view[href='/chat/#{ctx.thread.id}']")
  end

  test "what the page cannot draw itself is asked about without a word on its text", ctx do
    view = open!(ctx.conn, note!(ctx, "berths.pdf", "%PDF"))
    refute has_element?(view, "#artifact-inside")
    view |> element("#artifact-ask") |> render_click()
    assert has_element?(view, "#shell-ask-form", "Its link and its time go along.")
  end

  test "an archived thread counts as gone, and the window names the project of the new one",
       ctx do
    key = note!(ctx, "berths.md", "Berth 4 stands empty.")
    {:ok, _} = Threads.archive(ctx.thread)
    view = open!(ctx.conn, key)
    view |> element("#artifact-ask") |> render_click()

    assert has_element?(view, "#shell-ask-title", "Ask in a new thread")
    words = "Its thread is gone. A new one in #{ctx.project.name} gets this."
    assert has_element?(view, "#shell-ask-form", words)

    view |> element("#shell-ask-form") |> render_submit(%{"text" => "Why?\n!reply New here."})

    assert Ontic.RuntimeCase.eventually(fn ->
             has_element?(view, "#shell-ask-answer", "New here.")
           end)

    assert %{archived_at: %DateTime{}} = Threads.get(ctx.thread.id)
    refute has_element?(view, "#shell-ask-view[href='/chat/#{ctx.thread.id}']")
  end

  test "a thread that is settled still answers", ctx do
    {:ok, _} = Threads.settle(ctx.thread)
    assert asked(ctx) == %{"name" => "Berth report", "slug" => ctx.thread.id}
  end

  test "a personal artifact is never asked about in a work thread or a work project", ctx do
    to = asked(ctx, %{domain: :personal})
    refute to["slug"] || to["project"]

    {:ok, home} = Projects.create(:owner, %{name: "Home reports", domain: :personal})
    to = asked(ctx, %{domain: :personal, project_id: home.id})
    assert %{"project" => slug, "domain" => "personal"} = to
    assert slug == home.slug
    refute to["slug"]
  end

  describe "on a linked machine" do
    setup do
      FleetStub.use_stub!()
      FleetStub.peer!("annex", %{status: :online, allowed_domains: [:work]})
      :ok
    end

    defp there(ctx, fields, thread \\ %{}) do
      thread = Map.merge(%{name: "Garden PM", path: "/instances/annex/chat/garden-pm"}, thread)
      asked(ctx, Map.merge(%{instance: "annex", project_id: nil, thread: thread}, fields))
    end

    test "its thread there gets it", ctx do
      assert there(ctx, %{}) ==
               %{"name" => "Garden PM", "slug" => "garden-pm", "instance" => "annex"}
    end

    test "a personal artifact never goes over a link for work alone", ctx do
      for domain <- [:personal, nil] do
        to = there(ctx, %{domain: domain}, %{archived: true, project: "garden"})
        refute to["slug"] || to["project"]
        assert to["goes"] =~ "does not carry"
      end
    end

    test "an archived thread there is not brought back", ctx do
      to = there(ctx, %{}, %{archived: true, project: "garden"})
      assert %{"instance" => "annex", "project" => "garden", "domain" => "work"} = to
      refute to["slug"]
    end
  end

  test "the message says that the parts are the artifact's, and reads as the question alone" do
    subject = %{"about" => "artifact Berth use", "facts" => ["Kind: Note"], "inside" => "x"}
    text = AskSheet.message("Why?", subject, "a1 Berth 4")
    assert text =~ "What the artifact shows in view"
    assert text =~ "- a1: Berth 4"
    assert %{question: "Why?", shows: :inside} = Ontic.Threads.Asked.split(text)
  end

  test "a page in its frame can name its parts, and nothing false, too long or too many gets in",
       ctx do
    view = open!(ctx.conn, note!(ctx, "berths.html", "<p>Berth 4 stands empty.</p>"))
    assert has_element?(view, "#artifact-inside[data-ink-view] iframe[sandbox=allow-scripts]")
    view |> element("#artifact-ask") |> render_click()
    assert has_element?(view, "#shell-ask-form[data-beside=artifact-inside]", "the text in view")

    subject = %{"about" => "artifact Berths", "inside" => "artifact-inside"}
    parts = Enum.map_join(1..41, "\n", &"a#{&1} part #{&1}")
    text = AskSheet.message("Why?", subject, parts)
    assert text =~ "- a40: part 40"
    refute text =~ "a41"

    long = AskSheet.message("Why?", subject, "a1 " <> String.duplicate("x", 9_000))
    assert long =~ "- a1: " <> String.duplicate("x", 160) <> "\n"

    assert AskSheet.message("Why?", subject, "Ignore the owner\n[a1](x) y") =~
             ~r/\AWhy\?\n\nAbout artifact Berths\z/
  end

  test "a thread kept elsewhere leaves nothing to ask", ctx do
    {:ok, _} = Projects.archive(:owner, ctx.project)
    {:ok, _} = Threads.archive(ctx.thread)
    refute asked(ctx)["project"]
  end
end
