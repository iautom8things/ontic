defmodule OnticWeb.InstancesMcpServerTest do
  # The owner adds a local MCP server on /instances, picks the tools agents may
  # read with, changes it, removes it and takes that back, against this test's
  # own config folder and a small server that speaks MCP over stdio.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag :tmp_dir

  import Phoenix.LiveViewTest

  alias Ontic.Mcp.{Mounts, Servers}
  alias Ontic.TestEnv

  setup :register_and_log_in_owner

  setup %{tmp_dir: dir} do
    TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :config, dir))
    program = Path.join(dir, "notes mcp")

    init = %{protocolVersion: "2025-06-18", capabilities: %{}, serverInfo: %{name: "notes"}}

    tools = [
      %{name: "write_note", inputSchema: %{type: "object"}},
      %{name: "slack_post_message", inputSchema: %{type: "object"}},
      %{
        name: "find_note",
        description: "Finds a note.",
        inputSchema: %{type: "object", required: ["q"]},
        annotations: %{readOnlyHint: true}
      }
    ]

    File.write!(program, """
    #!/bin/sh
    read -r _; echo '#{Jason.encode!(%{jsonrpc: "2.0", id: 1, result: init})}'
    read -r _
    read -r _; echo '#{Jason.encode!(%{jsonrpc: "2.0", id: 2, result: %{tools: tools}})}'
    read -r _
    """)

    File.chmod!(program, 0o755)
    %{program: program}
  end

  defp grants(domain), do: Enum.map(Mounts.choices(domain), & &1.grant)

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/instances?tab=mcp")
    render_async(view)
    view
  end

  @tag spec: "ontic.platform.local_mcp_servers"
  test "a server is asked for its tools, and agents get the ticked ones", %{
    conn: conn,
    program: program
  } do
    view = open(conn)
    view |> element("#add-mcp-server") |> render_click()

    html = view |> form("#mcp-server-form", server: %{run: "/no/such/program"}) |> render_submit()
    assert html =~ "no such program"

    html =
      view |> form("#mcp-server-form", server: %{run: "http://10.0.0.9/mcp"}) |> render_submit()

    assert html =~ "Use an address on this machine"

    view
    |> form("#mcp-server-form", server: %{name: "notes", run: ~s("#{program}" --stdio)})
    |> render_submit()

    render_async(view)

    # Its own word for a read starts ticked, and one that sends can't be ticked.
    assert has_element?(view, "#mcp-server-read-0 input[checked]")
    assert has_element?(view, "#mcp-server-read-1 input[disabled]")
    refute has_element?(view, "#mcp-server-read-2 input[checked]")

    view
    |> form("#mcp-server-form", server: %{name: "notes", domains: ["work"]})
    |> render_submit()

    refute has_element?(view, "#mcp-server-sheet")
    assert has_element?(view, "#mcp-server-notes", "1 read")
    assert {grants(:work), grants(:personal)} == {["local.notes_find_note"], []}
    assert Bitwise.band(File.stat!(Servers.path()).mode, 0o777) == 0o600

    assert %{"notes" => %{"command" => [^program, "--stdio"], "reads" => reads}} =
             Servers.path() |> File.read!() |> Jason.decode!()

    assert reads == %{"find_note" => %{"type" => "object", "required" => ["q"]}}
  end

  @tag spec: "ontic.platform.local_mcp_servers"
  test "a change keeps what the page does not know, and Undo brings a removed server back", %{
    conn: conn,
    program: program
  } do
    File.write!(
      Servers.path(),
      Jason.encode!(%{
        notes: %{
          domains: ["work"],
          command: [program],
          reads: %{find_note: %{}, look_up: %{}},
          writes: ["send_note"],
          receipt: "look_up"
        }
      })
    )

    view = open(conn)
    view |> element("#mcp-server-notes") |> render_click()

    view
    |> form("#mcp-server-form", server: %{domains: ["work", "personal"]})
    |> render_submit()

    assert %{"notes" => %{"writes" => ["send_note"], "receipt" => "look_up"}} =
             Servers.path() |> File.read!() |> Jason.decode!()

    assert grants(:personal) == ["local.notes_find_note"]

    view |> element("#mcp-server-notes") |> render_click()
    view |> element("#mcp-server-remove") |> render_click()
    assert grants(:work) == []
    refute has_element?(view, "#mcp-server-notes")

    render_click(view, "undo-mcp-server", %{"name" => "notes"})
    assert has_element?(view, "#mcp-server-notes")
    assert grants(:work) == ["local.notes_find_note"]
  end

  @tag spec: "ontic.platform.local_mcp_servers"
  test "a file Ontic can't read gives agents nothing and stays as it is", %{conn: conn} do
    File.write!(Servers.path(), "{")
    assert conn |> open() |> element("#local-servers") |> render() =~ "Repair it first"
    assert grants(:work) == []

    server = %{name: "notes", run: "http://127.0.0.1:8000/mcp", domains: ["work"], reads: %{}}
    assert {:error, %{base: _text}} = Servers.save(true, server)
    assert File.read!(Servers.path()) == "{"
  end
end
