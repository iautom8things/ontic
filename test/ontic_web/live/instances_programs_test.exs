defmodule OnticWeb.InstancesProgramsTest do
  # The switch of each program on Settings, Profiles and models.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: ["ontic.platform.enabled_harnesses", "ontic.web.shell.req.instances_profiles"]

  import Phoenix.LiveViewTest

  alias Ontic.{HostCatalog, Instances}

  setup :register_and_log_in_owner

  defp host!(listed, installed, profiles) do
    all = [:claude, :codex, :antigravity, :grok]
    Ontic.TestEnv.put(Instances.Config, enabled_harnesses: listed)

    HostCatalog.put_for_test(%{
      installed: Map.new(all, &{&1, &1 in installed}),
      profiles: Map.merge(Map.new(all, &{&1, []}), profiles)
    })
  end

  test "one tap turns a program off and on, and one that is missing says how to install it",
       %{conn: conn} do
    host!([:claude, :codex], [:claude, :codex], %{claude: ["work"], codex: ["work"]})
    {:ok, view, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)

    assert has_element?(view, "#program-codex [aria-checked=true]", "On")
    assert has_element?(view, "#program-grok-missing", "Not installed on this machine")
    assert has_element?(view, "#program-grok-install code", "x.ai/cli/install.sh")
    refute has_element?(view, "#profiles-grok-empty")

    view |> element("#program-codex-off") |> render_click()
    assert has_element?(view, "#program-codex [aria-checked=true]", "Off")
    assert has_element?(view, "#program-codex-off-note", "What runs now goes on")
    refute has_element?(view, "#profiles-codex [data-profile-row]")
    assert Instances.enabled_harnesses() == [:claude]

    view |> element("#program-codex-on") |> render_click()
    assert has_element?(view, "#profiles-codex [data-profile-row]")

    # Installed while the page is open.
    host!([:claude, :codex], [:claude, :codex, :grok], %{claude: ["work"], grok: ["personal"]})
    assert render(view) =~ "profiles-grok"
    refute has_element?(view, "#program-grok-missing")
  end

  test "a program that was just found asks for its mark on a machine with both domains",
       %{conn: conn} do
    name = "new#{System.unique_integer([:positive])}"
    host!([:claude], [:claude, :codex], %{claude: ["work"], codex: [name]})
    {:ok, view, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)

    assert has_element?(view, "#unmarked-logins-found", "Codex is new here")
    # Nobody chose Work or Personal yet, so its row lights neither.
    refute has_element?(view, "#profiles-codex [data-profile-row] [aria-checked=true]")

    # Nothing told Ontic about its login. A tap on On, which is lit already, is the owner's word.
    assert has_element?(view, "#program-codex-unknown", "Ontic cannot check this login.")
    view |> element("#program-codex-on") |> render_click()
    refute has_element?(view, "#program-codex-unknown")
    refute Instances.Harnesses.found?(:codex)
    host!([:claude], [:claude, :grok], %{claude: ["work"], grok: [name]})
    assert has_element?(view, "#unmarked-logins-found", "Grok is new here")
    view |> element("#unmarked-logins button", "Personal") |> render_click()
    refute has_element?(view, "#unmarked-logins")
  end
end
