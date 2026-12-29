defmodule OnticWeb.ThreadSwitchTest do
  # The composer's quick switches (ontic.web.threads.req.composer_switch)
  # and the switch dividers they leave in the thread
  # (ontic.web.threads.req.switch_dividers), live and from storage.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  import Ontic.RuntimeCase,
    only: [await_event: 2, await_status: 2, env_pm!: 0, env_slug: 0, eventually: 2]

  alias Ontic.{Agents, FakeHarness, Repo, Runtime, ToolsHelpers}
  alias Ontic.Harness.History.Claude, as: History
  alias Ontic.Harness.Models.Catalog
  alias Ontic.Sessions.Session

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{log: fake.log}
  end

  defp start!(agent) do
    {:ok, id} = Runtime.start_session(agent, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    id
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  defp values(view, menu) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("##{menu}-menu [data-value]")
    |> LazyHTML.attribute("data-value")
  end

  defp pick_model(view, value),
    do: view |> element("#composer-model-picker-menu [data-value='#{value}']") |> render_click()

  defp pick_effort(view, level),
    do: view |> element("#composer-effort-picker-menu [data-value='#{level}']") |> render_click()

  @tag spec: ["ontic.web.threads.req.permission_toggle", "ontic.web.threads.req.composer_switch"]
  test "starter Codex keeps Run free on a switch and takes either permission", %{
    conn: conn
  } do
    %{agent: agent} = env_pm!()
    {:ok, _} = Agents.update(:owner, agent, %{permission: :run_free}, agent.version)

    Ontic.TestEnv.put(Ontic.Instances.Config,
      seed_set: :starter,
      enabled_harnesses: [:claude, :codex]
    )

    view = page(conn, ~p"/chat/#{env_slug()}")
    pick_model(view, "codex:personal:gpt-6.3-astra")
    assert %{permission: :run_free, harness: :codex} = version()
    assert has_element?(view, "#permission-switch[aria-checked=true]:not([disabled])")
    view |> element("#permission-switch") |> render_click()
    assert %{permission: :ask, harness: :codex} = version()
    view |> element("#thread-info") |> render_click()
    view |> element("#permission-switch-phone[aria-checked=false]") |> render_click()
    assert %{permission: :run_free, harness: :codex} = version()
  end

  defp version, do: Agents.current_version(Agents.get(env_slug()))

  @tag spec: [
         "ontic.web.threads.req.composer_switch",
         "ontic.web.threads.req.mobile_composer_dock",
         "ontic.helpers.models_catalog"
       ]
  test "the phone browses harnesses and profiles, and standalone threads keep Persistent and fallback models",
       %{conn: conn} do
    %{agent: agent} = env_pm!()
    assert {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:codex, "team.eu"}, :personal)

    :ok =
      Catalog.put_for_test(:codex, "team.eu", [
        %{id: "gpt-6.3-astra", default_effort: "high", efforts: ~w(high ultra persistent)},
        %{id: "gpt-6.2-sol", older?: true, efforts: ["high"]}
      ])

    id = start!(agent)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/#{env_slug()}")

    assert has_element?(
             view,
             ~s(#composer-dock[phx-hook="OnticWeb.ThreadComponents.ComposerDock"] ) <>
               "button#composer-reopen[aria-controls=composer-card]"
           )

    render_click(view, "open_composer_picker", %{"picker" => "model"})
    assert has_element?(view, "#composer-model-sheet[role=dialog][data-header-clear]")

    assert has_element?(
             view,
             "#composer-model-sheet p",
             "Switching ends this session after its turn."
           )

    view |> element("#composer-model-harness-codex") |> render_click()
    view |> element(~s([id="composer-profile-team.eu"])) |> render_click()

    assert has_element?(
             view,
             "#composer-older-codex-7465616d2e6575-models.hidden [data-value='codex:team.eu:gpt-6.2-sol']"
           )

    view
    |> element("#composer-current-models [data-value='codex:team.eu:gpt-6.3-astra']")
    |> render_click()

    await_status(id, :ended)
    assert %{harness: :codex, profile: "team.eu", model: "gpt-6.3-astra"} = version()
    refute has_element?(view, "#composer-model-sheet")

    render_click(view, "open_composer_picker", %{"picker" => "effort"})
    assert has_element?(view, "#composer-effort-sheet [data-value=persistent]", "Persistent")
    view |> element("#composer-effort-sheet [data-value=ultra]") |> render_click()
    assert version().effort == :ultra
    refute has_element?(view, "#composer-effort-sheet")

    assert {:ok, thread} =
             Ontic.Threads.create_standalone(
               %{
                 harness: :codex,
                 profile: "personal",
                 model: "gpt-6.1-terra",
                 effort: :persistent,
                 title: "Review"
               },
               by: :owner
             )

    assert Repo.reload!(thread).effort == :persistent
    standalone = page(conn, "/chat/#{thread.id}")

    assert has_element?(
             standalone,
             "#composer-model-picker-menu [data-value='codex:personal:gpt-6.1-terra'][aria-checked=true]:not([data-page])"
           )
  end

  @tag spec: [
         "ontic.web.threads.req.composer_switch",
         "ontic.web.threads.req.switch_dividers",
         "ontic.web.threads.scenario.quick_switch_effort_then_harness",
         "ontic.web.threads.req.harness_select"
       ]
  test "switching waits for a running turn, ends an idle session at once, and deduplicates pending dividers",
       %{conn: conn} do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-1", "!approval Bash")
    await_event(id, {:approval_requested, _})
    view = page(conn, ~p"/chat/#{env_slug()}")
    other = page(conn, ~p"/chat/#{env_slug()}")

    assert values(view, "composer-model-picker") ==
             ~w(claude:personal:opus claude:personal:fable claude:personal:sonnet claude:personal:haiku
                claude:work:opus claude:k3:opus claude:personal:opus codex:personal:gpt-6.3-astra antigravity:default:gemini-4-neon grok:personal:grok-4.7)

    assert values(view, "composer-effort-picker") == ~w(default low medium high xhigh max)

    # While a turn is waiting, a pick saves and the turn goes on.
    high = "#entries [data-entry=switch-divider][data-label='Claude Opus · High']"
    pick_effort(view, "high")
    assert has_element?(view, "#composer-switching", "after this turn")
    assert %{harness: :claude, model: "opus", effort: :high} = version()
    assert %{status: :waiting} = Runtime.info(id)
    refute has_element?(view, high)
    refute has_element?(other, high)

    view |> element("#switch-stop-now") |> render_click()
    await_status(id, :ended)
    assert Repo.get!(Session, id).end_reason == :harness_switched

    # It has no time until the next message makes it happen.
    assert eventually(fn -> has_element?(view, high <> ":not([data-stamp])") end, 5_000)
    assert eventually(fn -> has_element?(other, high <> ":not([data-stamp])") end, 5_000)

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "Same plan?", "message_id" => "m-same"})

    assert eventually(fn -> Runtime.lookup({:chat, agent.id}) not in [nil, id] end, 5_000)

    assert eventually(
             fn -> has_element?(view, "#entries [data-entry=you]", "Same plan?") end,
             5_000
           )

    assert eventually(
             fn ->
               has_element?(view, "#entries [data-entry=agent]") and
                 :sys.get_state(view.pid).socket.assigns.status not in [:running, :waiting]
             end,
             5_000
           )

    assert has_element?(view, high <> "[data-stamp]")
    assert eventually(fn -> has_element?(other, high <> "[data-stamp]") end, 5_000)

    # Idle harness switches save immediately, update effort options, and collapse pending dividers.
    pick_model(view, "codex:personal:gpt-6.3-astra")
    assert %{harness: :codex, model: "gpt-6.3-astra", effort: :high} = version()
    refute has_element?(view, "#composer-switching")
    assert has_element?(view, "#entries [data-entry=switch-divider]", "GPT-6.3 Astra · High")

    pick_effort(view, "max")
    pick_model(view, "grok:personal:grok-4.7")
    assert %{harness: :grok, effort: nil} = version()
    assert values(view, "composer-effort-picker") == ~w(default low medium high)

    dividers = fn target ->
      target
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#entries [data-entry=switch-divider]")
      |> LazyHTML.attribute("data-label")
    end

    assert dividers.(view) == ["Claude Opus · High", "Grok 4.7"]
    grok = "#entries [data-entry=switch-divider][data-harness=grok]"
    assert has_element?(view, grok <> ":not([data-stamp])")
    assert eventually(fn -> dividers.(other) == ["Claude Opus · High", "Grok 4.7"] end, 5_000)

    pick_model(view, "claude:personal:opus")
    pick_effort(view, "high")
    assert dividers.(view) == ["Claude Opus · High"]
  end

  @tag spec: ["ontic.web.threads.req.switch_dividers", "ontic.runtime.session.req.recovery"]
  test "a session that wakes after a restart leaves its divider where it was", %{conn: conn} do
    %{agent: agent} = env_pm!()
    first = start!(agent)
    :ok = Runtime.send_message(first, "m-1", "!reply Done")
    await_status(first, :idle)
    pick_effort(page(conn, ~p"/chat/#{env_slug()}"), "high")
    assert eventually(fn -> Runtime.lookup({:chat, agent.id}) == nil end, 5_000)

    id = start!(Agents.get(env_slug()))
    :ok = Runtime.send_message(id, "m-2", "!reply On high")
    await_status(id, :idle)
    %{started_at: started} = session = Repo.get!(Session, id)

    said = fn id, role, text, seconds ->
      at = started |> DateTime.add(seconds) |> DateTime.to_iso8601()
      %{message_id: id, role: role, text: text, tools: [], at: at}
    end

    history = [said.("p-2", :user, "Go on", 1), said.("a-2", :assistant, "On high", 2)]
    FakeHarness.put_env(FakeHarness, history: history)

    pid = Runtime.whereis(id)
    :ok = DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
    assert [{^id, :live}] = Ontic.Runtime.Recovery.run([session], fn _ -> flunk("it started") end)

    drawn = fn view ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#entries [data-entry]")
      |> LazyHTML.attribute("data-entry")
      |> Enum.filter(&(&1 in ~w(switch-divider you agent)))
    end

    view = page(conn, ~p"/chat/#{env_slug()}")
    assert drawn.(view) == ~w(switch-divider you agent)

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "!reply Awake", "message_id" => "m-3"})

    awake = fn -> has_element?(view, "#entries [data-entry=agent]", "Awake") end
    assert eventually(awake, 5_000)
    assert Runtime.lookup({:chat, agent.id}) == id
    assert drawn.(view) == ~w(switch-divider you agent you agent)
  end

  ## From storage

  defp jsonl!(records) do
    home = Ontic.TestTmp.dir!("claude-switch")
    id = Ecto.UUID.generate()
    path = Path.join([home, "projects", History.project_dir("/tmp/ontic-work"), id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")))
    {id, %{"harness" => "claude", "home" => home, "id" => id, "store" => path}}
  end

  defp prompt(text, at),
    do: %{
      "type" => "user",
      "uuid" => Ecto.UUID.generate(),
      "timestamp" => at,
      "message" => %{"role" => "user", "content" => text}
    }

  defp said(id, text, at),
    do: %{
      "type" => "assistant",
      "uuid" => Ecto.UUID.generate(),
      "timestamp" => at,
      "message" => %{
        "id" => id,
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => text}]
      }
    }

  defp row!(agent, attrs) do
    version = Agents.current_version(agent)

    Repo.insert!(
      struct!(
        Session,
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: version.id,
            kind: :chat,
            harness: :claude,
            model: "opus",
            profile: "personal",
            domain: :personal,
            project_id: agent.project_id,
            status: :ended,
            end_reason: :idle
          },
          attrs
        )
      )
    )
  end

  @tag spec: [
         "ontic.web.threads.req.switch_dividers",
         "ontic.web.threads.scenario.divider_from_storage"
       ]
  test "a resumed session on another effort reads its divider in the thread and on its own page",
       %{conn: conn} do
    # The reader reads Claude storage through the real Claude module.
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    %{agent: agent} = env_pm!()

    {hsid, pointer} =
      jsonl!([
        prompt("First question", "2026-12-09T17:01:00Z"),
        said("msg_1", "First answer.", "2026-12-09T17:01:10Z"),
        prompt("Second question", "2026-12-09T17:31:00Z"),
        said("msg_2", "Second answer.", "2026-12-09T17:31:10Z")
      ])

    first =
      row!(agent, %{
        harness_session_id: hsid,
        pointer: pointer,
        started_at: ~U[2026-12-09 17:00:00.000000Z],
        ended_at: ~U[2026-12-09 17:10:00.000000Z]
      })

    second =
      row!(agent, %{
        effort: :high,
        harness_session_id: hsid,
        pointer: pointer,
        parent_session_id: first.id,
        started_at: ~U[2026-12-09 17:30:00.000000Z],
        ended_at: ~U[2026-12-09 17:40:00.000000Z]
      })

    view = page(conn, ~p"/chat/#{env_slug()}")
    divider = "[data-entry=switch-divider][data-harness=claude][data-label='Claude Opus · High']"
    assert has_element?(view, "#entries #entry-switch-#{second.id} #{divider}")

    # It sits between the first turn's answer and the second question.
    texts =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#entries > [id]")
      |> Enum.map(&LazyHTML.text/1)

    index = fn text -> Enum.find_index(texts, &(&1 =~ text)) end
    assert index.("First answer.") < index.("Claude Opus · High")
    assert index.("Claude Opus · High") + 1 == index.("Second question")
    assert Enum.count(texts, &(&1 =~ "Claude Opus · High")) == 1

    {:ok, reader, _html} = live(conn, ~p"/sessions/#{second.id}")
    assert eventually(fn -> has_element?(reader, "#reader-switch #{divider}") end, 5_000)

    {:ok, before, _html} = live(conn, ~p"/sessions/#{first.id}")
    assert eventually(fn -> has_element?(before, "#turns [id]") end, 5_000)
    refute has_element?(before, "#reader-switch")
  end
end
