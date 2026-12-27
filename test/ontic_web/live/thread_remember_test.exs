defmodule OnticWeb.ThreadRememberTest do
  # /remember in a thread: the person's sentence is kept, shown with Undo and
  # never sent to the agent.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.Ontology.Fact
  alias Ontic.{FakeHarness, Repo}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded}
  end

  defp say(view, text) do
    mid = Ecto.UUID.generate()
    view |> element("#composer") |> render_hook("send", %{"text" => text, "message_id" => mid})
    mid
  end

  @tag spec: "ontic.web.threads.req.remember"
  test "a typed sentence is a rule, a decision or a trap of the project, with Undo", %{
    conn: conn,
    s: s
  } do
    {:ok, view, _} = live(conn, "/chat/triage-pm")

    for {typed, kind} <- [
          {"The pager rings before nine.", "rule"},
          {"decision: Reports go out on Mondays.", "decision"},
          {"Trap: The test inbox drops large files.", "trap"}
        ] do
      text = String.replace(typed, ~r/^(decision|Trap): /, "")
      mid = say(view, "/remember " <> typed)
      assert_push_event(view, "composer:sent", %{message_id: ^mid})
      assert has_element?(view, "#memory-receipt", "Remembered as a #{kind}")
      assert has_element?(view, "#memory-receipt", text)

      assert %Fact{review: :confirmed} = fact = Repo.get_by!(Fact, value_text: text)
      assert fact.project_id == s.triage.id
      assert Ontic.Memory.type(fact) == kind

      view |> element("#memory-undo") |> render_click()
      refute has_element?(view, "#memory-receipt")
      refute Fact.standing?(Repo.reload!(fact))
    end

    refute :sys.get_state(view.pid).socket.assigns.session_id
  end

  @tag spec: "ontic.web.threads.req.remember"
  test "a chat without a project keeps it for every project", %{conn: conn, s: s} do
    {:ok, view, _} = live(conn, "/chat/chief-of-staff")
    say(view, "/remember Invoices are numbered per year.")
    assert has_element?(view, "#memory-receipt", "Invoices are numbered per year.")

    assert %{project_id: nil, review: :confirmed} =
             Repo.get_by!(Fact, value_text: "Invoices are numbered per year.")

    refute is_nil(s.chief)
  end

  @tag spec: "ontic.web.threads.req.remember"
  test "nothing to say is refused in the field, and the same sentence twice has no Undo", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, "/chat/triage-pm")
    say(view, "/remember")
    assert has_element?(view, "#composer-error", "Write one sentence")
    refute has_element?(view, "#memory-receipt")

    say(view, "/remember Tags are signed.")
    refute has_element?(view, "#composer-error")
    say(view, "/remember Tags are signed.")
    assert has_element?(view, "#memory-receipt", "Known already as a rule")
    refute has_element?(view, "#memory-undo")
  end

  @tag spec: ["ontic.web.threads.req.remember", "ontic.web.threads.req.mid_sentence_skills"]
  test "a skill named remember keeps its row and says how to run it" do
    skill = %{"name" => "remember", "description" => "Its own", "path" => "/s/remember/SKILL.md"}
    commands = Ontic.Commands.catalog([skill], hidden: []).commands

    assert [%{tag: nil, anywhere: true, description: said}, %{tag: "Ontic"} = own] =
             commands
             |> OnticWeb.ThreadLive.slash_options(nil)
             |> Enum.filter(&(&1.value == "remember"))

    assert said =~ "please run /remember"
    refute own[:anywhere]
    assert Ontic.Commands.route("please run /remember", :claude) == :prompt
  end
end
