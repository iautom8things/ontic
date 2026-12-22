defmodule Ontic.Lint.PrecommitLintTest do
  # Changes the working directory, so it runs alone.
  # async: false -- changes the OS working directory with File.cd!
  use ExUnit.Case, async: false

  @moduletag :lint

  import ExUnit.CaptureIO

  @precommit Mix.Project.config()[:aliases][:precommit]

  defp lint_steps, do: Enum.filter(@precommit, &String.starts_with?(&1, "ontic.lint."))

  defp run_lint_steps_in(dir) do
    File.cd!(dir, fn ->
      capture_io(fn -> Enum.each(lint_steps(), &Mix.Task.rerun/1) end)
    end)
  end

  @tag spec: "ontic.platform.migration_lint_in_precommit"
  test "mix precommit's lint steps fail on a destructive migration in priv/repo/migrations" do
    assert "ontic.lint.migrations" in lint_steps()

    copy = Ontic.TestTmp.dir!("precommit")
    migrations = Path.join(copy, "priv/repo/migrations")
    File.mkdir_p!(migrations)
    assert run_lint_steps_in(copy) =~ "0 migrations, none destructive"

    File.write!(Path.join(migrations, "20261204000000_remove_value_text.exs"), """
    defmodule Ontic.Repo.Migrations.RemoveValueText do
      use Ecto.Migration

      def change do
        alter table(:facts) do
          remove :value_text
        end
      end
    end
    """)

    error = assert_raise Mix.Error, fn -> run_lint_steps_in(copy) end
    assert error.message =~ "ontic.lint.migrations refused"

    assert error.message =~
             "priv/repo/migrations/20261204000000_remove_value_text.exs:6: removes a column"
  end

  @tag spec: "ontic.look.req.lint_literals"
  test "mix precommit's lint steps fail on a literal color in assets/css" do
    assert "ontic.lint.literals" in lint_steps()

    copy = Ontic.TestTmp.dir!("precommit")
    File.mkdir_p!(Path.join(copy, "assets/css"))
    File.write!(Path.join(copy, "assets/css/app.css"), ".x {\n  color: oklch(0.5 0.1 200);\n}\n")

    error = assert_raise Mix.Error, fn -> run_lint_steps_in(copy) end
    assert error.message =~ "assets/css/app.css:2: color function oklch("
  end
end
