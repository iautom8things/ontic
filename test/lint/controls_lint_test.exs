defmodule Ontic.Lint.ControlsLintTest do
  # mix ontic.lint.controls (ontic.look.req.lint_controls): each rule flags
  # its bad example outside the files allowed to hold it, the on rules pass
  # the repo, a hand-rolled control planted in a tree fails it, whole tags
  # are matched across lines and HEEx expressions, and an off rule waits for
  # the batch named on it.
  use ExUnit.Case, async: true

  @moduletag :lint

  import ExUnit.CaptureIO

  alias Mix.Tasks.Ontic.Lint.Controls

  @probe "lib/ontic_web/live/probe_live.ex"

  # The rules on: SW's role_switch, B3's identity rules, B2's
  # controls, B5's placement rules, B6's
  # current state, B7's sheets and menus and
  # B8's signals and stamps, CONTAIN1's
  # popover width, failures and empty lists, UI_CRAFT_A's
  # page frame, and UI_CRAFT_B2's selects and times.
  @on ~w(worker_pr_track role_switch native_select native_time harness_label glyphs_pick agent_icon state_words sparkles icon_meaning
         icon_only_button button_by_hand group_has hit_override focus_outline_none button_color_class
         hover_without_enabled safe_button z_index sheet_by_hand js_duration outside_closer
         spinner_by_hand uppercase turn_as_text alpha_fill_floating toast_undo_copy
         current_by_hand toasts_fixed_bottom clock_only waiting_as_stuck popover_width
         failure_by_hand empty_by_hand page_frame stream_rows_without_menu iframe same_origin_frame
         refusal_as_info style_element)a

  defp tree(files) do
    root = Ontic.TestTmp.dir!("controls")

    for {path, body} <- files do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), body)
    end

    root
  end

  defp lint(root, args \\ []), do: Controls.run(["--root", root | args])

  @tag spec: "ontic.look.req.lint_controls"
  test "the worker track needs a PR even inside its local module" do
    root = tree(%{@probe => "<.track stage={w.stage} />"})

    assert_raise Mix.Error, ~r/worker_pr_track/, fn ->
      lint(root, ["--only", "worker_pr_track"])
    end
  end

  @tag spec: "ontic.look.req.lint_controls"
  test "the on rules pass the repo's own lib/ontic_web" do
    assert capture_io(fn -> Controls.run([]) end) =~ "no hand-rolled controls"
  end

  @tag spec: [
         "ontic.look.req.lint_controls",
         "ontic.web.shell.req.current_state",
         "ontic.web.shell.req.presence_words",
         "ontic.web.shell.req.placement",
         "ontic.web.shell.req.sheets_and_menus",
         "ontic.web.shell.req.stamps",
         "ontic.web.shell.req.one_orange",
         "ontic.web.shell.req.empty_states",
         "ontic.web.shell.req.failure_states",
         "ontic.web.shell.req.page_frame"
       ]
  test "every rule flags its bad example by file, line and rule, and not its good one or its home" do
    for rule <- Controls.rules() do
      body = "defmodule Probe do\n  # a probe\n#{rule.bad}\n#{rule.good}\nend\n"
      good_line = 3 + length(String.split(rule.bad, "\n"))
      homes = Map.new(rule.allowed, &{&1, body})
      root = tree(Map.put(homes, @probe, body))

      message =
        assert_raise(Mix.Error, fn -> lint(root, ["--only", "#{rule.id}"]) end).message

      assert message =~ "#{@probe}:3: #{rule.id}: use #{rule.use}"
      refute message =~ "#{@probe}:#{good_line}:"

      for home <- rule.allowed, do: refute(message =~ home)
    end
  end

  @tag spec: "ontic.look.req.lint_controls"
  test "an off rule names its batch and runs only when asked for by name or with --all" do
    {on, off} = Enum.split_with(Controls.rules(), & &1.on)

    assert Enum.map(on, & &1.id) == @on
    assert Enum.all?(off, &(&1.batch =~ ~r/\AB\d\z/))

    title = Enum.find(off, &(&1.id == :title_reason))
    root = tree(%{@probe => "#{title.bad}\n"})

    assert capture_io(fn -> lint(root) end) =~
             "1 files checked by #{Enum.join(@on, ", ")}: no hand-rolled controls"

    assert_raise Mix.Error, ~r/#{@probe}:1: title_reason/, fn -> lint(root, ["--all"]) end

    assert_raise Mix.Error,
                 ~r/no rule named nope; the rules are worker_pr_track, role_switch, native_select/,
                 fn ->
                   lint(root, ["--only", "nope"])
                 end
  end

  @tag spec: "ontic.look.req.lint_controls"
  test "a native select or time field planted in a page or in Controls fails the plain run" do
    planted = ~S"""
    <.input
      type="time"
      name="from"
    />
    <select name="status"></select>
    """

    for file <- [@probe, "lib/ontic_web/components/controls.ex"] do
      message = assert_raise(Mix.Error, fn -> lint(tree(%{file => planted})) end).message
      assert message =~ "#{file}:2: native_time: use <.time_field>"
      assert message =~ "#{file}:5: native_select: use <.filter_bar>"
    end
  end

  @tag spec: "ontic.look.req.lint_controls"
  test "a tag is one scope across its lines, and a > inside an expression never ends it" do
    body = ~S"""
    <input
      class="border-edge focus:outline-none"
      data-x="ring-focus"
    />
    <.button
      disabled={@count > 0}
      class="bg-turn"
    >Go</.button>
    <button
      phx-click={JS.push("close") |> JS.hide(to: "#menu")}
    >
      <.icon name="hero-x-mark" />
    </button>
    <.button
      size="sm"
      class="max-desk:min-h-(--o-hit)"
    >Go</.button>
    <summary class="max-desk:min-h-(--o-hit)">More</summary>
    <button
      role="radio"
      class="rounded-lg border px-3"
    >Card</button>
    """

    message =
      assert_raise(Mix.Error, fn -> lint(tree(%{@probe => body}), ["--all"]) end).message

    found = Regex.scan(~r/probe_live\.ex:(\d+): (\w+)/, message, capture: :all_but_first)

    assert Enum.sort(found) ==
             Enum.sort([
               ["5", "button_color_class"],
               ["9", "icon_only_button"],
               ["16", "hit_override"]
             ])

    assert Mix.Tasks.Ontic.Lint.Controls.mask(~S|<a x={@n > 1} y="a<b">|) ==
             ~S|<a x={@n _ 1} y="a_b">|
  end

  @tag spec: "ontic.look.req.lint_controls"
  test "a refusal that flashes as a success fails in a case, a with and a pipe, not in a branch of its own" do
    body = ~S"""
    defmodule Probe do
      def save(socket, id) do
        case Store.save(id) do
          {:ok, _} -> put_flash(socket, :info, "Saved.")
          {:error, :gone} -> socket |> load() |> put_flash(:info, "Gone.")
          {:error, _} -> put_flash(socket, :error, "Not saved.")
        end
      end

      def send(socket, id) do
        with {:ok, _} <- Store.send(id) do
          Shell.flash(:info, "Sent.")
        else
          {:error, {:running, _}} ->
            Shell.flash(:info, "It runs.")

          {:error, _} ->
            case Store.retry(id) do
              :ok -> put_flash(socket, :info, "Sent again.")
              {:error, why} -> put_flash(socket, :error, why)
            end
        end
      end
    end
    """

    message = assert_raise(Mix.Error, fn -> lint(tree(%{@probe => body})) end).message

    assert Regex.scan(~r/probe_live\.ex:(\d+): (\w+)/, message, capture: :all_but_first) ==
             [["5", "refusal_as_info"], ["15", "refusal_as_info"]]
  end

  @tag spec: "ontic.look.req.lint_controls"
  test "refuses a path argument and a --root that does not exist" do
    root = tree(%{})

    assert_raise Mix.Error, ~r/takes no paths/, fn -> Controls.run([root]) end
    assert_raise Mix.Error, ~r/no such directory/, fn -> lint(Path.join(root, "nope")) end
  end
end
