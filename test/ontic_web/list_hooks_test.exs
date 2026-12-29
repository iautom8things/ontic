defmodule OnticWeb.ListHooksTest do
  @moduledoc """
  LiveView locks the element whose hook pushes an event until the server
  answers. A list inside a locked element loses rows that change meanwhile, so
  a hook around a list pushes with `pushAside` (assets/js/push_aside.js).
  """
  use OnticWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  import Ontic.RuntimeCase, only: [await_status: 2]

  alias Ontic.{FakeHarness, Runtime}

  @moduletag :web_pages

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    %{pm: pm} = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    {:ok, session} = Runtime.start_session(pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(session))
    :ok = Runtime.send_message(session, "question", "!reply Hello")
    await_status(session, :idle)

    %{session: session}
  end

  @push ~r/\.push(?:Event|EventTo)\(/

  @pages ~w(/ /threads /sessions /projects /projects/triage /projects/triage/archive /memory
            /prs /tickets /schedules /workers /artifacts /chat/triage-pm)

  test "a hook around a list never pushes from its own element", %{conn: conn, session: session} do
    around =
      for path <- ["/sessions/#{session}" | @pages],
          {:ok, view, _html} <- [live(conn, path)],
          hook <- view |> render_async(5_000) |> hooks_around_lists(),
          uniq: true,
          do: hook

    assert "OnticWeb.ThreadLive.ThreadScroll" in around

    scripts = scripts()
    # These push from their own element and lock the list. Use pushAside.
    assert Enum.filter(around, &(Map.fetch!(scripts, &1) =~ @push)) == []
  end

  test "the check sees a hook on the list and one around it, and no other" do
    html = """
    <div id="a" phx-hook="Around"><ul id="b" phx-hook="On" phx-update="stream"></ul></div>
    <div id="c" phx-hook="Beside"></div>
    """

    assert hooks_around_lists(html) == ["Around", "On"]
  end

  defp hooks_around_lists(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[phx-hook]:has([phx-update=stream]), [phx-hook][phx-update=stream]")
    |> LazyHTML.attribute("phx-hook")
    |> Enum.uniq()
  end

  # Every hook's JavaScript by the name the page gives it: a colocated one
  # carries its module's name, the others are constants in assets/js.
  defp scripts do
    colocated =
      for path <- Path.wildcard("lib/**/*.ex"),
          source = File.read!(path),
          [_, name, body] <-
            Regex.scan(~r/ColocatedHook\} name="(\.\w+)">(.*?)<\/script>/s, source),
          [_, module] <- Regex.scan(~r/^defmodule (\S+) do/m, source),
          into: %{},
          do: {module <> name, body}

    for path <- Path.wildcard("assets/js/*.js"),
        source = File.read!(path),
        [_, name, body] <-
          Regex.scan(~r/^(?:export )?const (\w+) = \{\n(.*?)^\}/ms, source),
        into: colocated,
        do: {name, body}
  end
end
