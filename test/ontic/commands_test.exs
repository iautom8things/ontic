defmodule Ontic.CommandsTest do
  # Ontic.Commands on the catalogs the harnesses put on the wire: Claude's
  # initialize reply, Codex's skills/list and Grok's available_commands_update,
  # as the probes under test/fixtures recorded them.
  use ExUnit.Case, async: true

  @moduletag :agents

  alias Ontic.Commands

  @fixtures Path.expand("../fixtures", __DIR__)

  defp records(path) do
    @fixtures
    |> Path.join(path)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # probe_ow_base.jsonl line 15: the initialize reply's 119 commands.
  defp claude_commands do
    [record] = "claude/probe_ow_base.jsonl" |> records() |> Enum.slice(14, 1)
    get_in(record, ["msg", "response", "response", "commands"])
  end

  defp codex_skills do
    Enum.find_value(records("codex/probes/probe_s3_skills_status.jsonl"), fn
      %{"dir" => "in", "msg" => %{"result" => %{"data" => [%{"skills" => skills} | _]}}} -> skills
      _ -> nil
    end)
  end

  defp grok_commands do
    Enum.find_value(records("grok/probe_s3_commands_status.jsonl"), fn
      %{"msg" => %{"params" => %{"update" => %{"availableCommands" => commands}}}} -> commands
      _ -> nil
    end)
  end

  defp entry(catalog, name), do: Enum.find(catalog.commands, &(&1.name == name))

  describe "catalog" do
    @tag spec: "ontic.tools.skill_pins"
    test "hidden skills drop out, pins lead in pin order, and Codex/Grok catalogs keep metadata" do
      catalog =
        Commands.catalog(claude_commands(),
          pins: ["ship-it", "elixir-test-critic", "no-such-skill", "relay"],
          hidden: ["pane-kit", "relay", "pathfinder"]
        )

      assert byte_size(Jason.encode!(Commands.wire(catalog))) <= 24 * 1024
      names = Enum.map(catalog.commands, & &1.name)
      refute Enum.any?(names, &(&1 in ["pane-kit", "relay", "pathfinder"]))

      assert [
               %{name: "ship-it", pinned?: true},
               %{name: "elixir-test-critic:elixir-test-critic", pinned?: true},
               %{pinned?: false} | _
             ] = catalog.commands

      assert catalog.missing_pinned_skills == ["no-such-skill"]

      codex = Commands.catalog(codex_skills(), hidden: ["pane-kit"])
      assert %{kind: :skill, path: "/tmp/ontic-test/home/" <> _} = entry(codex, "bruh")
      refute entry(codex, "pane-kit")

      grok = Commands.catalog(grok_commands(), hidden: [], pins: ["imagine"])
      assert [%{name: "bundled:imagine", aliases: ["imagine"], pinned?: true} | _] = grok.commands
    end
  end

  describe "mentions" do
    @tag spec: "ontic.harness.codex.req.skill_mentions"
    test "a catalog skill named mid-sentence counts once, outside code, and the leading command stays leading-only" do
      skills = Commands.catalog(codex_skills(), hidden: []).commands
      claude = Commands.catalog(claude_commands(), hidden: []).commands
      text = "please run /board-triage on this, then $bruh. Not `/deliver` or /tmp/x or $100."

      assert [%{name: "board-triage"}, %{name: "bruh"}] = Commands.mentions(text, skills)

      assert Commands.dollar_mentions(text, Commands.mentions(text, skills)) ==
               "please run $board-triage on this, then $bruh. Not `/deliver` or /tmp/x or $100."

      assert [%{name: "bruh"}] = Commands.mentions("/bruh and /bruh again (/bruh)", skills)
      assert Commands.mentions("```\n/bruh\n```\nand a/bruh", skills) == []

      # Built-ins and plain commands act only at the start, never mid-sentence.
      assert Commands.mentions("then /clear and /compact", claude) == []

      # parse/1, command?/1, name/1 and route/3 keep reading the start only.
      refute Commands.command?(text)
      assert Commands.name(text) == nil
      assert Commands.route(text, :codex, skills) == :prompt
    end
  end

  describe "route" do
    @tag spec: "ontic.runtime.session.req.command_turns"
    @tag spec: "ontic.harness.codex.req.skills_and_status"
    test "commands route across harnesses and Codex sends listed skills as skill input" do
      for harness <- [nil, :claude, :antigravity, :grok],
          text <- ["/bruh", "/clear", "/model x"] do
        assert Commands.route(text, harness) == :slash_text
      end

      assert Commands.route("$bruh now", :claude) == :dollar_text
      assert Commands.route("hello /bruh", :claude) == :prompt

      # The thread page takes these from a person's own field. Elsewhere they are text.
      for text <- ["/remember is in my brief", "/decide it today"] do
        assert Commands.route(text, :claude) == :prompt
        refute Commands.name(text)
      end

      assert Commands.route("/remembering", :claude) == :slash_text
      assert Commands.route("/usr/bin/env ls", :claude) == :prompt
      assert Commands.route("$500 is the budget", :codex) == :prompt

      assert Commands.parse("$google-drive:google-docs sum it") ==
               {"$", "google-drive:google-docs", "sum it"}

      skills = Commands.catalog(codex_skills(), hidden: []).commands

      assert {:skill_input, %{name: "bruh", path: path} = skill} =
               Commands.route("/bruh restate it", :codex, skills)

      assert is_binary(path)
      assert Commands.route("$bruh", :codex, skills) == {:skill_input, skill}
      assert Commands.dollar_text(skill, "/bruh restate it") == "$bruh restate it"
      assert Commands.route("$unknown", :codex, skills) == :dollar_text
      assert Commands.route("/compact", :codex, skills) == :slash_text
    end
  end
end
