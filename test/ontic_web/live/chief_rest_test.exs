defmodule OnticWeb.ChiefRestTest do
  # One chief of staff for all machines, on the pages (ontic.agents.chief_rest).
  # async: false -- the one chief of staff rests, and the linked machine is in the shared store
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Repo, Schedules, ToolsHelpers}
  alias Ontic.Fleet.Store

  setup :register_and_log_in_owner

  setup do
    # Or Home waits for this machine in every test after this one.
    on_exit(fn -> Store.replace([]) end)
    %{s: ToolsHelpers.seed!()}
  end

  defp linked!(chief?, status \\ :online) do
    Store.put(%{
      name: "annex",
      ssh_target: nil,
      remote_port: 4848,
      ssh_key_path: nil,
      allowed_domains: [:work, :personal],
      enabled: true,
      status: status,
      last_seen_at: nil,
      snapshot: %{"capabilities" => %{"chief_here" => chief?}}
    })
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  @tag spec: "ontic.agents.chief_rest"
  test "one tap uses the other one, and one brings this one back", %{conn: conn, s: s} do
    refute has_element?(page(conn, "/agents/chief-of-staff"), "[id^=use-chief-]")
    linked!(true, :offline)

    {:ok, routine} =
      Schedules.create(%{
        "name" => "Morning brief",
        "prompt" => "Say what changed.",
        "agent_id" => s.chief.id,
        "cron" => "30 8 * * 1-5"
      })

    refute has_element?(page(conn, "/agents/triage-pm"), "[id^=use-chief-]")
    view = page(conn, "/agents/chief-of-staff")
    view |> element("#use-chief-annex", "Use the one on annex") |> render_click()
    assert has_element?(view, "#chief-rest-routines", "Morning brief")
    assert has_element?(view, "#chief-rest-offline")
    refute has_element?(view, "#chief-rest-watches")

    view |> element("#chief-rest-cancel") |> render_click()
    refute has_element?(view, "#chief-rest-sheet")
    assert Repo.reload!(routine).enabled

    view |> element("#use-chief-annex") |> render_click()
    view |> element("#chief-rest-confirm") |> render_click()
    refute has_element?(view, "#chief-rest-sheet")
    refute has_element?(view, "#use-chief-annex")
    assert has_element?(view, "#chief-rests", "You use the one on annex")
    assert has_element?(view, "#chief-paused-#{routine.id} [data-copy='Say what changed.']")
    refute has_element?(view, "#chief-rests-alone")

    home = page(conn, "/")
    assert has_element?(home, "#home-ask-operator[href='#{Ontic.Operator.path()}']")
    refute has_element?(home, "#home-ask-chief")
    refute has_element?(home, "#home-archived")
    refute has_element?(home, "#thread-row-chief-of-staff")

    chat = page(conn, "/chat/chief-of-staff")
    assert has_element?(chat, "#chief-resting-line", "annex")
    refute has_element?(chat, "#composer")
    assert Agents.get("chief-of-staff").archived_at

    linked!(false)
    view = page(conn, "/agents/chief-of-staff")
    assert has_element?(view, "#chief-rests-alone")
    view |> element("#bring-back") |> render_click()
    refute has_element?(view, "#chief-rests")
    assert Repo.reload!(routine).enabled
    assert has_element?(page(conn, "/"), "#home-ask-chief")
  end
end
