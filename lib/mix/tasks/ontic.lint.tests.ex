defmodule Mix.Tasks.Ontic.Lint.Tests do
  @shortdoc "Checks test async ratio, subsystem tags, process-scoped config, and fork hygiene"
  @moduledoc """
  Keeps Ontic's test suite fast, isolated, and partitioned by construction:

    * Every precommit `test/**/*_test.exs` (outside `test/lint/probes/`)
      declares one valid subsystem `@moduletag`, so any subsystem runs
      alone with `mix test --only <tag>` or `make test-only TAG=<tag>`.
    * Tier-tagged files (`:host`, `:concurrency`, `:e2e`) do not carry a
      subsystem tag, so targeted subsystem runs never pull in host or e2e
      tests.
    * At least 75% of precommit test files run `async: true`, and every
      `async: false` precommit file explains why with
      `# async: false -- <reason>`.
    * No precommit test file mutates global app env with
      `Application.put_env(:ontic, ...)` or `Application.delete_env(:ontic, ...)`;
      tests use `Ontic.TestEnv.put/2` (or `put_env/2`).
    * An `async: true` test on `ExUnit.Case` that calls `Ontic.TestEnv.put/2` also calls
      `Ontic.TestEnv.mark_async/0`. Without it the value is there for every test that runs at
      that moment. `Ontic.DataCase` and `OnticWeb.ConnCase` do it themselves.
    * No `async: true` test calls global `Ontic.DataCase.stop_sessions/0`
      (use `stop_sessions_for(owner)`).
    * No precommit test calls `Process.sleep/1` or `:timer.sleep/1`.
    * No precommit test shells out via `Ontic.Secrets.CLI` outside
      `:secrets`, `:ledger`, `:tools`, or `:backfill`, and none invokes
      `Ontic.Bw.CLI` outside `:bw`, `:workers`, `:tools`, `:web_pages`, or
      `:web_platform`.

      mix ontic.lint.tests [--root DIR] [--min-async PCT]

  `mix precommit` and `make gates` run this task.
  """
  use Mix.Task

  @subsystems ~w(
    lint ontology ledger domains projects repos agents context backfill evals
    runtime harness holds workers bw mcpd secrets look tools attention ops
    web_threads web_pages web_platform
  )a

  @secrets_cli_tags ~w(secrets ledger tools backfill)a
  @bw_cli_tags ~w(bw workers tools web_pages web_platform)a
  @default_min_async 75

  @doc "The valid subsystem `@moduletag` names."
  def subsystems, do: @subsystems

  @impl Mix.Task
  def run(args) do
    {opts, rest} =
      OptionParser.parse!(args, strict: [root: :string, min_async: :integer])

    if rest != [] do
      Mix.raise("ontic.lint.tests takes no paths, got: #{Enum.join(rest, " ")}; use --root DIR")
    end

    root = Keyword.get(opts, :root, File.cwd!())
    min_async = Keyword.get(opts, :min_async, @default_min_async)
    File.dir?(root) || Mix.raise("ontic.lint.tests: no such directory: #{root}")

    files =
      root
      |> Path.join("test/**/*_test.exs")
      |> Path.wildcard()
      |> Enum.map(&Path.relative_to(&1, root))
      |> Enum.reject(&String.starts_with?(&1, "test/lint/probes/"))
      |> Enum.sort()

    case files do
      [] ->
        Mix.shell().info("ontic.lint.tests: 0 test files, nothing to check")

      _ ->
        check_files(root, files, min_async)
    end
  end

  defp check_files(root, files, min_async) do
    parsed = Enum.map(files, &analyze(root, &1))
    precommit = Enum.reject(parsed, & &1.tier?)
    async_count = Enum.count(precommit, & &1.async?)
    total_precommit = length(precommit)

    ratio_findings =
      if total_precommit > 0 do
        pct = Float.round(async_count * 100.0 / total_precommit, 1)

        if pct < min_async do
          [
            "async ratio is #{pct}% (#{async_count}/#{total_precommit} precommit files), below the #{min_async}% floor"
          ]
        else
          []
        end
      else
        []
      end

    findings = Enum.flat_map(parsed, &file_findings/1) ++ ratio_findings

    case findings do
      [] ->
        pct =
          if total_precommit > 0,
            do: Float.round(async_count * 100.0 / total_precommit, 1),
            else: 100.0

        Mix.shell().info(
          "ontic.lint.tests: #{length(files)} test files (#{async_count}/#{total_precommit} precommit async = #{pct}%), all rules clean"
        )

      found ->
        Mix.raise("""
        ontic.lint.tests found #{length(found)} violation(s):
        #{Enum.map_join(found, "\n", &("  " <> &1))}
        """)
    end
  end

  defp analyze(root, rel) do
    text = root |> Path.join(rel) |> File.read!()
    code_lines = non_comment_lines(text)

    tier? =
      String.starts_with?(rel, ["test/host/", "test/e2e/", "test/concurrency/"]) or
        Regex.match?(~r/^  @moduletag\s+(?::(?:host|concurrency|e2e)\b|e2e:)/m, text)

    subsystem_tags =
      Regex.scan(~r/^  @moduletag\s+:([a-z_]+)\b/m, text, capture: :all_but_first)
      |> List.flatten()
      |> Enum.map(&String.to_atom/1)
      |> Enum.filter(&(&1 in @subsystems))
      |> Enum.uniq()

    async? = Regex.match?(~r/^  use\s+[^\n]*async:\s*true\b/m, text)
    sync_reason? = Regex.match?(~r/^  #\s*async:\s*false\s*--/m, text)

    %{
      file: rel,
      text: text,
      code_lines: code_lines,
      tier?: tier?,
      subsystem_tags: subsystem_tags,
      async?: async?,
      sync_reason?: sync_reason?
    }
  end

  defp file_findings(%{tier?: true} = info) do
    case info.subsystem_tags do
      [] ->
        []

      tags ->
        [
          "#{info.file}: tier-tagged file (:host/:concurrency/:e2e) must not carry subsystem tags #{inspect(tags)}"
        ]
    end
  end

  defp file_findings(info) do
    []
    |> check_tag(info)
    |> check_sync_reason(info)
    |> check_app_env(info)
    |> check_marked(info)
    |> check_async_stop_sessions(info)
    |> check_sleep(info)
    |> check_cli_forks(info)
  end

  defp check_tag(acc, %{file: file, subsystem_tags: []}) do
    acc ++
      [
        "#{file}: missing subsystem @moduletag (add one of #{Enum.map_join(@subsystems, ", ", &":#{&1}")})"
      ]
  end

  defp check_tag(acc, _info), do: acc

  defp check_sync_reason(acc, %{file: file, async?: false, sync_reason?: false}) do
    acc ++
      [
        "#{file}: async: false file needs a `# async: false -- <reason>` comment explaining the global state it touches"
      ]
  end

  defp check_sync_reason(acc, _info), do: acc

  defp check_app_env(acc, %{file: file, code_lines: lines}) do
    hits =
      for {line, n} <- lines,
          Regex.match?(~r/Application\.(?:put|delete)_env\(\s*:ontic\b/, line),
          do:
            "#{file}:#{n}: mutates global :ontic app env; use Ontic.TestEnv.put/2 (or put_env/2) instead"

    acc ++ hits
  end

  defp check_marked(acc, %{file: file, text: text, async?: true, code_lines: lines}) do
    # FleetStub.use_stub! marks the test too.
    marked? = text =~ ~r/mark_async|use_stub!/ or not (text =~ ~r/^  use ExUnit\.Case\b/m)

    hits =
      for {line, n} <- lines,
          not marked?,
          line =~ ~r/TestEnv\.(?:put|delete)\(/,
          do:
            "#{file}:#{n}: changes config for every test that runs at that moment; call Ontic.TestEnv.mark_async/0 first"

    acc ++ hits
  end

  defp check_marked(acc, _info), do: acc

  defp check_async_stop_sessions(acc, %{async?: false}), do: acc

  defp check_async_stop_sessions(acc, %{file: file, code_lines: lines}) do
    hits =
      for {line, n} <- lines,
          Regex.match?(~r/stop_sessions\s*(?:\(\)|\/0)/, line),
          do:
            "#{file}:#{n}: async: true test calls global stop_sessions/0; use stop_sessions_for(owner)"

    acc ++ hits
  end

  defp check_sleep(acc, %{file: file, code_lines: lines}) do
    hits =
      for {line, n} <- lines,
          Regex.match?(~r/(?:Process|:timer)\.sleep\(/, line),
          do:
            "#{file}:#{n}: calls sleep/1 in a precommit test; use monitors, :sys.get_state/1, or eventually/2"

    acc ++ hits
  end

  defp check_cli_forks(acc, %{file: file, code_lines: lines, subsystem_tags: tags}) do
    secrets_hits =
      if Enum.any?(tags, &(&1 in @secrets_cli_tags)) do
        []
      else
        for {line, n} <- lines,
            Regex.match?(~r/\bOntic\.Secrets\.CLI\b/, line),
            do:
              "#{file}:#{n}: references Ontic.Secrets.CLI outside #{inspect(@secrets_cli_tags)}; use the default Ontic.Secrets.Clean or a fake"
      end

    bw_hits =
      if Enum.any?(tags, &(&1 in @bw_cli_tags)) do
        []
      else
        for {line, n} <- lines,
            Regex.match?(~r/\bOntic\.Bw\.CLI\b/, line),
            do:
              "#{file}:#{n}: references Ontic.Bw.CLI outside #{inspect(@bw_cli_tags)}; use an in-memory stub or Bw.Store.put_for_test/2"
      end

    acc ++ secrets_hits ++ bw_hits
  end

  defp non_comment_lines(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reject(fn {line, _n} -> String.match?(line, ~r/^\s*#/) end)
  end
end
