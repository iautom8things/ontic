defmodule Ontic.CommandRoutines.EnvironmentTest do
  # What a command gets (ontic.command_routines.req.environment): four layers in
  # order, the routine's lines read without quoting rules, and nothing of Ontic's own.
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.CommandRoutines.{Environment, Exec, Run}

  setup do: Ontic.TestEnv.mark_async()

  @at ~U[2026-12-24 04:47:00.000000Z]

  defp run(environment, fields \\ []) do
    struct!(
      %Run{
        id: Ecto.UUID.generate(),
        name: "Nightly tests",
        trigger: "scheduled",
        environment: environment,
        scheduled_for: @at
      },
      fields
    )
  end

  defp build(environment, fields \\ []) do
    run = run(environment, fields)
    run |> Environment.build(Exec.dir(run.id, run.attempt), nil) |> Map.new()
  end

  describe "parse/1" do
    @tag spec: "ontic.command_routines.req.environment"
    test "reads NAME=value lines and leaves out comments and empty lines" do
      text = "# for CI\r\nCI=1\r\n\n  GREETING=a \"b\" = 'c' \n_x9=\n"

      assert Environment.parse(text) ==
               {:ok, [{"CI", "1"}, {"GREETING", "a \"b\" = 'c' "}, {"_x9", ""}]}

      assert Environment.parse("") == {:ok, []}
      assert Environment.names(text) == "CI\nGREETING\n_x9"
    end

    @tag spec: "ontic.command_routines.req.environment"
    test "names the line that is not NAME=value" do
      for bad <- ["CI", "export CI=1", "9A=1", "A-B=1", "A =1", "=1", "A=\0"] do
        assert Environment.parse("OK=1\n\n" <> bad) ==
                 {:error, 3, "Line 3 is not NAME=value."}
      end
    end

    @tag spec: "ontic.command_routines.req.environment"
    test "refuses a name that starts with ONTIC_ in any letter case" do
      for name <- ~w(ONTIC_RESULT ontic_run Ontic_x) do
        assert Environment.parse(name <> "=1") ==
                 {:error, 1, "Names that start with ONTIC_ are taken."}
      end
    end
  end

  describe "base/1" do
    @tag spec: "ontic.command_routines.req.environment"
    test "keeps the owner's tools and drops what belongs to Ontic" do
      os_env = %{
        "USER" => "ada",
        "GIT_SSH_COMMAND" => "ssh -4",
        "LC_ALL" => "",
        "TERM" => "xterm",
        "PATH" => "/elsewhere",
        "RELEASE_ROOT" => "/opt/ontic",
        "RELEASE_COOKIE" => "x",
        "PHX_SERVER" => "true",
        "PGPORT" => "5432",
        "ONTIC_SESSION" => "x",
        "ONTIC_LANE" => "x"
      }

      base = os_env |> Environment.base() |> Map.new()

      assert %{"USER" => "ada", "GIT_SSH_COMMAND" => "ssh -4", "TERM" => "dumb"} = base

      assert Enum.sort(Map.keys(base)) ==
               ~w(GIT_SSH_COMMAND HOME LANG LOGNAME PATH SHELL TERM TMPDIR USER)
    end

    @tag spec: "ontic.command_routines.req.environment"
    test "has a PATH of folders that exist, the system's last and the release's own not at all" do
      root = Path.join(System.tmp_dir!(), "release-#{System.unique_integer([:positive])}")
      [release, tools] = for dir <- [root, root <> "-tools"], do: Path.join(dir, "bin")
      Enum.each([release, tools], &File.mkdir_p!/1)
      on_exit(fn -> Enum.each([root, root <> "-tools"], &File.rm_rf!/1) end)

      Ontic.TestEnv.put(
        :service_path,
        Enum.join([release, tools, "/no/such/folder", "/usr/bin"], ":")
      )

      {"PATH", path} = List.keyfind(Environment.base(%{"RELEASE_ROOT" => root}), "PATH", 0)
      folders = String.split(path, ":")

      assert tools in folders
      refute release in folders
      assert Enum.all?(folders, &File.dir?/1)
      assert folders == Enum.uniq(folders)
      assert Enum.find_index(folders, &(&1 == tools)) < Enum.find_index(folders, &(&1 == "/bin"))
    end
  end

  describe "build/3" do
    @tag spec: "ontic.command_routines.req.environment"
    test "puts the routine's lines over the base and Ontic's own over both" do
      run = run("LANG=C\nCI=1")
      dir = Exec.dir(run.id, 1)
      env = Environment.build(run, dir, ~U[2026-12-23 04:47:00.000000Z])

      assert env == Enum.uniq_by(env, &elem(&1, 0))

      assert %{
               "LANG" => "C",
               "CI" => "1",
               "ONTIC_ROUTINE" => "Nightly tests",
               "ONTIC_TRIGGER" => "scheduled",
               "ONTIC_ATTEMPT" => "1",
               "ONTIC_SCHEDULED_FOR" => "2026-12-24T04:47:00.000000Z",
               "ONTIC_LAST_SUCCESS_AT" => "2026-12-23T04:47:00.000000Z"
             } = env = Map.new(env)

      assert env["ONTIC_RUN_ID"] == run.id
      assert env["ONTIC_RESULT"] == Path.join(dir, "result.md")
    end

    @tag spec: "ontic.command_routines.req.environment"
    test "a run by hand gets the same names as a scheduled one, with an empty slot" do
      scheduled = build("CI=1")
      by_hand = build("CI=1", trigger: "test", scheduled_for: nil)

      assert Map.keys(scheduled) == Map.keys(by_hand)
      assert by_hand["ONTIC_SCHEDULED_FOR"] == ""
      assert by_hand["ONTIC_LAST_SUCCESS_AT"] == ""
    end

    @tag spec: "ontic.command_routines.req.environment"
    test "replaces $HOME and $PATH with the value so far and nothing else" do
      %{"HOME" => home, "PATH" => path} = Map.new(Environment.base())

      env =
        build("""
        PATH=$HOME/go/bin:$PATH
        PATH=/first:${PATH}
        PLAIN=$HOMES $USER ${HOME}x "$HOME"
        """)

      assert env["PATH"] == "/first:#{home}/go/bin:#{path}"
      assert env["PLAIN"] == ~s($HOMES $USER #{home}x "#{home}")
    end
  end
end
