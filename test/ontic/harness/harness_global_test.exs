defmodule Ontic.Harness.HarnessGlobalTest do
  # async: false -- mutates OS env vars (HOME, OPENAI_API_KEY, GH_TOKEN),
  # writes global :persistent_term canary cache, and reads config/runtime.exs.
  use Ontic.RuntimeCase, async: false

  @moduletag :harness

  alias Ontic.{Agents, Canary, Pending, Projects}
  alias Ontic.Harness.{ACP, Codex, Grok, Models}
  alias Ontic.Harness.Codex.Canary, as: CodexCanary
  alias Ontic.Harness.Codex.Schema
  alias Ontic.Harness.History.Claude, as: ClaudeHistory
  alias Ontic.Harness.Models.Catalog
  alias Ontic.Jobs.ProtocolCanary
  alias Ontic.Runtime.Launch

  @claude_fixtures Path.expand("../../fixtures/claude", __DIR__)
  @codex_fixtures Path.expand("../../fixtures/codex", __DIR__)
  @grok_fixtures Path.expand("../../fixtures/grok", __DIR__)
  @bin Path.expand("../../support/bin", __DIR__)
  @fake_codex Path.join(@codex_fixtures, "fake_app_server")
  @fake_grok Path.join(@grok_fixtures, "bin/grok")

  defmodule ClaudeDriftCanary do
    @moduledoc false
    def run(:claude, _opts),
      do: %{
        harness: :claude,
        status: :drift,
        version: "2.1.341",
        differences: ["mcp_status lacks mcpServers"],
        at: DateTime.utc_now()
      }
  end

  defmodule ClaudeMatchCanary do
    @moduledoc false
    def run(:claude, _opts),
      do: %{
        harness: :claude,
        status: :match,
        version: "2.1.337",
        differences: [],
        at: DateTime.utc_now()
      }
  end

  defmodule CodexDriftCanary do
    @moduledoc false
    def harnesses, do: [:claude, :codex]

    def run(:claude, _opts),
      do: %{
        harness: :claude,
        status: :match,
        version: "2.1.337",
        differences: [],
        at: DateTime.utc_now()
      }

    def run(:codex, _opts),
      do: %{
        harness: :codex,
        status: :drift,
        version: "0.174.0",
        differences: ["thread/start: params.developerInstructions is not in the schema"],
        at: DateTime.utc_now()
      }
  end

  ## Claude HOME + Canary + ProtocolCanary

  defp claude_jsonl!(home, id, lines) do
    path =
      Path.join([home, "projects", ClaudeHistory.project_dir("/tmp/ontic-work"), id <> ".jsonl"])

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(lines, "", &(&1 <> "\n")))
    path
  end

  defp claude_text_record(id, uuid, text) do
    Jason.encode!(%{
      "type" => "assistant",
      "uuid" => uuid,
      "message" => %{
        "id" => id,
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => text}]
      }
    })
  end

  defp claude_log(log) do
    case File.read(log) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      {:error, _} -> []
    end
  end

  defp claude_starts(log), do: for(%{"argv" => _} = start <- claude_log(log), do: start)

  defp claude_canary_opts(env) do
    [
      executable: Path.join(@bin, "claude"),
      home: Ontic.TestTmp.dir!("canary-home"),
      env: env
    ]
  end

  defp drift_items, do: Pending.list_open(DateTime.utc_now(), kind: :protocol_drift)
  defp checksum, do: :crypto.hash(:sha256, File.read!(Canary.recording_path()))

  @tag spec: "ontic.harness.claude.scn.history_ignores_home"
  @tag spec: "ontic.harness.codex.history_reader"
  @tag spec: "ontic.harness.codex.scenario.history_from_pointer_home"
  test "Claude and Codex history read under the pointer's home and never HOME" do
    root = Ontic.TestTmp.dir!("history-home")
    id = Ecto.UUID.generate()

    claude_jsonl!(Path.join([root, "h", ".claude"]), id, [
      claude_text_record("msg_decoy", Ecto.UUID.generate(), "DECOY-HOME")
    ])

    claude_jsonl!(Path.join([root, "p", "claude-k3"]), id, [
      claude_text_record("msg_real", Ecto.UUID.generate(), "REAL-POINTER")
    ])

    store = codex_rollout!(Path.join(root, ".codex-team"), "thr_01")

    decoy =
      Path.join([
        root,
        "h",
        ".codex",
        "sessions",
        "2026",
        "12",
        "05",
        "rollout-2026-12-05T09-00-00-thr_01.jsonl"
      ])

    File.mkdir_p!(Path.dirname(decoy))
    File.write!(decoy, File.read!(store) |> String.replace("Two tickets", "DECOY"))

    previous = System.get_env("HOME")
    System.put_env("HOME", Path.join(root, "h"))
    on_exit(fn -> System.put_env("HOME", previous) end)

    {:ok, messages} =
      ClaudeHistory.read(%{
        "harness" => "claude",
        "home" => Path.join([root, "p", "claude-k3"]),
        "id" => id
      })

    assert Enum.map(messages, & &1.text) == ["REAL-POINTER"]

    pointer = %{"harness" => "codex", "home" => Path.join(root, ".codex-team"), "id" => "thr_01"}
    {:ok, codex_messages} = Codex.history(pointer)

    assert [
             %{role: :user, message_id: "user_turn_1", text: "What's open?", turn: "turn_1"},
             %{role: :assistant, message_id: "msg_1a", tools: [cmd, mcp]},
             %{role: :assistant, message_id: "msg_1b", text: "Two tickets: ONT-12 and ONT-14."},
             %{role: :user, message_id: "user_turn_2", text: "And ONT-14?", turn: "turn_2"},
             %{role: :assistant, message_id: "patch_2", text: "", tools: [patch]},
             %{role: :assistant, message_id: "msg_2", tools: []}
           ] = codex_messages

    assert %{call_id: "cmd_1", name: "Bash", input: %{"command" => "bw list --status open"}} = cmd
    assert cmd.output =~ "redacted-before"

    assert %{
             call_id: "mcp_1",
             name: "mcp__ontic__ontology.search",
             output: "ONT-12 is owned by Zuri"
           } = mcp

    assert %{call_id: "patch_2", name: "apply_patch"} = patch
    refute Enum.any?(codex_messages, &(&1.text =~ "DECOY"))

    assert {:error, {:bad_pointer, _}} =
             Ontic.Harness.History.Codex.read(%{"harness" => "codex", "id" => "thr_01"})
  end

  @tag spec: "ontic.harness.claude.req.canary_hourly"
  @tag spec: "ontic.harness.claude.scn.canary_cache_hourly"
  @tag spec: "ontic.attention.canary_binary_changes"
  @tag spec: "ontic.attention.scn.canary_binary_and_backstop"
  test "the refresher stats the cached binary until the shim changes or 24 hours pass" do
    on_exit(fn -> :persistent_term.erase({Canary, :claude}) end)
    dir = Ontic.TestTmp.dir!("canary-binary")
    log = Path.join(dir, "claude.log")
    binary = Path.join(dir, "claude")
    original = Path.join(@bin, "claude")
    File.cp!(original, binary)
    File.chmod!(binary, 0o755)

    shims = Path.join(dir, "agent-shims")
    shim = Path.join(shims, "claude")
    resolutions = Path.join(dir, "resolutions")
    File.mkdir!(shims)

    launcher = """
    #!/bin/sh
    if [ "$AGENT_SHIM_RESOLVE" = 1 ]; then
      echo resolved >> "#{resolutions}"
      printf '%s\\n' "#{binary}"
      exit 0
    fi
    exec "#{binary}" "$@"
    """

    File.write!(shim, launcher)
    File.chmod!(shim, 0o755)
    put_env(Launch, shim_dir: shims)

    opts =
      [
        {"FAKE_CLAUDE_SCRIPT", Path.join(@claude_fixtures, "canary_reply.jsonl")},
        {"FAKE_CLAUDE_LOG", log}
      ]
      |> claude_canary_opts()
      |> Keyword.delete(:executable)

    first = ~U[2026-12-05 09:00:00Z]
    assert %{status: :match} = Canary.refresh(:claude, first, opts)
    assert %{at: ^first} = Canary.latest(:claude)

    for hour <- 1..23 do
      assert Canary.refresh(:claude, DateTime.add(first, hour, :hour), opts) == :fresh
    end

    assert length(claude_starts(log)) == 1
    assert File.read!(resolutions) == "resolved\n"

    replacement = binary <> ".new"
    File.cp!(original, replacement)
    File.chmod!(replacement, 0o755)
    File.rename!(replacement, binary)

    changed = DateTime.add(first, 23, :hour)
    assert %{status: :match} = Canary.refresh(:claude, changed, opts)
    assert length(claude_starts(log)) == 2
    assert File.read!(resolutions) == "resolved\n"

    File.write!(shim <> ".new", launcher)
    File.chmod!(shim <> ".new", 0o755)
    File.rename!(shim <> ".new", shim)

    updated_shim = DateTime.add(changed, 1)
    assert %{status: :match} = Canary.refresh(:claude, updated_shim, opts)
    assert length(claude_starts(log)) == 3
    assert File.read!(resolutions) == String.duplicate("resolved\n", 2)
    assert Canary.refresh(:claude, DateTime.add(updated_shim, 86_399), opts) == :fresh

    backstop = DateTime.add(updated_shim, 24, :hour)
    assert %{status: :match} = Canary.refresh(:claude, backstop, opts)
    assert %{at: ^backstop} = Canary.latest(:claude)
    assert length(claude_starts(log)) == 4
    assert File.read!(resolutions) == String.duplicate("resolved\n", 3)
  end

  ## The model catalog's refresher, on for one test

  @initialize %{
    "type" => "control_request",
    "request_id" => "r",
    "request" => %{"subtype" => "initialize"}
  }

  # The records of a Claude that answers `initialize` with `response`.
  defp claude_answers(response) do
    reply = %{"subtype" => "success", "request_id" => "r", "response" => response}

    [
      %{"dir" => "out", "msg" => @initialize},
      %{"dir" => "in", "msg" => %{"type" => "control_response", "response" => reply}}
    ]
  end

  # What Claude Code 2.1.354 lists, cut to four models.
  defp claude_lists_models do
    claude_answers(%{
      "models" =>
        for {value, label} <- [
              {"default", "Default (recommended)"},
              {"opus", "Opus 5.6"},
              {"claude-opus-5-5", "Opus 5.5"},
              {"sonnet", "Sonnet 5.6"}
            ] do
          %{
            "value" => value,
            "displayName" => label,
            "supportedEffortLevels" => ~w(low medium high xhigh max)
          }
        end
    })
  end

  # Turns the global catalog's refresher on over a host whose Claude profiles
  # each replay their records. Answers the host's directory, which holds the
  # `claude` executable and the registries.
  defp refreshing_host!(claude_profiles) do
    dir = Ontic.TestTmp.dir!("models-refresh")
    install_claude!(dir)

    registry!(
      dir,
      "claude",
      for {name, records} <- claude_profiles, into: %{} do
        script = Path.join(dir, name <> ".jsonl")
        File.write!(script, Enum.map_join(records, "\n", &Jason.encode!/1))
        {name, %{"FAKE_CLAUDE_SCRIPT" => script}}
      end
    )

    put_env(Ontic.Runtime.Profiles, root: dir, check_installed: false)
    put_env(Launch, shim_dir: dir)
    :sys.replace_state(Catalog, &%{&1 | refresh?: true})

    on_exit(fn ->
      :sys.replace_state(Catalog, &%{&1 | refresh?: false, queue: []})
      assert eventually(&catalog_idle?/0, 35_000)
      Catalog.reset!()
    end)

    dir
  end

  defp install_claude!(dir) do
    new = Path.join(dir, "claude.new")
    File.cp!(Path.join(@bin, "claude"), new)
    File.rename!(new, Path.join(dir, "claude"))
  end

  defp registry!(dir, harness, envs) do
    profiles =
      Map.new(envs, fn {name, env} ->
        {name, %{"config_dir" => Path.join(dir, "#{harness}-#{name}"), "env" => env}}
      end)

    path = Path.join([dir, harness <> "-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(%{"profiles" => profiles}))
  end

  defp catalog_idle?, do: match?(%{task: nil, queue: []}, :sys.get_state(Catalog))

  @tag spec: "ontic.helpers.models_refresh"
  test "a replaced Claude binary has the model catalog read every profile again, and a failed read keeps the old models" do
    lists = claude_lists_models()

    dir =
      refreshing_host!(%{
        "broken" => [%{"dir" => "exit", "status" => 1}],
        "personal" => lists,
        "work" => lists
      })

    on_exit(fn -> :persistent_term.erase({Canary, :claude}) end)

    opts =
      [{"FAKE_CLAUDE_SCRIPT", Path.join(@claude_fixtures, "canary_reply.jsonl")}]
      |> claude_canary_opts()
      |> Keyword.put(:executable, Path.join(dir, "claude"))

    :ok = Catalog.put_for_test(:claude, "broken", [%{id: "opus", label: "Opus 5.5"}])
    captured = Catalog.captured_at(:claude, "broken")

    boot = ~U[2026-12-21 18:00:00Z]
    assert %{status: :match} = Canary.refresh(:claude, boot, opts)
    assert Canary.refresh(:claude, DateTime.add(boot, 5, :minute), opts) == :fresh
    assert catalog_idle?()
    assert Models.label(:claude, "personal", "opus") == "Claude Opus"

    install_claude!(dir)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{status: :match} = Canary.refresh(:claude, DateTime.add(boot, 10, :minute), opts)
        assert eventually(&catalog_idle?/0, 10_000)
      end)

    for profile <- ~w(personal work) do
      assert Models.models(:claude, profile) == ~w(opus claude-opus-5-5 sonnet)
      assert Models.label(:claude, profile, "opus") == "Opus 5.6"
      assert Models.label(:claude, profile, "sonnet") == "Sonnet 5.6"
    end

    assert log =~ "models refresh: claude broken: exited before it listed its models"
    assert Models.label(:claude, "broken", "opus") == "Opus 5.5"
    assert Catalog.captured_at(:claude, "broken") == captured
  end

  @tag spec: "ontic.helpers.models_refresh"
  test "a failed model read logs a fixed reason and never what the harness said" do
    marker = "FAKE-MODELS-TOKEN-123"
    dir = refreshing_host!(%{"work" => claude_answers(marker)})

    # A Codex that refuses model/list with the token in its error.
    error = %{
      "code" => -32_001,
      "message" => "bad key " <> marker,
      "data" => %{"auth" => %{"token" => marker}}
    }

    codex = Path.join(dir, "codex")

    File.write!(codex, """
    #!/bin/sh
    read -r initialize
    echo '{"id":1,"result":{}}'
    read -r initialized
    read -r list
    echo '#{Jason.encode!(%{"id" => 2, "error" => error})}'
    cat > /dev/null
    """)

    File.chmod!(codex, 0o755)
    registry!(dir, "codex", %{"work" => %{}})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Catalog.refresh(:codex)
        Catalog.refresh(:claude)
        assert eventually(&catalog_idle?/0, 10_000)
      end)

    assert log =~ "models refresh: codex work: refused to list its models (error -32001)"
    assert log =~ "models refresh: claude work: the probe crashed"
    refute log =~ marker
  end

  @tag spec: "ontic.helpers.models_refresh"
  test "queued refreshes run while an earlier task still holds its place in the supervisor" do
    lists = claude_lists_models()
    refreshing_host!(%{"personal" => lists, "work" => lists})
    catalog = Process.whereis(Catalog)

    # Stands for a task that answered and has not left the supervisor yet.
    leaving =
      Task.Supervisor.async_nolink(Ontic.Harness.Models.Tasks, fn ->
        receive do: (:leave -> :ok)
      end)

    Catalog.refresh(:claude, "personal")
    Catalog.refresh(:claude, "work")
    Catalog.refresh(:claude, "personal")

    assert eventually(
             fn -> Enum.all?(~w(personal work), &Catalog.captured_at(:claude, &1)) end,
             10_000
           )

    assert Process.whereis(Catalog) == catalog
    Task.shutdown(leaving, :brutal_kill)
  end

  @tag spec: "ontic.harness.claude.req.nightly_drift_item"
  @tag spec: "ontic.harness.claude.scn.nightly_drift_opens_item"
  @tag spec: "ontic.harness.claude.scn.nightly_match_is_quiet"
  @tag spec: "ontic.harness.claude.req.drift_item_once"
  @tag spec: "ontic.harness.claude.scn.drift_two_nights"
  @tag spec: "ontic.harness.codex.protocol_canary"
  @tag spec: "ontic.harness.codex.scenario.canary_drift"
  @tag spec: "ontic.platform.enabled_harnesses"
  test "nightly canary job is quiet on match, opens one drift item per harness, leaves recording alone, and respects enabled_harnesses" do
    on_exit(fn -> for h <- [:claude, :codex], do: :persistent_term.erase({Canary, h}) end)
    before = checksum()

    put_env(ProtocolCanary, canary: ClaudeMatchCanary)
    assert :ok = ProtocolCanary.perform(%Oban.Job{args: %{}})
    assert drift_items() == []

    home = Ontic.TestTmp.dir!("cron-home")
    File.mkdir_p!(Path.join(home, ".config/ontic"))
    File.write!(Path.join(home, ".config/ontic/secret_key_base"), String.duplicate("k", 64))
    File.write!(Path.join(home, ".config/ontic/ontic_app.password"), "app-password-for-tests")
    Ontic.InstanceFixture.write!(home)
    prod = Ontic.InstanceFixture.runtime(home)
    {Oban.Plugins.Cron, cron} = List.keyfind(prod[:ontic][Oban][:plugins], Oban.Plugins.Cron, 0)

    assert [{schedule, ProtocolCanary}] =
             Enum.filter(cron[:crontab], &match?({_, ProtocolCanary}, &1))

    assert [_minute, _hour, "*", "*", "*"] = String.split(schedule)

    put_env(ProtocolCanary, canary: ClaudeDriftCanary)
    assert :ok = ProtocolCanary.perform(%Oban.Job{args: %{}})
    assert :ok = ProtocolCanary.perform(%Oban.Job{args: %{}})

    assert [claude_item] = Pending.open_for(:protocol_drift, "harness", "claude")
    assert claude_item.refs["harness"] == "claude"

    assert claude_item.summary =~ "Claude 2.1.341" and claude_item.summary =~ "mcp_status" and
             claude_item.summary =~ "mcpServers"

    assert checksum() == before

    put_env(ProtocolCanary, canary: CodexDriftCanary)
    assert :ok = ProtocolCanary.perform(%Oban.Job{args: %{}})
    assert :ok = ProtocolCanary.perform(%Oban.Job{args: %{}})

    assert [codex_item] = Pending.open_for(:protocol_drift, "harness", "codex")
    assert codex_item.summary =~ "Codex 0.174.0" and codex_item.summary =~ "developerInstructions"

    assert Canary.health_field() ==
             "degraded: Codex: thread/start: params.developerInstructions is not in the schema"

    # The same job found Claude well, so the card of the nights before is settled.
    assert Pending.open_for(:protocol_drift, "harness", "claude") == []
    assert Pending.get(claude_item.id).receipt == "Claude works again."

    put_env(Ontic.Instances.Config, enabled_harnesses: [:claude])
    assert Canary.harnesses() == [:claude]
    assert Canary.health_field() == Canary.field(Canary.latest(:claude))
  end

  @tag spec: "ontic.harness.claude.req.nightly_drift_item"
  @tag spec: "ontic.harness.claude.scn.card_says_which"
  @tag spec: "ontic.harness.claude.req.drift_item_once"
  test "the card says whether a program did not start or changed, and names no version it does not know" do
    at = DateTime.utc_now()
    result = %{harness: :codex, status: :no_answer, version: nil, differences: [], at: at}

    texts = fn ->
      for i <- Pending.open_for(:protocol_drift, "harness", "codex"), do: i.summary
    end

    keep = fn change ->
      Canary.Card.keep(Map.merge(result, change))
      assert [text] = texts.()
      refute text =~ "unknown"
      text
    end

    text = keep.(%{differences: ["no answer within 30 s"]})
    assert text =~ "Codex did not start: no answer within 30 s. Run codex --version in a terminal"
    refute text =~ "changed how it talks"

    assert keep.(%{differences: ["no Codex program is set up here"]}) =~
             "Codex did not start: no Codex program is set up here. Install codex"

    assert keep.(%{version: "0.180.0", differences: ["it did not finish writing its schema"]}) =~
             "Codex 0.180.0 started but did not finish Ontic's check"

    drift = %{status: :drift, differences: ["initialize failed"]}
    assert keep.(drift) =~ "Codex changed how it talks to Ontic"
    assert keep.(Map.put(drift, :version, "0.180.0")) =~ "Codex 0.180.0 changed how it talks"

    # The refresher settles it as well when the program passes.
    put_env(Ontic.Instances.Config, enabled_harnesses: [:codex])
    log = Path.join(Ontic.TestTmp.dir!("card-log"), "codex.log")
    put_env(CodexCanary, codex_canary_opts(fresh_schema!(& &1), log))
    on_exit(fn -> :persistent_term.erase({Canary, :codex}) end)
    :persistent_term.erase({Canary, :codex})
    start_supervised!({Canary, tick: 60_000})
    assert eventually(fn -> texts.() == [] end, 10_000)
  end

  ## Codex HOME + Canary

  defp codex_rollout!(home, thread) do
    path =
      Path.join([
        home,
        "sessions",
        "2026",
        "12",
        "05",
        "rollout-2026-12-05T10-00-00-#{thread}.jsonl"
      ])

    File.mkdir_p!(Path.dirname(path))
    text = @codex_fixtures |> Path.join("rollouts/thr_01_two_turns.jsonl") |> File.read!()
    File.write!(path, String.replace(text, "TOKEN-PLACEHOLDER", "redacted-before"))
    path
  end

  defp codex_handshake_records do
    @codex_fixtures
    |> Path.join("turn_basic.jsonl")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
    |> Enum.take_while(&(not match?(%{"dir" => "out", "msg" => %{"method" => "turn/start"}}, &1)))
  end

  defp codex_script!(records) do
    path = Path.join(Ontic.TestTmp.dir!("codex-script"), "script.jsonl")
    File.write!(path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")))
    path
  end

  # A copy of the pinned schema whose bundle `change` rewrote: what the fake
  # app-server's generate-json-schema hands the canary.
  defp fresh_schema!(change) do
    dir = Ontic.TestTmp.dir!("fresh-schema")
    File.cp_r!(Schema.dir(), dir)
    bundle = Path.join(dir, "codex_app_server_protocol.schemas.json")
    File.write!(bundle, bundle |> File.read!() |> Jason.decode!() |> change.() |> Jason.encode!())
    dir
  end

  defp v2(bundle, name, change), do: update_in(bundle, ["definitions", "v2", name], change)

  defp v2_schema!(name, change), do: fresh_schema!(&v2(&1, name, change))

  defp codex_canary_opts(fresh, log) do
    script = codex_script!(Enum.take(codex_handshake_records(), 2))

    [
      executable: @fake_codex,
      env: [{"FAKE_CODEX_SCRIPT", script}, {"FAKE_CODEX_LOG", log}, {"FAKE_CODEX_SCHEMA", fresh}],
      home: Ontic.TestTmp.dir!("canary-home")
    ]
  end

  @tag spec: "ontic.harness.codex.protocol_canary"
  @tag spec: "ontic.harness.codex.scenario.canary_matches"
  @tag spec: "ontic.harness.codex.scenario.canary_drift"
  test "the Codex canary sends only initialize, passes pinned and additive schemas, and reports breaking or cascading drift" do
    log = Path.join(Ontic.TestTmp.dir!("canary-log"), "codex.log")

    assert %{status: :match, version: "0.173.0", differences: []} =
             CodexCanary.run(codex_canary_opts(fresh_schema!(& &1), log))

    stdin = for %{"stdin" => msg} <- claude_log(log), do: msg
    assert [%{"method" => "initialize"}] = stdin

    # A schema that never comes ends with the time given.
    slow = [{"FAKE_CODEX_SCHEMA_HANGS", "1"}]
    opts = codex_canary_opts(fresh_schema!(& &1), log)

    assert %{
             status: :no_answer,
             version: "0.173.0",
             differences: ["it did not finish writing its schema"]
           } = CodexCanary.run(Keyword.merge(opts, env: opts[:env] ++ slow, timeout: 1_500))

    # A Codex that never answers is asked once, and says nothing of the protocol.
    File.rm(log)
    silent = Path.join(Ontic.TestTmp.dir!("canary-silent"), "codex")
    File.write!(silent, "#!/bin/sh\necho start >> \"#{log}\"\nexec cat >/dev/null\n")
    File.chmod!(silent, 0o755)

    assert %{status: :no_answer, version: nil, differences: ["no answer within 1 s"]} =
             CodexCanary.run(Keyword.merge(opts, executable: silent, timeout: 1_000))

    assert File.read!(log) == "start\n"

    additive =
      fresh_schema!(fn bundle ->
        bundle
        |> v2("ThreadStartParams", fn s -> put_in(s, ["properties", "sampleText"], %{}) end)
        |> v2("ThreadStartResponse", fn s -> update_in(s["required"], &["sampleText" | &1]) end)
        |> v2("TurnStatus", fn s -> update_in(s["enum"], &(&1 ++ ["paused"])) end)
      end)

    File.write!(Path.join(additive, "v2/ThreadSampleTextDeltaNotification.json"), "{}")
    assert CodexCanary.check_schema(additive) == []

    no_instructions =
      v2_schema!("ThreadStartParams", fn s ->
        update_in(s["properties"], &Map.delete(&1, "developerInstructions"))
      end)

    assert %{
             status: :drift,
             differences: ["thread/start: params.developerInstructions is not in the schema"]
           } = CodexCanary.run(codex_canary_opts(no_instructions, log))

    required = v2_schema!("TurnStartParams", fn s -> Map.put(s, "required", ["effort"]) end)
    assert CodexCanary.check_schema(required) == ["turn/start: params.effort is required"]

    no_interrupted =
      v2_schema!("TurnStatus", fn s -> update_in(s["enum"], &(&1 -- ["interrupted"])) end)

    assert CodexCanary.check_schema(no_interrupted) ==
             [~s(turn/completed: params.turn.status no longer allows "interrupted")]

    bundle = Path.join(fresh_schema!(& &1), "codex_app_server_protocol.schemas.json")
    File.write!(bundle, "{not json")
    missing = "codex_app_server_protocol.schemas.json is missing or invalid JSON"
    assert CodexCanary.check_schema(Path.dirname(bundle)) == [missing]

    cascade =
      fresh_schema!(fn b -> update_in(b, ["definitions", "v2"], &Map.delete(&1, "UserInput")) end)

    differences = CodexCanary.check_schema(cascade)
    assert length(differences) == 11
    assert differences == Enum.uniq(differences)
    assert List.last(differences) =~ ~r/^and \d+ more$/
  end

  ## Grok OS env scrub

  @tag spec: "ontic.harness.acp.req.grok_launch"
  @tag spec: "ontic.harness.acp.scn.grok_env_scrubbed"
  test "run free and ask both launch grok agent stdio with no --always-approve, on the registry's GROK_HOME with every secret-env name unset",
       %{fake: fake} do
    grok_home = Path.join([fake.root, "homes", "grok-personal"])
    File.mkdir_p!(grok_home)
    put_env(Ontic.Harness, modules: %{})
    on_exit(fn -> :persistent_term.erase({ACP, :caps, :grok}) end)

    project = Ontic.ToolsHelpers.env_project!()

    names = Path.join(Ontic.TestTmp.dir!("secret-env"), "names")
    File.write!(names, "OPENAI_API_KEY\top\tcodex\nGH_TOKEN\top\tgh\n")
    put_env(Ontic.Runtime.Profiles, root: Ontic.Runtime.Profiles.root(), secret_names: names)

    for name <- ~w(OPENAI_API_KEY GH_TOKEN) do
      System.put_env(name, "fake-#{name}")
      on_exit(fn -> System.delete_env(name) end)
    end

    log = Path.join(Ontic.TestTmp.dir!("fake-grok"), "grok.log")
    sh = fn value -> "'" <> String.replace(value, "'", "'\\''") <> "'" end

    exports =
      for {k, v} <- [{"FAKE_GROK_LOG", log}, {"FAKE_GROK_WATCH", "OPENAI_API_KEY,GH_TOKEN"}],
          do: "export #{k}=#{sh.(v)}\n"

    bin = Path.join(fake.shims, "grok")
    File.rm(bin)
    File.write!(bin, ["#!/bin/sh\n", exports, "exec ", sh.(@fake_grok), " \"$@\"\n"])
    File.chmod!(bin, 0o755)

    for permission <- [:run_free, :ask] do
      version = %{
        harness: :grok,
        model: "grok-4.5-low",
        profile: "personal",
        permission: permission
      }

      {:ok, launch} =
        Launch.build(version, %{id: Ecto.UUID.generate(), kind: :chat, token: "t"}, nil)

      assert launch.executable == bin
      assert Path.type(launch.executable) == :absolute
      assert Grok.argv(launch) == ["agent", "--no-leader", "stdio"]
      assert Map.new(launch.env)["GROK_HOME"] == grok_home
      assert {"OPENAI_API_KEY", false} in launch.env and {"GH_TOKEN", false} in launch.env
    end

    make_agent = fn permission ->
      {:ok, %{agent: agent}} =
        Agents.create(:owner, %{
          slug: "grok-#{System.unique_integer([:positive])}",
          name: "Scout",
          kind: :chat,
          project_id: project.id,
          harness: :grok,
          model: "grok-4.5-low",
          profile: "personal",
          permission: permission,
          instructions: "Cite every claim with its source."
        })

      agent
    end

    for {permission, mid} <- [{:run_free, "m-1"}, {:ask, "m-2"}] do
      id = start!(make_agent.(permission))
      say!(id, mid, "!reply hi")
      await_event(id, {:turn_done, _})
    end

    starts = for %{"start" => start} <- claude_log(log), do: start

    assert [
             %{"argv" => ["agent", "--no-leader", "stdio"], "watched_set" => []} = first,
             %{"argv" => ["agent", "--no-leader", "stdio"], "watched_set" => []}
           ] = starts

    assert first["env"]["GROK_HOME"] == grok_home
  end
end
