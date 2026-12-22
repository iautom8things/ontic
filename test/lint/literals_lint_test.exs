defmodule Ontic.Lint.LiteralsLintTest do
  use ExUnit.Case, async: true

  @moduletag :lint

  import ExUnit.CaptureIO

  alias Mix.Tasks.Ontic.Lint.Literals

  defp tree(files) do
    root = Ontic.TestTmp.dir!("literals")

    for {path, body} <- files do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), body)
    end

    root
  end

  defp lint(root), do: Literals.run(["--root", root])

  @tag spec: "ontic.look.req.lint_literals"
  test "refuses literal colors, bracket values, and arbitrary variants while allowing safe files and interpolation" do
    root =
      tree(%{
        "lib/ontic_web/probe.html.heex" =>
          "<div>\n  <p class=\"bg-[#fff] p-[13px] hover:[color:red]\">x</p>\n</div>\n",
        "assets/css/app.css" => "@import \"tailwindcss\";\n\n.x { color: oklch(0.5 0.1 200); }\n",
        "priv/look/seed.css" => ".x { color: oklch(0.5 0.1 200); }\n",
        "assets/css/safe.css" => ".safe { color: oklch(0.2 0 0); }\n",
        "lib/ontic_web/ring.ex" =>
          ~s(defmodule Ring do\n  def class, do: "ring-[1.5px] border-[1px] [outline-width:2px]"\nend\n),
        "lib/ontic_web/ok.ex" =>
          ~S|defmodule Ok do\n  def a(id), do: "##{id}"\n  def b, do: "#menu &#123; data-[state=open]:bg-canvas"\nend\n|
      })

    error = assert_raise Mix.Error, fn -> lint(root) end

    assert error.message =~ "lib/ontic_web/probe.html.heex:2: bracket value bg-[#fff]"
    assert error.message =~ "lib/ontic_web/probe.html.heex:2: bracket value p-[13px]"
    assert error.message =~ "lib/ontic_web/probe.html.heex:2: bracket value [color:red]"
    assert error.message =~ "lib/ontic_web/probe.html.heex:2: hex color #fff"
    assert error.message =~ "assets/css/app.css:3: color function oklch("
    refute error.message =~ "priv/look"
    refute error.message =~ "safe.css"
    refute error.message =~ "ring.ex"
    refute error.message =~ "ok.ex"

    File.rm!(Path.join(root, "lib/ontic_web/probe.html.heex"))
    File.rm!(Path.join(root, "assets/css/app.css"))
    assert capture_io(fn -> lint(root) end) =~ "no literal colors or bracket values"

    assert_raise Mix.Error, ~r/takes no paths/, fn -> Literals.run([root]) end
    assert_raise Mix.Error, ~r/no such directory/, fn -> lint(Path.join(root, "nope")) end
  end

  @tag spec: "ontic.look.req.prose_literal_gap"
  test "refuses a literal gap in prose and on a thread entry, and passes gap tokens, zeros and sideways space" do
    root =
      tree(%{
        "assets/css/app.css" => """
        .md-prose > * + * {
          margin-top: var(--o-sp-3);
        }
        .md-prose li + li { margin-top: var(--o-gap-item); }
        #entries > * + * { margin-top: var(--o-sp-5); }
        .other { margin-top: var(--o-sp-3); }
        """,
        "lib/ontic_web/entry.ex" =>
          ~s|<div data-entry="you" class="flex mt-2 gap-1">\n<p class="mb-3">x</p>\n<p data-entry="run" class="mb-(--o-gap-head-after) ml-2 min-w-0">\n|
      })

    message = assert_raise(Mix.Error, fn -> lint(root) end).message

    assert message =~
             "assets/css/app.css:2: prose_literal_gap margin-top: var(--o-sp-3) in .md-prose > * + *"

    assert message =~
             "assets/css/app.css:5: prose_literal_gap margin-top: var(--o-sp-5) in #entries > * + *"

    assert message =~ "lib/ontic_web/entry.ex:1: prose_literal_gap mt-2 on a thread entry"
    refute message =~ "gap-item"
    refute message =~ ".other"
    refute message =~ "mb-3"
    refute message =~ "--o-gap-head-after"
  end

  @tag spec: ["ontic.look.req.lint_literals", "ontic.look.req.prose_literal_gap"]
  test "passes the repo's own lib and assets/css" do
    assert capture_io(fn -> Literals.run([]) end) =~ "no literal colors or bracket values"
  end
end
