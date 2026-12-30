defmodule OnticWeb.Components.ControlsTest do
  # The shared controls as they render: the switch's three states, the
  # button's intents and states, the field's states, the icon button, the
  # segmented choice, the current bar, the loading mark and the meter.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias OnticWeb.Components.Controls
  alias OnticWeb.CoreComponents

  @app_css Path.expand("../../../assets/css/app.css", __DIR__)

  defp switch(attrs) do
    (&Controls.switch/1)
    |> render_component(Map.merge(%{id: "s", label: "Ontology"}, attrs))
    |> LazyHTML.from_fragment()
  end

  defp has?(html, selector), do: LazyHTML.query(html, selector) |> Enum.any?()

  defp has?(html, selector, text),
    do: html |> LazyHTML.query(selector) |> Enum.any?(&(LazyHTML.text(&1) =~ text))

  defp classes(html, selector) do
    html
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("class")
    |> Enum.flat_map(&String.split/1)
  end

  defp doc(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()

  defp button(attrs) do
    assigns = %{attrs: attrs}
    doc(~H"<CoreComponents.button {@attrs}>Go</CoreComponents.button>")
  end

  defp icon_button(attrs) do
    assigns = %{attrs: attrs}
    doc(~H"<Controls.icon_button {@attrs} />")
  end

  @tag spec: "ontic.web.shell.req.switch_states"
  test "on carries a check, off carries none, and disabled locks and disables the button" do
    on = switch(%{on: true})
    assert has?(on, "button#s[role=switch][aria-checked=true][aria-label=Ontology]")
    assert has?(on, "button.h-\\(--o-hit\\) span.bg-switch-on .hero-check-micro")
    refute has?(on, "button[disabled]")

    off = switch(%{on: false})
    assert has?(off, "button[aria-checked=false] span.border-switch-edge")
    refute has?(off, ".hero-check-micro")

    locked = switch(%{on: true, disabled: true, "phx-click": "toggle_builtin"})
    assert has?(locked, "button[aria-checked=true][disabled][phx-click=toggle_builtin]")
    assert has?(locked, ".hero-lock-closed-micro")
    refute has?(locked, ".hero-check-micro")
  end

  @tag spec: "ontic.web.shell.req.core_controls"
  test "every button holds the phone hit floor unless dense, and only hovers when it can act" do
    for intent <- [:irreversible, :primary, :secondary, :reversible, :tertiary, :recovery],
        size <- ~w(xs sm md lg) do
      classes = button(%{intent: intent, size: size}) |> classes("button")

      assert "max-desk:min-h-(--o-hit)" in classes, "#{intent} #{size}"
      assert "disabled:opacity-50" in classes

      for class <- classes, String.contains?(class, "hover:") do
        assert class =~ ~r/(^|:)not-disabled:hover:/, "#{intent} hovers while disabled: #{class}"
      end
    end

    refute "max-desk:min-h-(--o-hit)" in classes(button(%{dense: true}), "button")
  end

  @tag spec: ["ontic.web.shell.req.current_state", "ontic.web.shell.req.core_controls"]
  test "a segmented choice lights one option in ink on a well track, as a radiogroup" do
    assigns = %{
      options: [
        %{value: :day, label: "Day", icon: "hero-sun-micro"},
        %{value: :night, label: "Night"},
        %{value: :auto, label: "Auto", disabled: true, reason: "Auto needs the system theme."}
      ]
    }

    html =
      doc(~H"""
      <Controls.segmented
        id="seg"
        label="Theme"
        value={:night}
        name="theme"
        on_pick="pick"
        phx-target="#x"
        options={@options}
      />
      """)

    assert has?(html, "#seg[role=radiogroup][aria-label=Theme].bg-well")

    assert has?(
             html,
             "button#seg-night[role=radio][aria-checked=true][data-state=lit][phx-click=pick][phx-value-theme=night][phx-target='#x'].bg-ink.text-canvas"
           )

    assert has?(html, "button#seg-day[aria-checked=false][data-state=unlit] .hero-sun-micro")
    refute has?(html, "button#seg-day.bg-ink")
    # Hover tints only an unlit, enabled option, so it never looks lit.
    assert "enabled:not-aria-checked:hover:bg-hover" in classes(html, "#seg-day")
    refute Enum.any?(classes(html, "#seg-night"), &(&1 =~ "hover:"))

    assert has?(
             html,
             "button#seg-auto[disabled][data-state=disabled][aria-describedby=seg-auto-reason]"
           )

    assert has?(html, "p#seg-auto-reason", "Auto needs the system theme.")
  end

  @tag spec: "ontic.web.threads.req.honest_connection"
  test "every shared control carries the mark app.css's offline rule reads, which dims one that sends an event" do
    assigns = %{}

    assert has?(
             icon_button(%{icon: "hero-stop-mini", label: "Stop", "phx-click": "stop"}),
             "button[data-control][phx-click=stop]"
           )

    assert has?(switch(%{on: false}), "button[role=switch][data-control]")
    assert has?(button(%{"phx-click": "deny"}), "button[data-intent][phx-click=deny]")

    seg =
      doc(~H"""
      <Controls.segmented id="seg" label="Grade" options={[%{value: :ok, label: "OK"}]} on_pick="grade" />
      """)

    assert has?(seg, "button#seg-ok[role=radio][data-control][phx-click=grade]")

    menu =
      doc(~H"""
      <OnticWeb.Components.Surfaces.menu id="m" label="Harness">
        <:trigger label="Harness">Claude</:trigger>
        <:item id="m-codex" on_pick={Phoenix.LiveView.JS.push("pick_harness")} checked={false}>
          Codex
        </:item>
      </OnticWeb.Components.Surfaces.menu>
      """)

    assert has?(menu, "button#m-codex[role=menuitemradio][data-control]")

    assert menu |> LazyHTML.query("#m-codex") |> LazyHTML.attribute("phx-click") |> hd() =~
             ~s(["push")

    # The rule: a plain phx-click, or a JS command that pushes, on either mark.
    css = @app_css |> File.read!() |> String.replace(~r{/\*.*?\*/}s, "")

    rule =
      ~S|:root[data-offline] #main :is([data-intent], [data-control])[phx-click]:is(:not([phx-click^="["]), [phx-click*='["push"'])|

    assert css =~ rule <> " {\n  pointer-events: none;\n  opacity: 0.4;\n}"
  end

  @tag spec: "ontic.web.shell.req.empty_states"
  test "an empty list draws its icon, its sentence and an optional action, with no box" do
    assigns = %{}

    html =
      doc(~H"""
      <Controls.empty_state id="workers-empty" icon="hero-wrench">
        No workers yet. You can start one.
        <:action>
          <CoreComponents.button id="start" size="sm">Start a worker</CoreComponents.button>
        </:action>
      </Controls.empty_state>
      <Controls.empty_state id="agents-empty" icon="hero-user-group">
        No agents yet.
      </Controls.empty_state>
      """)

    assert has?(html, "#workers-empty[data-empty] .hero-wrench")
    assert has?(html, "#workers-empty-text", "No workers yet. You can start one.")
    assert has?(html, "#workers-empty #start", "Start a worker")
    assert has?(html, "#agents-empty-text", "No agents yet.")
    refute has?(html, "#agents-empty button")

    for id <- ["#workers-empty", "#agents-empty"] do
      box = classes(html, id)
      refute Enum.any?(box, &String.starts_with?(&1, "border")), "#{id} draws no box"
      refute Enum.any?(box, &String.starts_with?(&1, "rounded")), "#{id} draws no box"
    end
  end

  @tag spec: [
         "ontic.web.threads.req.composer_quota",
         "ontic.web.shell.req.usage_page",
         "ontic.web.threads.req.composer_switch"
       ]
  test "a quota meter reads as a gauge: a w-16 bar with its pace tick, the share, the window and the reset" do
    assigns = %{
      near: %{
        window: "7d",
        state: :ok,
        used: 81.4,
        elapsed: 55,
        ends_at: ~U[2031-01-07 21:00:00Z]
      },
      sliver: %{window: "5h", state: :ok, used: 99.6, elapsed: 78, ends_at: nil},
      out: %{window: "5h", state: :blocked, used: nil, elapsed: nil, ends_at: nil},
      timed: %{window: "7d", state: :blocked, used: 100, elapsed: 59, ends_at: nil}
    }

    near = doc(~H|<Controls.quota_meter id="q" window={@near} />|)

    assert has?(
             near,
             "#q[data-quota-meter][data-level=near] .w-16 #q-bar[role=meter][aria-valuenow='81']"
           )

    assert has?(near, "#q-bar[data-tone=ink] [data-mark][style='left: 55.0%']")
    assert has?(near, "#q > span", "81%")
    assert has?(near, "#q > span", "7d")
    assert has?(near, "#q [data-reset]", Ontic.Stamp.stamp(~U[2031-01-07 21:00:00Z]))
    refute LazyHTML.text(near) =~ "limit"

    sliver = doc(~H|<Controls.quota_meter id="s" window={@sliver} />|)
    assert has?(sliver, "#s[data-level=near] #s-bar[data-tone=ink][aria-valuenow='99']")
    assert has?(sliver, "#s > span", "99%")

    out = doc(~H|<Controls.quota_meter id="o" window={@out} reset={false} variant={:inline} />|)
    assert has?(out, "#o[data-level=used_up] .w-8 #o-bar[data-tone=stuck]")
    assert "text-stuck-ink" in classes(out, "#o > span:nth-child(2)")
    assert has?(out, "#o > span:nth-child(2)", "100%")
    # A bar never stands alone: the words show at every width.
    refute "max-desk:hidden" in classes(out, "#o > span:nth-child(2)")
    refute "max-desk:hidden" in classes(out, "#o > span:nth-child(3)")
    refute has?(out, "[data-reset]")
    refute has?(out, "[data-mark]")

    timed = doc(~H|<Controls.quota_meter id="t" window={@timed} />|)
    assert has?(timed, "#t-bar[data-tone=stuck] [data-mark][style='left: 59.0%']")
    assert has?(doc(~H|<Controls.effort_glyph level="high" />|), "svg[data-plates='3']")
  end

  @tag spec: "ontic.web.shell.req.field_states"
  test "a field draws edge and keeps the focus ring; errors, dirty, readonly and a given width show" do
    assigns = %{}

    html =
      doc(~H"""
      <CoreComponents.input name="a" value="" label="A" errors={["is wrong"]} />
      <CoreComponents.input name="b" value="" type="textarea" dirty bare />
      <CoreComponents.input name="c" value="x" readonly bare class="w-32" />
      <CoreComponents.input name="d" value="1" type="select" options={["1", "2"]} bare />
      <CoreComponents.input name="e" value="" type="textarea" rows="5" bare />
      """)

    refute LazyHTML.to_html(html) =~ "focus:outline-none"
    assert "border-stuck" in classes(html, "input[name=a]")
    assert LazyHTML.text(html) =~ "is wrong"
    assert has?(html, "textarea[name=b][data-dirty].border-edge.border-l-turn-ink")
    assert has?(html, "input[name=c][readonly].w-32.read-only\\:bg-well")
    refute "w-full" in classes(html, "input[name=c]")
    assert has?(html, "select[name=d].border-edge.w-full")
    refute has?(html, "select[name=d][data-dirty]")

    # A textarea grows with its text from its rows, with no grip to drag.
    assert has?(html, "textarea.autosize[name=b][style='--rows: 2']")
    assert has?(html, "textarea.autosize[name=e][rows='5'][style='--rows: 5']")
    [_, autosize] = Regex.run(~r/@utility autosize \{(.*?)\n\}/s, File.read!(@app_css))
    assert autosize =~ "resize: none"
    assert autosize =~ "field-sizing: content"
  end

  @tag spec: "ontic.web.shell.req.time_field"
  test "a time field holds HH:MM in a text field over a list of half hours, with no native time input" do
    assigns = %{}
    # On 12 hours what shows has no name, and the form sends the hidden one.
    twelve = doc(~H|<Controls.time_field id="from" name="from" label="From" value="22:00" />|)
    assert has?(twelve, "input#from[name=from-display][value='10:00 PM']")
    assert has?(twelve, "input[type=hidden][name=from][value='22:00']")

    Ontic.Stamp.configure(%{"clock" => "24"})

    html =
      doc(~H"""
      <Controls.time_field id="from" name="from" label="From" value="22:00" up />
      """)

    assert has?(html, "#from-field[phx-hook$=TimeField] label[for=from]", "From")
    assert has?(html, "input#from[type=text][name=from][value='22:00'][placeholder='HH:MM']")

    assert has?(
             html,
             "#from-slots[data-kind=combobox][data-trigger='#from'][data-anchor='#from-field'][data-up]"
           )

    [options] =
      html |> LazyHTML.query("#from-slots-pop[data-browse]") |> LazyHTML.attribute("data-options")

    values = options |> Jason.decode!() |> Enum.map(& &1["value"])
    assert length(values) == 48
    assert Enum.take(values, 3) == ["00:00", "00:30", "01:00"]
    assert List.last(values) == "23:30"
  end

  @tag spec: "ontic.web.shell.req.choice_list"
  test "a choice list joins its rows in one box, with their own answer as the last row" do
    assigns = %{}

    html =
      doc(~H"""
      <Controls.choice_list id="q">
        <Controls.radio_card id="q-a" name="pick" value="a" label="A" in_list />
        <Controls.radio_card id="q-b" name="pick" value="b" label="B" in_list />
        <:other id="q-other" name="other" label="Your own answer" />
      </Controls.choice_list>
      """)

    box = classes(html, "#q")
    assert "border-edge" in box and "divide-line" in box
    refute "border" in classes(html, "#q-a")
    refute "hover:bg-hover" in classes(html, "#q-a")
    assert has?(html, "#q > :last-child input#q-other[name=other][data-other]")
    assert has?(html, "#q-other[placeholder='Something else'][aria-label='Your own answer']")
    refute "border" in classes(html, "#q-other-row")
  end

  @tag spec: "ontic.web.shell.req.picker"
  test "a picker reads its choice, sends it as a form field would, and shows dirty and errors" do
    assigns = %{options: [{"Unit", "unit"}, {"Program", "program"}]}

    html =
      doc(~H"""
      <Controls.picker id="kind" name="p[kind]" label="Kind" options={@options} value="program" />
      <Controls.picker
        id="lead"
        name="p[lead]"
        label="Lead"
        options={@options}
        value="gone"
        prompt="No lead"
        errors={["is wrong"]}
        saved="unit"
        dirty
      />
      """)

    assert has?(html, "#kind-button[aria-label='Kind: Program'] [data-current]", "Program")
    assert has?(html, "input[type=radio][name='p[kind]'][value=program][checked]")
    refute has?(html, "input[name='p[kind]'][value=unit][checked]")
    assert has?(html, "#kind-menu [role=menuitemradio][aria-checked=true][data-value=program]")

    # On the phone the trigger opens a fit sheet of 44 px buttons in the
    # menu's place, focused on the current one, which it scrolls to; a pick
    # checks the radio and closes it.
    assert has?(html, "#kind[data-phone-target=kind-sheet][data-phone-open*='kind-sheet']")
    assert has?(html, "section#kind-sheet[data-state=closed][data-trigger='#kind-button']")
    assert has?(html, "#kind-sheet[data-focus='[aria-current=true]'] [data-choices][role=group]")
    assert "max-desk:max-h-fit-sheet" in classes(html, "#kind-sheet")
    assert has?(html, "#kind-sheet-title", "Kind")
    assert has?(html, "#kind-sheet-1[aria-current=true][data-value=program] .hero-check")
    refute has?(html, "#kind-sheet [role^=menuitem]")
    refute has?(html, "#kind-sheet-0[aria-current]")
    refute has?(html, "#kind-sheet-0 .hero-check")
    assert "menu-item" in classes(html, "#kind-sheet-0")
    [pick] = html |> LazyHTML.query("#kind-sheet-0") |> LazyHTML.attribute("phx-click")
    assert pick =~ "#kind-option-0" and pick =~ "kind-sheet"

    # With a value no option holds, the first one is current, as in a select.
    assert has?(html, "#lead-button [data-current]", "No lead")
    assert has?(html, "#lead-button.border-stuck.border-l-turn-ink")
    assert has?(html, "[data-saved=unit] input[name='p[lead]'][value=''][checked]")
    assert LazyHTML.text(html) =~ "is wrong"
  end

  describe "filter_bar/1" do
    defp bar(params) do
      assigns = %{form: Phoenix.Component.to_form(params, as: :f), source: true}

      doc(~H"""
      <Controls.filter_bar
        id="b"
        form={@form}
        source={@source}
        search="Search tickets"
        clear="clear"
        phx-change="filter"
      >
        <:filter
          field={:status}
          label="Status"
          options={[{"Active", ""}, {"Closed", "closed"}]}
          show_default
        />
        <:filter field={:priority} label="Priority" options={[{"Any priority", ""}, {"P1", "1"}]} />
        <:filter field={:sort} label="Sort by" options={[{"Priority", ""}, {"Title", "title"}]} sort />
      </Controls.filter_bar>
      """)
    end

    @tag spec: "ontic.web.shell.req.filter_bar"
    test "a set filter fills, reads its value and clears; a sort is never counted" do
      html = bar(%{"priority" => "1", "sort" => "title"})

      assert has?(html, "#b-priority-chip[data-set].bg-ink.text-canvas", ~r/Priority:\s+P1/)
      assert "rounded-r-none" in classes(html, "#b-priority-button")
      refute "hover:bg-ink-press" in classes(html, "#b-priority-button")

      assert has?(
               html,
               "#b-priority-clear[aria-label='Clear priority'][phx-click*='b-priority-option-0']"
             )

      assert has?(html, "input[name='f[priority]'][value='1'][checked]")
      refute has?(html, "#b-sort-chip[data-set]")
      assert has?(html, "#b-sort-button", "Title")
      assert has?(html, "#b-clear[phx-click=clear]", "Clear filters")

      # On the phone one button counts what is set and opens the same chips.
      assert has?(html, "#b-open[aria-controls=b-sheet].bg-ink #b-count[data-tone=quiet]", "1")
      assert has?(html, "#b > #b-clear-phone[phx-click=clear]", "Clear filters")
      assert "desk:hidden" in classes(html, "#b-open")
      assert has?(html, "#b-sheet.o-flow[data-state=closed] #b-priority-chip")
      assert has?(html, "#b-sort-chip[data-sort]")
      refute has?(html, "#b-priority-chip[data-sort]")
      assert File.read!(@app_css) =~ ~r/\.o-sheet\.o-flow\[data-state\] \{\s*display: contents/
    end
  end

  @tag spec: ["ontic.web.shell.req.core_controls", "ontic.web.shell.req.current_state"]
  test "shared controls expose optimistic toggle hooks and app.css holds zero-jank motion contracts" do
    assigns = %{
      options: [
        %{value: :right, label: "Right", tone: :right},
        %{value: :wrong, label: "Wrong", tone: :wrong}
      ],
      tiles: [
        %{value: "all", label: "All", icon: "hero-squares-2x2-micro"},
        %{value: "work", label: "Work", mark: "W"}
      ]
    }

    html =
      doc(~H"""
      <Controls.segmented id="grade" label="Grade" value={:right} on_pick="grade" options={@options} />
      <Controls.segmented
        id="theme"
        label="Theme"
        lit_by={:theme}
        options={[%{value: "light", label: "Light"}, %{value: "dark", label: "Dark"}]}
      />
      <Controls.tile_switch id="focus" label="Focus" value="all" on_pick="focus" options={@tiles} />
      """)

    assert has?(html, "#grade[data-optimistic-group=segmented]")
    assert has?(html, "#grade-right[data-tone=right]")
    assert has?(html, "#grade-wrong[data-tone=wrong]")
    refute has?(html, "#theme[data-optimistic-group]")
    assert has?(html, "#focus[data-optimistic-group=tiles]")

    sw = switch(%{on: true})
    assert has?(sw, "button#s [data-switch-track] [data-switch-knob]")
    assert "not-disabled:active:scale-98" in classes(button(%{}), "button")

    css = File.read!(@app_css)
    assert css =~ ~s|:root[data-theme-switching="true"] *|
    assert css =~ "overflow-anchor: none;"
    assert css =~ ~s|[data-thread-ready="false"]|
    assert css =~ ~s|html[data-cmd-held="true"]|
    assert css =~ ~s|[data-optimistic-current=true]|
    assert css =~ ~s|[data-optimistic-dismiss="true"]|
    assert css =~ "animation-play-state: var(--o-anim-state, running);"
    refute css =~ "cursor: wait;"
  end
end
