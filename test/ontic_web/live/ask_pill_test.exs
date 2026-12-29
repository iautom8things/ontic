defmodule OnticWeb.AskPillTest do
  # A question kept in sight goes along to every page, and its answer opens there.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FakeHarness, PrWatcher, ToolsHelpers}
  alias Ontic.PrWatcher.Watch
  alias OnticWeb.AskKept

  @moduletag spec: "ontic.web.shell.req.ask_kept"

  setup :register_and_log_in_owner

  setup do
    owner = self()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    ToolsHelpers.seed!()
    :ok
  end

  defp ask!(conn, text, state \\ :failure, checks \\ {0, 0, 1}) do
    now = DateTime.utc_now()

    watch =
      Ontic.Repo.insert!(%Watch{
        repo_slug: "northwind/cedar",
        pr_number: 41,
        domain: :work,
        target_kind: :agent,
        target_ref: Agents.get("triage-pm").id,
        status: :active,
        checks_state: state,
        head_sha: "abc123def4567890abc123def4567890abc123de",
        wake_on: Watch.default_wake_on(),
        details: details(checks),
        last_checked_at: now,
        last_succeeded_at: now,
        state_changed_at: now,
        expires_at: DateTime.add(now, 86_400)
      })

    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)
    view |> element("[id='pr-ask-#{watch.id}']") |> render_click()
    view |> element("#shell-ask-form") |> render_submit(%{"text" => text})
    assert eventually(fn -> has_element?(view, "#shell-ask-answer[data-state=done]") end)
    view
  end

  defp details({passed, running, failed}),
    do: %{
      "title" => "Round the totals once",
      "required_passed" => passed,
      "required_pending" => running,
      "required_failed" => failed
    }

  # As the poller stores and announces a change.
  defp poll!(state, checks) do
    watch = Ontic.Repo.one!(Watch)

    watch
    |> Ecto.Changeset.change(checks_state: state, details: details(checks))
    |> Ontic.Repo.update!()

    PrWatcher.broadcast(PrWatcher.target(watch))
  end

  defp says(view, words),
    do: assert(eventually(fn -> has_element?(view, "#ask-kept-pill", words) end))

  defp eventually(check), do: Ontic.RuntimeCase.eventually(check)

  defp kept!(view) do
    view |> element("#shell-ask-keep") |> render_click()
    assert_push_event(view, "ask:kept", entry)
    # As it comes back from the browser.
    entry |> Map.put("url", "/prs?project=cedar") |> Jason.encode!() |> Jason.decode!()
  end

  defp elsewhere(conn, entries) do
    {:ok, view, _html} = conn |> put_connect_params(%{"kept" => entries}) |> live(~p"/workers")
    view
  end

  defp press(view, id),
    do: view |> element("#shell-ask-pill") |> render_hook("open", %{"id" => id})

  test "Keep in sight closes the window, and the pill opens the answer on another page", %{
    conn: conn
  } do
    view = ask!(conn, "What failed?\n!reply Only [the tide test](#a7).")
    entry = kept!(view)

    refute has_element?(view, "#shell-ask-sheet")
    assert has_element?(view, "#ask-kept-pill", "Answered")

    view = elsewhere(conn, [entry])
    assert has_element?(view, "#ask-kept-pill", "Answered")

    press(view, entry["id"])
    assert has_element?(view, "#shell-ask-said", "What failed?")
    # The part is on the page it is about, so nothing is drawn here.
    assert has_element?(
             view,
             "#shell-ask-answer-text a[href='/prs?project=cedar']",
             "the tide test"
           )

    refute has_element?(view, "[data-ink-answer]")

    # It was seen, so it goes.
    assert_push_event(view, "ask:dropped", _id)
    view |> element("#shell-ask-close") |> render_click()
    refute has_element?(view, "#ask-kept-pill")
  end

  test "the pill follows the checks to their end, and both stay until they were seen", %{
    conn: conn
  } do
    view = ask!(conn, "How is this going?\n!reply The tide test runs.", :pending, {3, 2, 0})
    entry = kept!(view)
    # The answer was read already, so the checks are what is left.
    says(view, "3/5 checks")
    refute has_element?(view, "#shell-ask-pill [role=status] span")

    view = elsewhere(conn, [entry])
    assert has_element?(view, "#ask-kept-pill", "3/5 checks")
    poll!(:pending, {4, 1, 0})
    says(view, "4/5 checks")
    refute has_element?(view, "#shell-ask-pill [role=status] span")

    # Opened while they run, it stays.
    press(view, entry["id"])
    assert has_element?(view, "#shell-ask-checks", "4 of 5 checks passed, 1 still running.")
    view |> element("#shell-ask-close") |> render_click()
    assert has_element?(view, "#ask-kept-pill", "4/5 checks")

    poll!(:success, {5, 0, 0})
    says(view, "Passed 5/5")
    assert has_element?(view, "#shell-ask-pill [role=status]", "Passed 5/5: pull request")

    press(view, entry["id"])
    assert has_element?(view, "#shell-ask-checks", "5 of 5 checks passed.")

    # Kept once more it stands there until the next time it is opened.
    view |> element("#shell-ask-keep") |> render_click()
    assert has_element?(view, "#ask-kept-pill", "Passed 5/5")
    press(view, entry["id"])
    view |> element("#shell-ask-close") |> render_click()
    refute has_element?(view, "#ask-kept-pill")
  end

  test "checks that are not counted yet are followed too", %{conn: conn} do
    view = ask!(conn, "How is this going?\n!reply They start now.", :pending, {0, 0, 0})
    kept!(view)
    says(view, "No checks yet")
  end

  test "an answer nobody read goes before a count", %{conn: conn} do
    view = ask!(conn, "How is this going?\n!reply The tide test runs.", :pending, {3, 2, 0})
    entry = view |> kept!() |> Map.put("seen", false)

    view = elsewhere(conn, [entry])
    assert has_element?(view, "#ask-kept-pill", "Answered")

    press(view, entry["id"])
    view |> element("#shell-ask-close") |> render_click()
    assert has_element?(view, "#ask-kept-pill", "3/5 checks")
  end

  test "a question that no thread took before a restart says so once", %{conn: conn} do
    lost = %{
      "id" => Ecto.UUID.generate(),
      "about" => "the night plan",
      "said" => "Who owns this?",
      "at" => 0,
      "to" => %{},
      "state" => "working"
    }

    view = elsewhere(conn, [lost])
    assert eventually(fn -> has_element?(view, "#ask-kept-pill", "In its thread") end)

    # No read runs, and none is due.
    [{pid, _}] = Registry.lookup(AskKept.Registry, lost["id"])
    assert %{task: nil, reads: 0, waits?: false} = :sys.get_state(pid)
  end

  test "several stand behind one pill, and each can be removed", %{conn: conn} do
    entry = conn |> ask!("What failed?\n!reply The tide test.") |> kept!()

    gone = %{
      entry
      | "id" => Ecto.UUID.generate(),
        "to" => %{"slug" => "nobody-here"},
        "about" => "the night plan",
        "state" => "working"
    }

    view = elsewhere(conn, [entry, gone, %{"id" => 7}])
    assert eventually(fn -> has_element?(view, "#ask-kept-pill", "Thread is gone") end)
    assert has_element?(view, "#ask-kept-pill", "+1")

    view |> element("#shell-ask-pill") |> render_hook("open", %{})
    assert has_element?(view, "#ask-kept-#{entry["id"]}", "Answered")
    view |> element("#ask-kept-drop-#{gone["id"]}") |> render_click()

    refute has_element?(view, "#ask-kept-pill", "+1")
    assert has_element?(view, "#ask-kept-pill", "Answered")
  end
end
