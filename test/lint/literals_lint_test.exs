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

  @tag spec: "ontic.look.req.has_any_element"
  test "refuses a :has() rule that any element could match" do
    root =
      tree(%{
        "assets/css/app.css" => """
        @custom-variant open-card (.card:has([open]) *);
        @custom-variant card-open (.card:has([open]) &);
        .row:has(input) > * { color: red; }
        /* .row:has(input) > * */
        .row:has(input) > .mark, .row:has(input) :is(.a, .b) { color: red; }
        @media (width < 10px) {
          .row:has(input) {
            color: red;
            & > :has(> [data-x]) { color: red; }
            & > a::before { color: red; }
          }
        }
        #list > * + [data-row]:has(> b), .list:not(:has(li > *)) { color: red; }
        .plain > * { color: red; }
        body:has(#ink) .mark, :root:has(#ink) .mark, :root[data-x]:has(#ink) .mark { color: red; }
        #list > :has(> b) + .row, #list > li:has(> b) + .row { color: red; }
        .bar:has(~ .end) .mark, .bar:has(b, ~ .end) .mark, .bar:has(+ .end) .mark { color: red; }
        .bar:has(> [class~=x]) ~ .mark { color: red; }
        """
      })

    message = assert_raise(Mix.Error, fn -> lint(root) end).message

    assert Regex.scan(~r/app\.css:(\d+): has_any_element (.+) \(name/, message,
             capture: :all_but_first
           ) ==
             [
               ["1", ".variant .card:has([open]) *"],
               ["3", ".row:has(input) > *"],
               ["5", ".row:has(input) :is(.a, .b)"],
               ["9", ".row:has(input) > :has(> [data-x])"],
               ["15", "body:has(#ink) .mark"],
               ["15", ":root:has(#ink) .mark"],
               ["16", "#list > :has(> b) + .row"]
             ]

    assert Regex.scan(~r/app\.css:(\d+): has_later_siblings (.+) \(let/, message,
             capture: :all_but_first
           ) == [["17", ".bar:has(~ .end) .mark"], ["17", ".bar:has(b, ~ .end) .mark"]]
  end

  @tag spec: ["ontic.look.req.lint_literals", "ontic.look.req.prose_literal_gap"]
  test "passes the repo's own lib and assets/css" do
    assert capture_io(fn -> Literals.run([]) end) =~ "no literal colors or bracket values"
  end

  @tag spec: "ontic.platform.postgres_sql_counts"
  test "the count of Postgres-only SQL per file may only fall" do
    query = fn wheres ->
      "defmodule Q do\n  import Ecto.Query\n  # a comment on = ANY(x) and ::text\n" <>
        "  def q, do: from(r in \"t\", where: #{wheres})\nend\n"
    end

    two = ~S|fragment("?::text = 'a'", r.id) and like(r.name, "a%")|
    shared = ~S|fragment("?->>'a' = 'b'", r.old) and r.id in ^[1] and is_nil(r.x)|

    root =
      tree(%{
        "lib/a.ex" => query.(two),
        "lib/b.ex" => query.(shared),
        "lib/ontic/repo/dialect.ex" => query.(two),
        "test/lint/postgres_sql.txt" => "1 lib/a.ex\n"
      })

    error = assert_raise Mix.Error, fn -> lint(root) end
    assert error.message =~ "lib/a.ex holds 2 Postgres-only SQL sites, 1 allowed"
    refute error.message =~ "lib/b.ex"
    refute error.message =~ "dialect.ex holds"

    counts = Path.join(root, "test/lint/postgres_sql.txt")
    File.write!(counts, "2 lib/a.ex\n")
    assert capture_io(fn -> lint(root) end) =~ "no literal colors"

    File.write!(Path.join(root, "lib/a.ex"), query.(shared))

    assert_raise Mix.Error,
                 ~r/lib\/a.ex is down to 0 Postgres-only SQL sites, so lower its 2/,
                 fn ->
                   lint(root)
                 end

    raw = ~S|Repo.query!("SELECT 1", [Ecto.UUID.dump!(x)])|
    File.write!(Path.join(root, "lib/a.ex"), "defmodule R do\n  def r(x), do: #{raw}\nend\n")
    assert capture_io(fn -> lint(root) end) =~ "no literal colors"
  end

  @tag spec: "ontic.platform.postgres_sql_counts"
  test "each Postgres-only form counts once, and a shared form beside it does not" do
    counted = [
      ~S/q |> distinct([r], r.owner_id)/,
      ~S/distinct(q, [r], desc: r.at)/,
      ~S/from(r in q, distinct: r.owner_id)/,
      ~S/repo.query!("SELECT 1")/,
      ~S/repo.query(sql, [])/,
      ~S/Ecto.UUID.dump(id)/,
      ~S/Ecto.UUID.dump!(id)/,
      ~S/Ecto.UUID.load(id)/,
      ~S/Ecto.UUID.load!(id)/,
      ~S/fragment("date_trunc('day', ?)", r.at)/,
      ~S/fragment("? > now()", r.at)/,
      ~S/fragment("? - interval '1 day'", r.at)/,
      ~S/fragment("? ~ '^a'", r.name)/,
      ~S/fragment("? !~ ?", r.name, ^x)/,
      ~S/fragment("to_char(?, 'YYYY')", r.at)/,
      ~S/fragment("regexp_replace(?, 'a', 'b')", r.name)/
    ]

    shared = [
      ~S/q |> distinct(true)/,
      ~S/from(r in q, distinct: true)/,
      ~S/count(r.id, :distinct)/,
      ~S/repo.all(q)/,
      ~S/Ecto.UUID.cast(id)/,
      ~S/fragment("lower(?)", r.name)/
    ]

    files =
      for {form, i} <- Enum.with_index(counted ++ shared), into: %{} do
        {"lib/f#{i}.ex", "defmodule F do\n  def f, do: #{form}\nend\n"}
      end

    error = assert_raise Mix.Error, fn -> files |> tree() |> lint() end

    for {form, i} <- Enum.with_index(counted) do
      assert error.message =~ "lib/f#{i}.ex holds 1 Postgres-only", form
    end

    for {form, i} <- Enum.with_index(shared, length(counted)) do
      refute error.message =~ "lib/f#{i}.ex ", form
    end
  end
end
