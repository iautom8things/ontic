defmodule Ontic.Lint.CopyLintTest do
  # mix ontic.lint.copy (ontic.web.shell.req.lint_copy): each rule flags its
  # bad example in every file, the repo's own copy passes with no file
  # allowed, and a probe LiveView with one planted failure per rule in HEEx
  # text, attributes and strings fails, while docs, comments, logs and text
  # marked for an agent pass, and a log or mark never reaches past its own
  # statement.
  use ExUnit.Case, async: true

  @moduletag :lint

  import ExUnit.CaptureIO

  alias Mix.Tasks.Ontic.Lint.Copy

  @probe "lib/ontic_web/live/probe_live.ex"

  defp tree(files) do
    root = Ontic.TestTmp.dir!("copy")

    for {path, body} <- files do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), body)
    end

    root
  end

  defp lint(root, args \\ []), do: Copy.run(["--root", root | args])

  @tag spec: "ontic.web.shell.req.lint_copy"
  test "the repo's own copy passes, with no file allowed" do
    assert Enum.all?(Copy.rules(), &(&1.allowed == []))
    assert capture_io(fn -> Copy.run([]) end) =~ "the copy is plain"
  end

  @tag spec: "ontic.web.shell.req.lint_copy"
  test "every rule flags its bad example by file, line and rule, and not its good one" do
    assert Enum.map(Copy.rules(), & &1.id) ==
             ~w(static_description em_dash ai_vocabulary internal_names colon_reveal am_pm jargon quota_prose)a

    for rule <- Copy.rules() do
      body = "defmodule Probe do\n  # a probe\n#{rule.bad}\n#{rule.good}\nend\n"
      good_line = 3 + length(String.split(rule.bad, "\n"))
      root = tree(%{@probe => body})

      message = assert_raise(Mix.Error, fn -> lint(root, ["--only", "#{rule.id}"]) end).message

      assert message =~ "#{@probe}:3: #{rule.id}: #{rule.fix}"
      refute message =~ "#{@probe}:#{good_line}:"
    end
  end

  @tag spec: "ontic.web.shell.req.lint_copy"
  test "a planted failure per rule in a page's HEEx and strings fails the plain run, naming each" do
    clean = ~S'''
    defmodule OnticWeb.ProbeLive do
      @moduledoc """
      Docs may say tokens.json, look.set_tokens and leverage: they are not copy.
      """
      use OnticWeb, :live_view

      # A comment may name Ontic.Look and POST /ops/look.
      def render(assigns) do
        ~H"""
        <.page_head title="Look">
          <:description>Imported {day(@at)}. Read only.</:description>
        </.page_head>
        <%!-- A HEEx comment may say tokens.json. --%>
        <p class="text-meta">Ask the chief of staff to change any value.</p>
        <nav aria-label="Token groups">{@count}</nav>
        """
      end

      defp ok(socket) do
        Logger.warning("look.set_tokens failed: #{inspect(socket)}")
        put_flash(socket, :info, "Undid v7. Undo v8 to bring it back.")
      end

      defp brief(project) do
        # copy: agent. The lead agent reads this.
        "Search it with archive.search for #{project.name}."
      end
    end
    '''

    planted = ~S'''
    defmodule OnticWeb.ProbeLive do
      def render(assigns) do
        ~H"""
        <.page_head title="Sessions">
          <:description>A small record of every session.</:description>
        </.page_head>
        <p>Undo and Restore write new versions — so History only grows.</p>
        <input placeholder="Leverage the chief of staff" />
        <span title="From look.set_tokens">{@n}</span>
        """
      end

      defp about, do: "How Ontic looks is data: 171 tokens."
      defp quiet, do: "No alerts from 10:00 PM to 7:00 am."
      defp quota, do: "work is at 82% of its weekly limit."
      defp effort, do: "Runs at XHigh."
    end
    '''

    assert capture_io(fn -> lint(tree(%{@probe => clean})) end) =~ "the copy is plain"

    message = assert_raise(Mix.Error, fn -> lint(tree(%{@probe => planted})) end).message

    assert message =~ "#{@probe}:5: static_description"
    assert message =~ "#{@probe}:7: em_dash"
    assert message =~ "#{@probe}:8: ai_vocabulary"
    assert message =~ "#{@probe}:9: internal_names"
    assert message =~ "#{@probe}:13: colon_reveal"
    assert message =~ "#{@probe}:14: am_pm"
    assert message =~ "#{@probe}:15: quota_prose"
    assert message =~ "#{@probe}:16: jargon"
    assert message =~ "found 8 line(s) of copy to rewrite"

    # Home, once B8's, is read like any other page.
    home = "lib/ontic_web/live/thread_live/home.ex"
    assert assert_raise(Mix.Error, fn -> lint(tree(%{home => planted})) end).message =~ home
  end

  @tag spec: "ontic.web.shell.req.lint_copy"
  test "a log line, a raise or an agent mark exempts only its own statement" do
    leaky = ~S'''
    defmodule OnticWeb.ProbeLive do
      def ok(socket) do
        Logger.info("saved")
        put_flash(socket, :info, "Saved through look.set_tokens.")
      end

      def boom(socket) do
        raise "no look"
        put_flash(socket, :info, "Read tokens.json again.")
      end

      def brief(project) do
        # copy: agent. The lead agent reads this.
        task = "Search it with archive.search."
        put_flash(project, :info, "Undo it with look.set_tokens.")
      end
    end
    '''

    message = assert_raise(Mix.Error, fn -> lint(tree(%{@probe => leaky})) end).message
    assert message =~ "#{@probe}:4: internal_names"
    assert message =~ "#{@probe}:9: internal_names"
    assert message =~ "#{@probe}:15: internal_names"
    refute message =~ "#{@probe}:14:"
    assert message =~ "found 3 line(s) of copy to rewrite"

    # A call that runs on to the next line keeps its exemption there, and an
    # agent mark covers a long string under "text =".
    runs_on = ~S'''
    defmodule OnticWeb.ProbeLive do
      def warn(hold) do
        Logger.warning(
          "Ontic.Holds.Sender: settling #{hold.ref} raised"
        )
      end

      def brief(project) do
        # copy: agent. The lead agent reads this.
        text =
          "Search #{project.name} with archive.search and report through ontology.report."

        text
      end
    end
    '''

    assert capture_io(fn -> lint(tree(%{@probe => runs_on})) end) =~ "the copy is plain"

    flash =
      ~s|defmodule Ontic.Look do\n  def m, do: "Nothing changed: see tokens.json."\nend\n|

    scoped = tree(%{"lib/ontic/look.ex" => flash, "lib/ontic/ledger.ex" => flash})
    scoped_msg = assert_raise(Mix.Error, fn -> lint(scoped) end).message
    assert scoped_msg =~ "lib/ontic/look.ex:2: internal_names"
    refute scoped_msg =~ "lib/ontic/ledger.ex"
  end
end
