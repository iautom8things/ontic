defmodule OnticWeb.ModelsComposerTest do
  # MODELS1: the composer's model menu reads the profile's catalog, with
  # Older versions, the Profile group and its refusals, the Fast control,
  # refusals inside the card, a plain New thread and its Move into project
  # card.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ecto.Query, only: [from: 2, limit: 2]
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FakeHarness, HostCatalog, Projects, Repo, Runtime, Threads}
  alias Ontic.Harness.{Claude, Codex}
  alias Ontic.Harness.Models.Catalog
  alias Ontic.HostCatalog.Accounts
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Move
  alias OnticWeb.ObjectComponents

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{log: fake.log}
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  defp records(path), do: path |> File.stream!() |> Enum.map(&Jason.decode!/1)

  defp claude_catalog! do
    [models] =
      for %{"dir" => "in", "msg" => %{"type" => "control_response"} = msg} <-
            records("test/fixtures/claude/probe_models_work.jsonl"),
          do: msg["response"]["response"]["models"]

    :ok = Catalog.put_for_test(:claude, "work", Claude.model_entries(models))
  end

  defp codex_catalog!(profile) do
    data =
      for %{"dir" => "in", "msg" => %{"result" => %{"data" => [%{"model" => _} | _] = data}}} <-
            records("test/fixtures/codex/probe_models_#{profile}.jsonl"),
          model <- data,
          do: model

    :ok = Catalog.put_for_test(:codex, profile, Codex.model_entries(data))
  end

  defp flash(view), do: :sys.get_state(view.pid).socket.assigns.flash

  @tag spec: ["ontic.web.threads.req.composer_switch", "ontic.platform.profile_accounts"]
  test "the composer's pill is short, and its title and the open menu keep the whole name",
       %{conn: conn} do
    account = fn org ->
      status = %{"loggedIn" => true, "email" => "sam@example.test", "orgId" => org}
      {:ok, true, name, key} = Accounts.claude(Map.put(status, "orgName", org))
      %{signed_in?: true, name: name, key: key, since: nil, at: DateTime.utc_now()}
    end

    HostCatalog.put_for_test(%{
      profiles: %{claude: ["work", "personal"], codex: ["personal"]},
      accounts: %{
        {:codex, "personal"} => %{account.("Acme") | key: "codex"},
        {:claude, "work"} => account.("Acme"),
        {:claude, "personal"} => account.("sam@example.test's Organization")
      }
    })

    names = %{"work" => "sam@example.test, Acme", "personal" => "sam@example.test"}
    pill = "#composer-model-picker-button [data-profile]"

    for {profile, short} <- [{"work", "Acme"}, {"personal", "sam@example.test"}] do
      {:ok, thread} = Threads.create_standalone(%{profile: profile}, by: :owner)
      view = page(conn, "/chat/" <> thread.id)

      assert view |> element(pill <> " > span.truncate") |> render() |> text() == short
      assert has_element?(view, pill <> "[title='#{names[profile]}'].max-w-48\\!")

      # The menu says every whole name, and lets a long one wrap.
      for {other, name} <- names do
        tag = "#composer-model-picker-menu [data-profile=#{other}]"
        assert view |> element(tag <> " > span:last-child") |> render() |> text() == name
        refute has_element?(view, tag <> ".max-w-64")
      end

      other = "#composer-model-picker-menu [data-value^='codex:'] [title]"
      assert view |> element(other) |> render() |> text() == names["work"]
      assert has_element?(view, other <> ".wrap-anywhere:not(.truncate)")
    end
  end

  defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()

  @tag spec: [
         "ontic.web.threads.req.composer_switch",
         "ontic.web.threads.req.composer_refusal",
         "ontic.runtime.session.req.plain_thread"
       ]
  test "the model menu reads the catalog, handles plain threads, and moves the chief of staff to a work login",
       %{conn: conn} do
    claude_catalog!()
    {:ok, thread} = Threads.create_standalone(%{profile: "work"}, by: :owner)
    view = page(conn, "/chat/" <> thread.id)

    assert has_element?(view, "#thread-empty [data-mark=harness] [data-harness=claude]")
    assert has_element?(view, "#thread-empty", "New thread")
    refute has_element?(view, "#thread-definition")
    assert has_element?(view, "#composer-input[placeholder='Message Claude']")

    assert has_element?(view, "#composer-model-picker-button", "Opus 5.5")

    assert has_element?(
             view,
             "#composer-model-picker-button [data-profile=work][data-domain=work]"
           )

    assert has_element?(
             view,
             "#composer-model-picker-menu [data-value='claude:work:fable']",
             "Fable 5.2"
           )

    assert has_element?(view, "#composer-model-picker-older:not([data-page])", "Older versions")

    assert has_element?(
             view,
             "#composer-model-picker-menu [data-page=older].hidden[data-value='claude:work:claude-mythos-5-2']",
             "Mythos 5.2"
           )

    for profile <- ~w(work k3 personal) do
      assert has_element?(
               view,
               "#composer-model-picker-menu [role=menuitemradio] [data-profile=#{profile}]"
             )
    end

    # A model that takes no effort level shows no effort switch.
    render_click(view, "pick_model", %{"pick" => "claude:work:claude-haiku-4-5-20251001"})
    assert %{model: "claude-haiku-4-5-20251001", effort: nil} = Threads.get(thread.id)
    refute has_element?(view, "#composer-effort-picker")

    # /chat/plain opens a new plain thread, and its GET alone makes none.
    threads = Ontic.Repo.aggregate(Threads.Thread, :count)
    assert conn |> get("/chat/plain") |> html_response(200)
    assert Ontic.Repo.aggregate(Threads.Thread, :count) == threads
    assert {:error, {_kind, %{to: "/chat/" <> id}}} = live(conn, "/chat/plain")
    assert %{project_id: nil} = Threads.get(id)

    {:ok, chief} = Threads.create_standalone(%{agent: "chief-of-staff"}, by: :owner)
    view = page(conn, "/chat/" <> chief.id)
    refute has_element?(view, "#composer-model-picker-menu p", "can't run this thread")
    render_click(view, "pick_model", %{"pick" => "claude:work:opus"})
    refute has_element?(view, "#composer-refusal")
    assert %{profile: "work"} = Threads.get(chief.id)
  end

  @tag spec: "ontic.web.threads.req.fast_tier"
  test "Fast shows only where the model offers a tier, and toggles the thread's tier", %{
    conn: conn
  } do
    codex_catalog!("work")
    codex_catalog!("personal")

    {:ok, thread} =
      Threads.create_standalone(
        %{harness: :codex, profile: "work", model: "gpt-6.2-sol"},
        by: :owner
      )

    view = page(conn, "/chat/" <> thread.id)

    assert has_element?(
             view,
             "#composer-switch #composer-fast[aria-pressed=false][aria-label=Fast]"
           )

    assert has_element?(view, "#composer #composer-fast[type=button]")
    assert has_element?(view, "#composer-fast .hero-bolt-micro")
    refute has_element?(view, "#composer-effort-picker .hero-bolt-micro")
    assert has_element?(view, "#composer-fast[title=Fast]")
    refute has_element?(view, "#composer-fast", "Fast")
    refute has_element?(view, "#composer-fast-cost")
    assert has_element?(view, "#composer-effort-picker-button svg[data-effort-glyph]")

    view |> element("#composer-fast") |> render_click()
    assert %{service_tier: "priority"} = Threads.get(thread.id)
    assert has_element?(view, "#composer-fast[aria-pressed=true]")

    # Personal's catalog offers no tier: no control, and the tier drops.
    render_click(view, "pick_model", %{"pick" => "codex:personal:gpt-6-luna"})
    assert %{profile: "personal", service_tier: nil} = Threads.get(thread.id)
    assert has_element?(view, "#composer[data-placeholder='Message Codex']")
    refute has_element?(view, "#composer-fast")
  end

  @tag spec: ["ontic.web.threads.req.fast_tier", "ontic.harness.claude.req.fast_mode"]
  test "Fast on Claude is off until the owner turns it on, for that thread alone", %{
    conn: conn,
    log: log
  } do
    claude_catalog!()

    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, profile: "work", model: "opus"}, by: :owner)

    view = page(conn, "/chat/" <> thread.id)
    cost = "Claude bills Fast as extra usage, not from your plan"
    assert has_element?(view, "#composer-fast[aria-pressed=false][title='#{cost}']")
    assert has_element?(view, "#composer-fast-cost.hidden", cost)
    first = say!(view, thread, "One.")
    assert %{service_tier: nil} = first
    refute fast?(log)

    view |> element("#composer-fast") |> render_click()
    assert %{service_tier: "fast"} = Threads.get(thread.id)
    assert has_element?(view, "#composer-fast[aria-pressed=true][title=Fast]")
    second = say!(view, thread, "Two.")
    assert second.id != first.id
    assert second.service_tier == "fast"
    assert fast?(log)
    # The conversation goes on.
    assert List.last(FakeHarness.starts(log))["resume"] == first.harness_session_id

    # What the fast thread starts runs at the default.
    for {kind, more} <- [
          helper: [],
          worker: [ticket_ref: "fast-1", worktree: Ontic.TestTmp.dir!("fast")]
        ] do
      started = length(FakeHarness.starts(log))

      {:ok, id} =
        Runtime.start_session(thread.agent_id, [kind: kind, parent_session_id: second.id] ++ more)

      assert %{service_tier: nil} = Repo.get!(Session, id)
      assert eventually(fn -> length(FakeHarness.starts(log)) > started end, 5_000)
      refute fast?(log)
    end

    {:ok, other} =
      Threads.create_standalone(%{harness: :claude, profile: "work", model: "opus"}, by: :owner)

    assert other.service_tier == nil

    view |> element("#composer-fast") |> render_click()
    assert %{service_tier: nil} = say!(view, thread, "Three.")
    refute fast?(log)
  end

  @tag spec: "ontic.web.threads.req.daybreak"
  test "Daybreak marks the models the login has it for, and its toggle is the thread's own", %{
    conn: conn
  } do
    codex_catalog!("work")
    codex_catalog!("personal")

    {:ok, thread} =
      Threads.create_standalone(
        %{harness: :codex, profile: "work", model: "gpt-6.2-sol"},
        by: :owner
      )

    view = page(conn, "/chat/" <> thread.id)
    row = &"#composer-model-picker-menu [data-value='codex:work:#{&1}']"
    assert has_element?(view, row.("gpt-6-sol") <> "[data-page=older] [data-daybreak-glyph]")
    assert has_element?(view, row.("gpt-6-luna"), "Daybreak")
    refute has_element?(view, row.("gpt-6.2-sol") <> " [data-daybreak-glyph]")
    refute has_element?(view, "#composer-daybreak")

    # A tap that comes late, for a model without it, saves nothing.
    render_click(view, "pick_daybreak", %{"daybreak" => "on"})
    assert %{access_program: nil} = Threads.get(thread.id)

    # The phone's sheet marks the same rows.
    render_click(view, "open_composer_picker", %{"picker" => "model"})
    sheet = "#composer-model-sheet [data-value='codex:work:gpt-6-sol'] [data-daybreak-glyph]"
    assert has_element?(view, sheet)

    render_click(view, "pick_model", %{"pick" => "codex:work:gpt-6-sol"})
    assert has_element?(view, "#composer-fast + #composer-daybreak[aria-pressed=false]")

    view |> element("#composer-daybreak") |> render_click()
    assert %{access_program: "daybreakBlue"} = Threads.get(thread.id)
    assert has_element?(view, "#composer-daybreak[aria-pressed=true]")

    # It stays for another model that has it, and goes with one that has none.
    render_click(view, "pick_model", %{"pick" => "codex:work:gpt-6-luna"})
    assert %{access_program: "daybreakBlue"} = Threads.get(thread.id)
    render_click(view, "pick_model", %{"pick" => "codex:work:gpt-6.2-sol"})
    assert %{access_program: nil} = Threads.get(thread.id)
    refute has_element?(view, "#composer-daybreak")

    # A login without Daybreak shows neither.
    render_click(view, "pick_model", %{"pick" => "codex:work:gpt-6-luna"})
    view |> element("#composer-daybreak") |> render_click()
    render_click(view, "pick_model", %{"pick" => "codex:personal:gpt-6-luna"})
    assert %{profile: "personal", access_program: nil} = Threads.get(thread.id)
    refute has_element?(view, "#composer-daybreak, [data-daybreak-glyph]")
  end

  @tag spec: ["ontic.web.threads.req.daybreak", "ontic.harness.codex.req.daybreak"]
  test "turning Daybreak on goes on in the same Codex thread, and what it starts runs without", %{
    conn: conn,
    log: log
  } do
    codex_catalog!("work")

    {:ok, thread} =
      Threads.create_standalone(
        %{harness: :codex, profile: "work", model: "gpt-6-sol"},
        by: :owner
      )

    view = page(conn, "/chat/" <> thread.id)
    first = say!(view, thread, "One.")
    assert %{access_program: nil} = first

    view |> element("#composer-daybreak") |> render_click()
    second = say!(view, thread, "Two.")
    assert second.id != first.id
    assert second.access_program == "daybreakBlue"
    assert List.last(FakeHarness.starts(log))["resume"] == first.harness_session_id
    assert has_element?(view, "#entries", "Daybreak")

    {:ok, id} =
      Runtime.start_session(thread.agent_id, kind: :helper, parent_session_id: second.id)

    assert %{access_program: nil} = Repo.get!(Session, id)
  end

  # Sends `text`, waits for the answer, and returns the session that gave it.
  defp say!(view, thread, text) do
    view
    |> element("#composer")
    |> render_hook("send", %{"text" => text, "message_id" => Ecto.UUID.generate()})

    newest = from s in Session, where: s.thread_id == ^thread.id, order_by: [desc: s.started_at]

    assert eventually(
             fn ->
               match?(%{status: :idle, last_seq: n} when n > 0, Repo.one(limit(newest, 1))) and
                 :sys.get_state(view.pid).socket.assigns.status not in [:running, :waiting]
             end,
             5_000
           )

    Repo.one!(limit(newest, 1))
  end

  # Whether the last session started with Claude's fast mode on.
  defp fast?(log) do
    argv = List.last(FakeHarness.starts(log))["argv"]

    ["--settings", settings | _] =
      Enum.drop_while(argv, &(&1 != "--settings")) ++ ["--settings", "{}"]

    Jason.decode!(settings)["fastMode"] == true
  end

  @tag spec: "ontic.web.threads.req.move_card"
  test "Move into project moves the thread from its card, and the card reads its receipt", %{
    conn: conn
  } do
    {:ok, thread} = Threads.create_standalone(%{}, by: :owner)
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Garden #{u}", slug: "garden-#{u}", domain: :personal})

    {:ok, item} = Move.propose(:owner, thread, project.slug, "This is garden planning.")

    view = page(conn, "/chat/" <> thread.id)
    # The open ask waits on the owner in the header too, as the rail counts it.
    assert has_element?(view, "#thread-state[data-presence=waiting]")
    render_click(view, "accept_move", %{"id" => item.id})
    assert %{project_id: project_id} = Threads.get(thread.id)
    assert project_id == project.id

    base = %{
      id: "proposal-" <> item.id,
      item_id: item.id,
      project: project,
      reason: "This is garden planning.",
      repo: nil,
      branch: "thread/abc123",
      settled_at: DateTime.utc_now(),
      error: nil,
      refusal: nil,
      notice: nil,
      current: %{harness: :claude, profile: "work", domain: :work},
      choices: []
    }

    pending =
      render_component(&ObjectComponents.move_card/1, entry: Map.put(base, :status, :pending))

    assert pending =~ "Move this thread into Garden"
    assert pending =~ "Your call"
    assert pending =~ "Attach to Garden"
    assert pending =~ "Garden #{u} has no repo, so this thread moves without a worktree."
    assert pending =~ ~s(data-pill="Move this thread into Garden)

    mismatch =
      render_component(&ObjectComponents.move_card/1,
        entry:
          Map.merge(base, %{
            status: :pending,
            repo: "ontic",
            refusal: "Claude work is disabled.",
            choices: [%{harness: :claude, profile: "personal", domain: :personal}]
          })
      )

    assert mismatch =~ ~s(aria-label="Move on Claude, personal")
    assert mismatch =~ ~s(data-harness="claude")
    assert mismatch =~ ~s(data-profile="personal")
    assert mismatch =~ ~s(data-profile="work")
    assert mismatch =~ "Pick a profile below to move it."
    assert mismatch =~ "thread/abc123"
    refute mismatch =~ "Move into Garden"

    moved =
      render_component(&ObjectComponents.move_card/1,
        entry: %{base | repo: "ontic"} |> Map.put(:status, :moved)
      )

    assert moved =~ "Moved into Garden"
    assert moved =~ "It runs in thread/abc123."
    refute moved =~ "Your call"

    stayed =
      render_component(&ObjectComponents.move_card/1, entry: Map.put(base, :status, :stayed))

    assert stayed =~ "You kept this thread here"

    replaced =
      render_component(&ObjectComponents.move_card/1, entry: Map.put(base, :status, :replaced))

    assert replaced =~ "A newer ask replaced this one"
    refute replaced =~ "Moved"

    closed =
      render_component(&ObjectComponents.move_card/1, entry: Map.put(base, :status, :closed))

    assert closed =~ "without a move"
    refute closed =~ "Moved"

    setting_up =
      render_component(&ObjectComponents.move_card/1,
        entry: %{base | repo: "ontic"} |> Map.put(:status, :setting_up)
      )

    assert setting_up =~ "Setting up the worktree"
    refute setting_up =~ "Moved into"

    # A move that failed for another reason keeps the card's own Move.
    failed =
      render_component(&ObjectComponents.move_card/1,
        entry: Map.merge(base, %{status: :pending, notice: "The move did not save. Try again."})
      )

    # Home's row for the ask opens the thread, where the card answers it.
    {:ok, open_item} =
      Move.propose(:owner, elem(Threads.create_standalone(%{}), 1), project.slug, "x")

    home =
      render_component(&ObjectComponents.home_object/1,
        row: %Ontic.Attention.Row{
          id: "pi-" <> open_item.id,
          group: :decide,
          kind: :note,
          source: :ontic,
          title: open_item.summary,
          data: %{item: open_item}
        },
        open: true,
        now: DateTime.utc_now()
      )

    assert home =~ "Open thread"
    assert home =~ ~s(href="/chat/#{open_item.refs["thread_id"]}")
    refute home =~ "Got it"

    assert failed =~ "The move did not save. Try again."
    assert failed =~ "Attach to Garden"
    refute failed =~ "Move on"
  end
end
