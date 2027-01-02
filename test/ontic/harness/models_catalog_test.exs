defmodule Ontic.Harness.ModelsCatalogTest do
  # The models each harness profile offers: what the harnesses report,
  # recorded by the MODELS1 probes, and how Ontic.Harness.Models reads it.
  use Ontic.DataCase, async: true

  @moduletag :harness

  alias Ontic.Harness.{ACP, Claude, Codex, Models}
  alias Ontic.Harness.Models.{Catalog, Refresh}

  @claude "test/fixtures/claude"
  @codex "test/fixtures/codex"

  defp records(path), do: path |> File.stream!() |> Enum.map(&Jason.decode!/1)

  defp claude_reply(name) do
    [reply] =
      for %{"dir" => "in", "msg" => %{"type" => "control_response"} = msg} <-
            records(Path.join(@claude, name)),
          do: msg["response"]["response"]

    reply
  end

  defp codex_models(name) do
    for %{"dir" => "in", "msg" => %{"result" => %{"data" => [%{"model" => _} | _] = data}}} <-
          records(Path.join(@codex, name)),
        model <- data,
        do: model
  end

  @tag spec: "ontic.harness.claude.req.models_catalog"
  test "Claude's initialize lists Mythos on work as older versions, without the default alias" do
    entries = Claude.model_entries(claude_reply("probe_models_work.jsonl")["models"])
    ids = Enum.map(entries, & &1.id)

    refute "default" in ids
    assert Enum.take(ids, 4) == ~w(opus fable sonnet haiku)

    assert %{label: "Mythos 5.2", older?: true, fast?: true} =
             Enum.find(entries, &(&1.id == "claude-mythos-5-2"))

    assert %{label: "Opus 5.5", older?: false, efforts: ~w(low medium high xhigh max)} =
             Enum.find(entries, &(&1.id == "opus"))

    # Haiku 4.5 takes no effort level; Opus 4.6 takes no xhigh.
    assert %{efforts: []} = Enum.find(entries, &(&1.id == "claude-haiku-4-5-20251001"))
    assert %{efforts: ~w(low medium high max)} = Enum.find(entries, &(&1.id == "claude-opus-4-6"))

    # A model that can run fast offers the one tier, and it is no model's default.
    for entry <- entries do
      assert entry.tiers == if(entry.fast?, do: [%{id: "fast", name: "Fast"}], else: [])
      assert entry.default_tier == nil
    end

    refute Enum.find(entries, &(&1.id == "claude-haiku-4-5-20251001")).fast?
  end

  @tag spec: "ontic.harness.codex.req.models_catalog"
  @tag spec: "ontic.harness.codex.req.service_tier"
  test "Codex's model/list reads model ids, Ultra, and Fast, and serviceTier goes on thread start and every turn" do
    entries = Codex.model_entries(codex_models("probe_models_work.jsonl"))

    assert [%{id: "gpt-6.2-sol"} | _] = entries
    sol = hd(entries)
    assert sol.label == "GPT-6.2 Sol"
    assert sol.efforts == ~w(low medium high xhigh max ultra)
    assert sol.default_effort == "medium"
    assert sol.tiers == [%{id: "priority", name: "Fast"}]
    assert sol.fast?

    assert Enum.all?(
             Codex.model_entries(codex_models("probe_models_personal.jsonl")),
             &(&1.tiers == [])
           )

    base = %{cwd: "/tmp/w", model: "gpt-6.2-sol", instructions: nil, thread: "thr_1", skills: []}
    prompt = %{message_id: "m-1", text: "Hi", context: nil}

    assert %{"serviceTier" => "priority"} =
             Codex.thread_params(Map.put(base, :service_tier, "priority"))

    assert %{"serviceTier" => "priority"} =
             Codex.thread_params(Map.merge(base, %{resume_id: "thr_1", service_tier: "priority"}))

    assert %{"serviceTier" => "priority"} =
             Codex.turn_params(prompt, Map.put(base, :service_tier, "priority"))

    refute Map.has_key?(Codex.thread_params(Map.put(base, :service_tier, nil)), "serviceTier")
    refute Map.has_key?(Codex.turn_params(prompt, base), "serviceTier")
  end

  @tag spec: "ontic.harness.codex.req.daybreak"
  test "Codex's model/list says which models the login has Daybreak for, and only a thread with it on asks for it" do
    daybreak = &for(%{id: id, daybreak: program} <- &1, program, into: %{}, do: {id, program})
    entries = Codex.model_entries(codex_models("probe_models_work.jsonl"))

    assert %{"gpt-6-sol" => "daybreakBlue", "gpt-6-luna" => "daybreakBlue"} = daybreak.(entries)
    refute is_map_key(daybreak.(entries), "gpt-6.2-sol")
    assert daybreak.(Codex.model_entries(codex_models("probe_models_personal.jsonl"))) == %{}

    model = fn programs -> %{"model" => "gpt-6-sol", "availableAccessPrograms" => programs} end
    both = ~w(standard daybreakBlue daybreakRed)

    for {programs, expected} <- [
          {%{"cyber" => both, "daybreakAvailability" => "available"}, "daybreakRed"},
          {%{"cyber" => both, "daybreakAvailability" => "enrollmentRequired"}, nil},
          {%{"cyber" => ["standard"], "daybreakAvailability" => "available"}, nil},
          {nil, nil}
        ] do
      assert [%{daybreak: ^expected}] = Codex.model_entries([model.(programs)])
    end

    base = %{cwd: "/tmp/w", model: "gpt-6-sol", instructions: nil, thread: "thr_1", skills: []}
    prompt = %{message_id: "m-1", text: "Hi", context: nil}
    on = Map.put(base, :access_program, "daybreakBlue")

    assert %{"daybreakEnabled" => true} = Codex.thread_params(on)
    assert %{"cyberAccessProgram" => "daybreakBlue"} = Codex.turn_params(prompt, on)
    refute is_map_key(Codex.thread_params(base), "daybreakEnabled")
    refute is_map_key(Codex.turn_params(prompt, base), "cyberAccessProgram")
  end

  @tag spec: "ontic.helpers.models_catalog"
  test "a captured profile reads its catalog; one not captured yet falls back to the static list" do
    entries = Claude.model_entries(claude_reply("probe_models_work.jsonl")["models"])
    :ok = Catalog.put_for_test(:claude, "work", entries)

    assert "claude-mythos-5-2" in Models.models(:claude, "work")
    assert Models.label(:claude, "work", "fable") == "Fable 5.2"
    assert Models.efforts(:claude, "work", "claude-haiku-4-5-20251001") == []

    # Not captured: the static list, Fable included.
    assert Models.models(:claude, "personal") == ~w(opus fable sonnet haiku)
    assert Models.label("claude-opus-4-8") == "Claude Opus 4.8"
    assert Models.label("claude-mythos-5-2") == "Claude Mythos 5.2"

    # check/4 passes the catalog's models and the static ones, and the
    # effort must be one the picked model takes.
    assert {:ok, "claude-mythos-5-2", "high"} =
             Models.check(:claude, "work", "claude-mythos-5-2", "high")

    assert {:ok, "opus", nil} = Models.check(:claude, "personal", "opus", nil)

    assert {:error, "Haiku 4.5 takes no effort level. Pick Default."} =
             Models.check(:claude, "work", "claude-haiku-4-5-20251001", "high")

    assert {:error, _} = Models.check(:claude, "personal", "claude-mythos-5-2", nil)
  end

  @tag spec: "ontic.helpers.models_refresh"
  test "the refresher reads a profile with hooks off, since a real profile home fires SessionStart" do
    hooks =
      for %{"msg" => %{"subtype" => "hook_started", "hook_event" => event}} <-
            records(Path.join(@claude, "probe_models_work.jsonl")),
          do: event

    assert hooks != [] and Enum.all?(hooks, &(&1 == "SessionStart"))

    quiet = records(Path.join(@claude, "probe_models_nohooks.jsonl"))
    assert [%{"settings" => %{"disableAllHooks" => true}} | _] = quiet
    refute Enum.any?(quiet, &match?(%{"msg" => %{"subtype" => "hook_started"}}, &1))

    argv = Refresh.argv(:claude)
    assert ["--settings", settings] = Enum.drop_while(argv, &(&1 != "--settings"))
    assert Jason.decode!(settings) == %{"disableAllHooks" => true}
    assert "--no-session-persistence" in argv
    assert Refresh.argv(:codex) == ~w(app-server -c check_for_update_on_startup=false)
    assert {:error, _} = Refresh.probe({:grok, "personal"})
  end

  @tag spec: "ontic.harness.acp.req.models_catalog"
  @tag spec: "ontic.helpers.models_catalog"
  test "Default names the level it runs at: Codex's own, agy's current, Claude's profile setting, else unknown" do
    [sol | _] = Codex.model_entries(codex_models("probe_models_work.jsonl"))
    :ok = Catalog.put_for_test(:codex, "work", [sol])
    assert sol.default_effort in Models.levels()
    assert Models.default_effort(:codex, "work", sol.id) == sol.default_effort

    assert Models.effort_label(nil, sol.default_effort) ==
             "Default (#{Models.effort_label(sol.default_effort)})"

    agy = [
      %{"id" => "model", "options" => [%{"value" => "gemini-4-neon", "name" => "Gemini 4 Neon"}]},
      %{
        "id" => "thought_level",
        "currentValue" => "high",
        "options" => for(l <- ~w(low medium high xhigh), do: %{"value" => l, "name" => l})
      }
    ]

    assert [
             %{
               id: "gemini-4-neon",
               label: "Gemini 4 Neon",
               efforts: ~w(low medium high xhigh),
               default_effort: "high"
             }
           ] = ACP.model_entries(agy)

    # A resumed session reports the level it last ran at, not the default.
    assert [%{default_effort: nil}] = ACP.model_entries(agy, false)

    # A resume keeps the default the fresh session captured.
    :ok = Catalog.put(:antigravity, "work", ACP.model_entries(agy, true))

    :ok =
      Catalog.put(:antigravity, "work", ACP.model_entries(agy, false), keep_defaults: true)

    assert Models.default_effort(:antigravity, "work", "gemini-4-neon") == "high"

    registry = Ontic.TestTmp.dir!("claude-effort")
    home = Path.join(registry, "home-work")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "settings.json"), ~s({"effortLevel": "high"}))
    config = Path.join([registry, "claude-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(config))

    File.write!(
      config,
      Jason.encode!(%{
        "profiles" => %{
          "work" => %{"config_dir" => home},
          "bare" => %{"config_dir" => Path.join(registry, "home-bare")}
        }
      })
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: registry)
    entries = Claude.model_entries(claude_reply("probe_models_work.jsonl")["models"])

    :ok = Catalog.put(:claude, "work", entries)
    assert Models.default_effort(:claude, "work", "opus") == "high"

    assert Models.effort_label(nil, Models.default_effort(:claude, "work", "opus")) ==
             "Default (High)"

    # No effortLevel, or a profile Ontic never captured: Default stays plain.
    :ok = Catalog.put(:claude, "bare", entries)
    assert Models.default_effort(:claude, "bare", "opus") == nil
    assert Models.default_effort(:claude, "nobody", "opus") == nil
    assert Models.effort_label(nil, nil) == "Default"
    assert Models.effort_label("xhigh", "high") == "Extra high"
  end
end
