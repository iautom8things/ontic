defmodule Ontic.Runtime.LiveCatalogsTest do
  # What a live session's harness reports about itself, published to
  # Gate.Rows and session:<id>, on the fake harness under erlexec.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Agents, FakeHarness, Runtime}
  alias Ontic.Runtime.Gate.Rows

  defp reports!(lines) do
    path = Path.join(Ontic.TestTmp.dir!("live-catalogs"), "reports.jsonl")
    File.write!(path, Enum.map(lines, &[Jason.encode!(&1), "\n"]))
    path
  end

  @tag spec: "ontic.runtime.session.req.live_catalogs"
  @tag spec: "ontic.runtime.session.req.command_turns"
  @tag spec: "ontic.tools.skill_pins"
  test "the catalog, command turns and MCP status go to the table and topic, read with no call, and clear at end",
       %{seeded: s} do
    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "live-cat-#{System.unique_integer([:positive])}",
        name: "Live Cat PM",
        kind: :chat,
        project_id: s.triage.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask,
        skills: ["bruh", "missing-one"]
      })

    file =
      reports!([
        %{
          event: "commands",
          entries: [
            %{name: "compact", description: "Compact the conversation"},
            %{name: "bruh", description: "Restate it plainly", path: "/skills/bruh/SKILL.md"}
          ]
        },
        %{event: "mcp_status", servers: [%{name: "ontic", status: "connected", tools: 12}]}
      ])

    id = start!(pm)
    say!(id, "m-1", "!replay #{file}")

    assert_receive {:session, ^id, {:commands, catalog}}, 5_000
    assert [%{name: "bruh", pinned?: true}, %{name: "compact", pinned?: false}] = catalog.commands
    assert catalog.missing_pinned_skills == ["missing-one"]

    assert_receive {:session, ^id,
                    {:mcp_status, %{servers: [%{name: "ontic", status: :connected, tools: 12}]}}},
                   5_000

    # The table answers while the process that owns it is suspended, so no
    # read goes through it.
    :sys.suspend(Rows)

    try do
      assert Rows.commands(id) == catalog
      assert %{servers: [%{name: "ontic"}], updated_at: %DateTime{}} = Rows.mcp_status(id)
      assert Rows.last_commands(pm.id) == catalog
    after
      :sys.resume(Rows)
    end

    refute_received {:session, ^id, {:event, %{event: {:commands, _}}}}
    await_status(id, :idle)
    say!(id, "m-2", "/bruh restate it")
    assert_receive {:session, ^id, {:command, %{turn: 2, name: "bruh"}}}, 5_000
    await_status(id, :idle)
    assert Rows.turn_commands(id) == %{2 => "bruh"}

    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    _ = :sys.get_state(Rows)

    assert Rows.commands(id) == nil
    assert Rows.mcp_status(id) == nil
    assert Rows.turn_commands(id) == %{}
    assert Rows.last_commands(pm.id) == catalog
  end

  @tag spec: "ontic.runtime.session.req.live_catalogs"
  @tag spec: "ontic.harness.acp.req.commands_and_status"
  test "Ontic's /mcp turns a configured ontic connected and leaves the other mounts configured",
       %{seeded: s, log: log} do
    file =
      reports!([
        %{
          event: "mcp_status",
          servers: [
            %{name: "ontic", status: "configured"},
            %{name: "slack", status: "configured"}
          ]
        }
      ])

    id = start!(s.pm)
    say!(id, "m-1", "!replay #{file}")
    assert_receive {:session, ^id, {:mcp_status, %{servers: [%{status: :configured} | _]}}}, 5_000

    [start] = FakeHarness.starts(log)
    mcp(start["env"]["ONTIC_MCP_TOKEN"], "tools/list")

    assert_receive {:session, ^id,
                    {:mcp_status,
                     %{
                       servers: [
                         %{name: "ontic", status: :connected},
                         %{name: "slack", status: :configured}
                       ]
                     }}},
                   5_000
  end
end
