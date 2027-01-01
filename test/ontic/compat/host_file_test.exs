defmodule Ontic.Compat.HostFileTest do
  # host.json: one public build answers as this host's own values say, and a
  # file that cannot be used never stops the start.
  use Ontic.DataCase, async: true

  @moduletag :ops

  alias Ontic.{Activity, CompatibilityFixtures, Domains, Paths, TestHostDefaults}
  alias Ontic.Backfill.{Chunk, Prompt}
  alias Ontic.Compat.{HostDefaults, HostFile}
  alias Ontic.Mcpd.Client
  alias Ontic.Runtime.Gate

  @fixture Path.expand("../../fixtures/host.json", __DIR__)

  setup do
    dir = Ontic.TestTmp.dir!("host-file")
    {:ok, path: Path.join(dir, "host.json"), copy: Path.join(dir, "state/host.json.good")}
  end

  defp put_host!(values) do
    Ontic.TestEnv.put(:host_defaults, HostDefaults)
    Ontic.TestEnv.put(:host_file, values)
  end

  @tag spec: "ontic.platform.host_file"
  test "the public defaults with a host file answer what a host's own module did", %{copy: copy} do
    assert {values, nil} = HostFile.read(@fixture, copy)
    put_host!(values)

    for {name, arity} <- TestHostDefaults.__info__(:functions) do
      assert arity == 0
      assert apply(HostDefaults, name, []) == apply(TestHostDefaults, name, []), "#{name}"
    end

    for {fixture, expected} <- [
          {CompatibilityFixtures.home_fixture(),
           CompatibilityFixtures.expected_home_snapshot(include_launch?: false)},
          {CompatibilityFixtures.work_only_fixture(enabled_harnesses: ["claude", "codex"]),
           CompatibilityFixtures.expected_work_only_snapshot(include_launch?: false)}
        ] do
      snapshot =
        fixture
        |> CompatibilityFixtures.apply_env!()
        |> CompatibilityFixtures.snapshot(include_launch?: false)

      diffs = CompatibilityFixtures.diff_snapshots(expected, snapshot)
      assert diffs == [], CompatibilityFixtures.format_diff(diffs)
    end
  end

  @tag spec: "ontic.platform.host_file"
  test "names, profiles, runners, folders and prompt examples follow the file", %{
    path: path,
    copy: copy
  } do
    File.write!(
      path,
      Jason.encode!(%{
        default_seed_set: "home",
        services: %{"birch-api" => "Birch API"},
        mcp_profile: "ontic-elm",
        profile: "elm",
        vault_folder: "elm-notes",
        terminal_runners: ["hc", "elmrun"],
        terminals: %{backend: "tmux"},
        prompt_examples: %{"project" => "a body of work, such as Elm."},
        repos: %{
          roots: ["src", "/data/src"],
          domain_rules: [
            %{path: "src/elm", domain: "work"},
            %{path: "/data/src/elm", domain: "work"}
          ]
        },
        work_owners: ["elm-co"]
      })
    )

    {values, nil} = HostFile.read(path, copy)
    before = answers()
    put_host!(values)

    assert before == %{
             service: "Birch Api",
             mcpd: "ontic-work",
             vault: "/home/me/Documents/notes",
             runner: :allow,
             example?: false
           }

    assert answers() == %{
             service: "Birch API",
             mcpd: "ontic-elm",
             vault: "/home/me/Documents/elm-notes",
             runner: {:hold, :outside_agent},
             example?: true
           }

    assert HostDefaults.repos("/home/me") == [
             roots: ["/home/me/src", "/data/src"],
             domain_rules: [{"/home/me/src/elm", :work}, {"/data/src/elm", :work}],
             work_owners: ["elm-co"]
           ]

    Ontic.TestEnv.put(Domains, defaults: %{})
    assert {:ok, %{profile: "elm"}} = Domains.default_runtime(:work)
  end

  @tag spec: "ontic.platform.host_file"
  test "a missing file is the public default, and a broken one keeps the last that worked", %{
    path: path,
    copy: copy
  } do
    assert HostFile.read(path, copy) == {%{}, nil}

    File.write!(path, "{")
    assert {%{}, problem} = HostFile.read(path, copy)
    assert problem == "#{path} is not valid JSON. Ontic runs on its public defaults."

    File.write!(path, ~s({"owner": "Robin", "profiles": []}))
    good = %{owner: "Robin", profiles: []}
    assert HostFile.read(path, copy) == {good, nil}
    assert Bitwise.band(File.stat!(copy).mode, 0o777) == 0o600

    for {body, why} <- [
          {"{", "is not valid JSON"},
          {"[]", "is not a JSON object"},
          {~s({"owner": " "}), "has a wrong value for owner"},
          {~s({"owner": null}), "has a wrong value for owner"},
          {~s({"profiles": [{"harness": "claude", "name": "work"}]}),
           "has a wrong value for profiles"},
          {~s({"boards": [{"path": "a", "domain": "family"}]}), "has a wrong value for boards"}
        ] do
      File.write!(path, body)

      assert HostFile.read(path, copy) ==
               {good, "#{path} #{why}. Ontic runs on the last copy that worked."}
    end

    File.rm!(path)
    File.mkdir!(path)
    assert {^good, problem} = HostFile.read(path, copy)
    assert problem =~ "cannot be read (eisdir)"

    File.rmdir!(path)
    File.write!(path, ~s({"owner": "Sam", "ownr": "Sam"}))

    assert HostFile.read(path, copy) ==
             {%{owner: "Sam"}, "#{path} has keys Ontic does not know: ownr."}
  end

  @tag spec: "ontic.platform.host_file"
  test "a module that fixes a host value while it compiles does not compile", %{path: path} do
    file = Path.rootname(path) <> ".ex"
    body = "def owner, do: unquote(Ontic.Compat.HostDefaults.owner())"
    File.write!(file, "defmodule #{inspect(__MODULE__)}.Fixed do\n#{body}\nend\n")

    output =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:error, _, _} = Kernel.ParallelCompiler.compile([file], return_diagnostics: true)
      end)

    assert output =~ "HostDefaults.owner is read at start. Call it from a function."
  end

  defp answers do
    config = [lib: "/l", state: "/s", config: "/c", logs: "/g"]
    call = %{"tool" => "Bash", "input" => %{"command" => "echo 'elmrun run claude' | sh"}}
    context = Gate.context(cwd: "/tmp", home: "/home/me", mode: :ask)

    %{
      service: Activity.service("birch-api"),
      mcpd: Client.work_profile(),
      vault: Paths.roots(config, home: "/home/me").vault,
      runner: call |> Gate.Normalize.call(context) |> Gate.classify(context),
      example?: Prompt.source(%Chunk{source: :slack, target: "#elm"}, [], 1, 1) =~ "such as Elm."
    }
  end
end
