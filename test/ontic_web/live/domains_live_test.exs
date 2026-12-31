defmodule OnticWeb.DomainsLiveTest do
  # Settings -> Domains (ontic.web.shell.req.domains_page), the focus strip
  # at the rail's head and its chords (ontic.web.shell.req.domain_switch),
  # and the night look pickers (ontic.look.req.presets).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Projects, Spaces}
  alias OnticWeb.DomainFocus

  setup :register_and_log_in_owner

  setup do
    on_exit(fn -> Spaces.forget_for_test() end)
    :ok
  end

  defp project!(name, domain) do
    {:ok, project} =
      Projects.create(:owner, %{
        name: "#{name} #{System.unique_integer([:positive])}",
        domain: domain
      })

    project
  end

  @tag spec: "ontic.web.shell.req.domains_page"
  test "spaces can be created with a tint, move projects on delete, and restore on Undo",
       ctx do
    garden = project!("Garden", :personal)
    {:ok, view, _html} = live(ctx.conn, ~p"/domains")

    assert has_element?(view, "#wall-work", "Starts on a work profile when this machine has one.")

    assert has_element?(
             view,
             "#wall-personal",
             "Starts on a personal profile when this machine has one."
           )

    assert has_element?(view, "#rail-settings[aria-current=page]")

    view |> element("#wall-personal-new-space") |> render_click()
    view |> form("#space-form", space: %{label: "Home lab"}) |> render_change()
    assert has_element?(view, "#space-preview", "HL")

    view |> element("#space-sheet-tint-space-3") |> render_click()
    view |> form("#space-form", space: %{label: "Home lab"}) |> render_submit()

    refute has_element?(view, "#space-sheet")
    assert has_element?(view, "#wall-personal #space-home-lab", "Home lab")
    assert [%{id: space_id, tint: "space-3", mark: "HL", domain: :personal}] = Spaces.list()

    render(view)
    assert has_element?(view, "#rail-head #domain-switch-space-home-lab", "HL")
    view |> element("#wall-work-new-space") |> render_click()
    refute has_element?(view, "#space-sheet-tint-space-3[disabled]")

    view |> element("#wall-project-#{garden.slug}-home-lab") |> render_click()
    assert has_element?(view, "#space-home-lab", "1 project")

    view |> element("#space-home-lab-delete") |> render_click()
    assert has_element?(view, "#space-home-lab-refusal", "Home lab holds 1 project.")
    view |> element("#space-home-lab-move-delete") |> render_click()
    refute has_element?(view, "#space-home-lab")
    assert Spaces.list() == []

    render_click(view, "restore_space", %{"id" => space_id, "projects" => garden.id})
    assert has_element?(view, "#space-home-lab", "1 project")
  end

  @tag spec: "ontic.web.shell.req.domain_switch"
  test "the strip picks a focus, chords step through it, and waiting tiles wear the diamond",
       ctx do
    {:ok, _space} = Spaces.create(:work, "Client")
    {:ok, view, _html} = live(ctx.conn, ~p"/threads")

    assert has_element?(view, "#rail-head #domain-switch[role=radiogroup][aria-label=Focus]")
    assert has_element?(view, "#domain-switch-all[aria-checked=true][tabindex='0']")

    view |> element("#domain-switch-space-client") |> render_click()
    render(view)
    assert DomainFocus.get() == {:space, "client"}
    assert has_element?(view, "#domain-switch-space-client[aria-checked=true].bg-focus")
    assert has_element?(view, "#domain-switch-caption", "Client")

    keys = "#shell-keys button[phx-click=cycle_domain_focus]"
    view |> element(keys <> "[data-go=focus_next]") |> render_click()
    assert DomainFocus.get() == :personal
    view |> element(keys <> "[data-go=focus_2]") |> render_click()
    assert DomainFocus.get() == :work
    view |> element(keys <> "[data-go=focus_prev]") |> render_click()
    assert DomainFocus.get() == :all

    html =
      render_component(&OnticWeb.Components.Controls.tile_switch/1,
        id: "probe",
        label: "Focus",
        value: "all",
        caption: "All domains",
        options: [
          %{value: "all", label: "All", icon: "hero-squares-2x2-micro", group: :all, waiting: 1},
          %{
            value: "work",
            label: "Work",
            aria_label: "Work, 3 waiting on you",
            icon: "hero-briefcase-micro",
            tint: "text-domain-work",
            group: :work,
            waiting: 3,
            diamond: true
          }
        ]
      )

    doc = LazyHTML.from_fragment(html)

    tile =
      LazyHTML.query(doc, "#probe-work[aria-label='Work, 3 waiting on you'][data-waiting='3']")

    assert LazyHTML.query(tile, "span.bg-turn-ink.rotate-45.ring-shelf") |> Enum.count() == 1
    assert LazyHTML.query(doc, "#probe-all .bg-turn-ink") |> Enum.empty?()
  end

  @tag spec: "ontic.look.req.presets"
  test "the night look applies from the Settings popover and the Look page, with Undo", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/threads")
    view |> element("#rail-settings") |> render_click()
    assert has_element?(view, "#night-look[role=radiogroup] [role=radio]", "")
    assert has_element?(view, "#night-look-ontic[aria-checked=true]")
    assert has_element?(view, "#night-look-name", "Ontic")

    view |> element("#night-look-tokyo_night") |> render_click()
    assert has_element?(view, "#toasts", "You changed the night look to Tokyo Night")
    assert has_element?(view, "#toasts [phx-click=look-undo]")
    assert Ontic.Look.Presets.active(Ontic.Look.tokens()) == "tokyo_night"

    # The popover's row draws every preset in its own colors, the custom
    # look with no tile lit.
    swatches =
      render_component(&OnticWeb.Components.LookComponents.night_swatches/1,
        id: "probe",
        active: nil
      )

    assert swatches =~ "Custom"
    assert length(Regex.scan(~r/role="radio"/, swatches)) == 7
    refute swatches =~ ~s(aria-checked="true")

    # The Look page reads the preset the look holds, and each card picks.
    {:ok, look, _html} = live(ctx.conn, ~p"/look")
    assert has_element?(look, "#night-cards-tokyo_night[aria-checked=true]")
    assert has_element?(look, "#look-night", "Day colors stay the same.")

    assert has_element?(
             look,
             "#night-cards-catppuccin[phx-click=look-preset][phx-value-preset=catppuccin]"
           )
  end
end
