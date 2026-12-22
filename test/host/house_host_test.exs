defmodule Ontic.Host.HouseHostTest do
  # Ontic's own model on homebox, through the agent shims and the real
  # personal profiles, with one small model call each: Claude Haiku with
  # every tool, MCP server, setting file and hook off, and Codex exec with
  # the flags the installed codex lists. Nothing is written under either
  # profile's home; the runner's folder is a tmp state dir.
  use Ontic.DataCase, async: false

  alias Ontic.House.Runner
  alias Ontic.Runtime.{Launch, Profiles}

  @moduletag :host
  @moduletag timeout: 300_000

  @system ~s(You name chat threads. Answer with JSON only: {"title": "...", "description": "..."}.)
  @prompt "Owner: Help me plan a trip to Lisbon in March with two kids, on a budget."

  setup do
    real = Ontic.TestTripwire.real_home()
    state = Ontic.TestTmp.dir!("house-state")
    paths = Ontic.Env.fetch!(Ontic.Paths)

    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(paths, :state, state))
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: registries!(real))
    Ontic.TestEnv.put(Runner, home: real)

    Ontic.TestEnv.put(
      Launch,
      Keyword.put(
        Ontic.Env.get(Launch, []),
        :shim_dir,
        Ontic.TestHost.shim_dir()
      )
    )

    %{state: state}
  end

  # A tmp copy of the real Claude and Codex registries, each profile's home
  # read against the real home, since HOME is a tmp dir here.
  defp registries!(real) do
    root = Ontic.TestTmp.dir!("house-registries")

    for name <- ~w(claude-profiles codex-profiles) do
      config = real |> Path.join(".config/#{name}/config.json") |> File.read!() |> Jason.decode!()

      profiles =
        Map.new(config["profiles"], fn {profile, entry} ->
          {profile, Map.update!(entry, "config_dir", &Ontic.Paths.expand_home(&1, real))}
        end)

      File.mkdir_p!(Path.join(root, name))

      File.write!(
        Path.join([root, name, "config.json"]),
        Jason.encode!(%{config | "profiles" => profiles})
      )
    end

    root
  end

  defp sessions(home),
    do: MapSet.new(Path.wildcard(Path.join([home, "projects", "*house*", "*.jsonl"])))

  @tag spec: "ontic.house.req.lean_runner"
  test "Claude Haiku answers with under 2,000 input tokens, its login intact, no session file and no hook" do
    real = Ontic.TestTripwire.real_home()
    pick = %{harness: :claude, model: "haiku", profile: "personal"}
    {:ok, profile} = Profiles.fetch(:claude, "personal")
    before = sessions(profile.home)

    # --setting-sources "" keeps the login: the answer comes back.
    assert {:ok, %{text: text, usage: usage}} = Runner.run(pick, @system, @prompt)
    assert {:ok, %{"title" => title}} = Jason.decode(text)
    assert title =~ ~r/Lisbon/i

    input =
      Enum.sum(
        for key <- ~w(input_tokens cache_creation_input_tokens cache_read_input_tokens),
            do: usage[key] || 0
      )

    assert input in 1..1_999, "the system prompt was not replaced: #{input} input tokens"
    assert sessions(profile.home) == before

    # The same argv, streamed, shows every hook it fires; it fires none.
    {:ok, exe} = Launch.executable(:claude)

    argv =
      pick
      |> Runner.argv(@system, nil)
      |> Enum.flat_map(fn
        "json" -> ["stream-json", "--verbose"]
        arg -> [arg]
      end)

    {:ok, _pid, os_pid} =
      :exec.run([exe | argv], [
        :stdin,
        :stdout,
        :monitor,
        {:cd, Ontic.TestTmp.dir!("house-hooks")},
        {:env, [{"HOME", real} | Profiles.process_env(:claude, profile)]}
      ])

    :exec.send(os_pid, @prompt)
    :exec.send(os_pid, :eof)
    lines = collect(os_pid, "") |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    assert Enum.any?(lines, &(&1["type"] == "result" and &1["is_error"] == false))
    refute Enum.any?(lines, &(&1["type"] == "system" and &1["subtype"] =~ "hook"))
    assert sessions(profile.home) == before
  end

  @tag spec: "ontic.house.req.lean_runner"
  test "Codex exec answers with the flags the installed codex lists, read-only and ephemeral" do
    {:ok, exe} = Launch.executable(:codex)
    {help, 0} = System.cmd(exe, ["exec", "--help"], stderr_to_stdout: true)

    for flag <- ~w(--ephemeral --skip-git-repo-check --sandbox --output-last-message --model),
        do: assert(help =~ flag, "codex exec has no #{flag}")

    model =
      Enum.find(Ontic.Harness.Models.models(:codex, "personal"), &(&1 =~ "luna")) ||
        "gpt-5.6-luna"

    pick = %{harness: :codex, model: model, profile: "personal"}

    assert {:ok, %{text: text}} = Runner.run(pick, @system, @prompt)
    assert {:ok, %{"title" => _title}} = Jason.decode(text)
  end

  defp collect(os_pid, acc) do
    receive do
      {:stdout, ^os_pid, chunk} -> collect(os_pid, acc <> chunk)
      {:DOWN, ^os_pid, :process, _pid, _reason} -> acc
    after
      60_000 -> acc
    end
  end
end
