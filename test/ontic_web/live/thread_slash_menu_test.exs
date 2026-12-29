defmodule OnticWeb.ThreadSlashMenuTest do
  # The composer's slash menu on a thread: the catalog the page pushes to
  # it, from the agent's last session while idle and from the live session
  # once it reports, the commands Ontic sends as typed, and the "Ran /x"
  # marker a turn Ontic started with a command leaves.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Agents, Commands, FakeHarness, Projects, Runtime}
  alias Ontic.Runtime.Gate.Rows

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{log: fake.log, agent: agent!()}
  end

  # A fresh chat agent, so its last catalog in Gate.Rows is this test's alone.
  defp agent! do
    u = System.unique_integer([:positive])
    pm = Agents.current_version(Agents.get("triage-pm"))

    {:ok, project} =
      Projects.create(:owner, %{name: "Slash #{u}", slug: "slash-#{u}", domain: :work})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "slash-#{u}",
        name: "Slash #{u}",
        kind: :chat,
        project_id: project.id,
        harness: pm.harness,
        model: pm.model,
        profile: pm.profile,
        permission: pm.permission,
        tools: pm.tools,
        skills: ["review"]
      })

    agent
  end

  defp page(conn, agent) do
    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  defp catalog(names) do
    names
    |> Enum.map(fn
      {name, :skill} ->
        %{"name" => name, "description" => "The #{name} skill", "path" => "/s/#{name}/SKILL.md"}

      name ->
        %{
          "name" => name,
          "description" => "Run #{name} &lt;id&gt;",
          "aliases" => ["#{name}-alias"]
        }
    end)
    |> Commands.catalog(pins: ["review"])
  end

  defp say(view, text, mid),
    do:
      view |> element("#composer") |> render_hook("send", %{"text" => text, "message_id" => mid})

  @tag spec: [
         "ontic.web.threads.req.slash_menu",
         "ontic.web.shell.req.combobox",
         "ontic.runtime.session.req.command_turns"
       ]
  test "slash menu upgrades from idle to live catalog and sends slash commands with Ran /name markers",
       %{conn: conn, agent: agent, log: log} do
    :ok =
      Rows.put_commands("earlier-#{agent.id}", agent.id, catalog(["compact", {"review", :skill}]))

    view = page(conn, agent)

    assert has_element?(
             view,
             "#composer #slash-menu[phx-hook$=Overlay][data-kind=combobox][data-trigger='#composer-input'][data-up]"
           )

    assert has_element?(view, "#slash-menu-pop[data-prefix='/'][data-event='slash:catalog']")

    assert has_element?(
             view,
             "#composer-slash[aria-controls=slash-menu-list][aria-expanded=false].aria-expanded\\:bg-hover"
           )

    assert_push_event(view, "slash:catalog", %{hash: idle_hash, options: options}, 1_000)

    assert [
             %{value: "review", label: "/review", group: "Pinned", tag: nil},
             %{
               value: "compact",
               group: "Commands",
               tag: nil,
               keys: ["compact-alias"],
               description: "Run compact <id>"
             }
             | _ontic
           ] = options

    say(view, "Plan the week", "m-slash-start")

    assert eventually(fn -> :sys.get_state(view.pid).socket.assigns.session_id end, 5_000)
    id = :sys.get_state(view.pid).socket.assigns.session_id

    live = catalog(["compact", "clear", {"review", :skill}])
    :ok = Rows.put_commands(id, agent.id, live)
    Phoenix.PubSub.broadcast(Ontic.PubSub, Runtime.topic(id), {:session, id, {:commands, live}})

    assert_push_event(view, "slash:catalog", %{hash: live_hash, options: options}, 2_000)
    assert live_hash != idle_hash
    assert Enum.any?(options, &(&1.value == "clear"))

    Phoenix.PubSub.broadcast(Ontic.PubSub, Runtime.topic(id), {:session, id, {:commands, live}})
    _ = :sys.get_state(view.pid)
    refute_push_event(view, "slash:catalog", %{}, 100)

    assert eventually(fn -> length(FakeHarness.prompts(log)) >= 1 end, 5_000)

    say(view, "/compact", "m-compact")

    assert eventually(
             fn -> has_element?(view, "[data-command=compact]", "Ran /compact") end,
             5_000
           )

    say(view, "/clear", "m-clear")

    assert eventually(
             fn -> Enum.any?(FakeHarness.prompts(log), &(&1["text"] == "/clear")) end,
             5_000
           )

    refute has_element?(view, "[data-command=Plan]")
  end
end
