defmodule OnticWeb.LinkedServersTest do
  # The local MCP servers of a linked machine: the owner adds, changes and removes one from here,
  # and what starts it never comes back over the link. The two machines share this test's own
  # config folder, and the server is a small one that speaks MCP over stdio.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag :tmp_dir
  @moduletag spec: "ontic.web.shell.req.linked_mcp_servers"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, HostFiles, TestEnv}
  alias Ontic.Mcp.{Mounts, Servers}
  alias OnticWeb.{LinkedServers, LinkedSettings}

  setup :register_and_log_in_owner

  setup %{tmp_dir: dir} do
    FleetStub.use_stub!()
    TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :config, dir))
    program = Path.join(dir, "notes-mcp")
    init = %{protocolVersion: "2025-06-18", capabilities: %{}, serverInfo: %{name: "notes"}}

    tools = [
      %{name: "write_note", inputSchema: %{type: "object"}},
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
    key = Base.encode16(:crypto.strong_rand_bytes(12))
    %{program: program, key: key, run: "env NOTES_KEY=#{key} #{program} --user #{key}"}
  end

  defp grants(domain), do: Enum.map(Mounts.choices(domain), & &1.grant)
  defp list(only \\ nil), do: LinkedServers.answer(only)["list"]

  defp ask(name, run, more \\ %{}) do
    LinkedServers.run(
      Map.merge(
        %{"set" => "ask", "name" => name, "run_token" => run, "domains" => ["work"]},
        more
      ),
      nil
    )
  end

  test "of a saved command only the program and the names of its variables are told", c do
    assert {:ok, %{"tools" => [_, _]} = answer} = ask("notes", c.run)

    assert [%{"runs" => "notes-mcp", "sets" => ["NOTES_KEY"], "reads" => []} = notes] = list()
    refute Jason.encode!([answer, LinkedSettings.answer()]) =~ c.key
    refute Jason.encode!(LinkedSettings.answer()) =~ c.tmp_dir

    # New ones give agents nothing until the owner ticks a tool.
    assert grants(:work) == []
    save = %{"set" => "save", "name" => "notes", "domains" => ["work"], "seen" => notes["seen"]}
    assert {:ok, _} = LinkedServers.run(Map.put(save, "reads", %{"find_note" => %{}}), nil)
    assert grants(:work) == ["local.notes_find_note"]

    assert {:error, %{base: "That changed since." <> _}} =
             LinkedServers.run(save |> Map.put("reads", %{}), nil)

    # A tool the page has no schema of keeps the one it has.
    [%{"seen" => seen}] = list()
    save = %{save | "seen" => seen}
    assert {:ok, _} = LinkedServers.run(Map.put(save, "reads", %{"find_note" => nil}), nil)
    assert grants(:work) == ["local.notes_find_note"]
    assert File.read!(Servers.path()) =~ c.key

    :ok =
      Servers.save(true, %{
        name: "web",
        run: "http://127.0.0.1:8000/mcp?key=" <> c.key,
        domains: ["work"],
        reads: %{}
      })

    assert %{"runs" => "127.0.0.1:8000"} = Enum.find(list(), &(&1["name"] == "web"))
  end

  test "a command that does not start is not saved, and what is wrong names no folder", c do
    assert {:error, %{run: "This machine has no such program." <> _}} = ask("notes", "/no/such")
    File.write!(Servers.path(), "{")
    assert %{"error" => why} = LinkedServers.answer(nil)
    refute why =~ c.tmp_dir
    assert File.read!(Servers.path()) == "{"
  end

  test "a removed server comes back with Undo until its copy goes", c do
    {:ok, _} = ask("notes", c.run)
    [notes] = list()
    remove = Map.take(notes, ["name", "seen"]) |> Map.put("set", "remove")
    assert {:ok, _} = LinkedServers.run(remove, nil)
    assert list() == []
    assert {:ok, _} = LinkedServers.run(%{"set" => "restore", "name" => "notes"}, nil)
    assert list() == [notes]
    # It is back, so its copy is no longer the last of it.
    :ok = Servers.forget("notes")
    assert list() == [notes]

    assert {:ok, _} = LinkedServers.run(remove, nil)
    :ok = Servers.forget("notes")
    refute File.exists?(HostFiles.backup(Servers.path()))
    assert {:error, %{base: _}} = LinkedServers.run(%{"set" => "restore", "name" => "notes"}, nil)
  end

  test "a link for one domain hears of and changes no server of the other one", c do
    for {name, domains} <- [
          {"both", ["work", "personal"]},
          {"home", ["personal"]},
          {"job", ["work"]}
        ],
        do: :ok = Servers.save(true, %{name: name, run: c.program, domains: domains, reads: %{}})

    assert %{"domains" => [:work], "list" => [%{"name" => "job"}]} = LinkedServers.answer(:work)

    for %{"name" => name, "seen" => seen} <- list(), name != "job", set <- ~w(ask save remove) do
      tap = %{"set" => set, "name" => name, "seen" => seen, "domains" => ["work"], "reads" => %{}}

      assert {:error, %{base: "That server is not there any more."}} =
               LinkedServers.run(tap, :work)
    end

    tap = %{"set" => "ask", "name" => "new", "run_token" => c.program, "domains" => ["personal"]}
    assert {:error, %{domains: _}} = LinkedServers.run(tap, :work)

    :ok = Servers.remove("home")

    assert {:error, %{base: _}} =
             LinkedServers.run(%{"set" => "restore", "name" => "home"}, :work)
  end

  defp annex!(answer \\ &LinkedSettings.answer/0) do
    test = self()

    FleetStub.online!("annex", %{"capabilities" => %{"settings" => true}}, fn
      %{method: "GET", request_path: "/peer/v1/operator/settings"} = conn ->
        Req.Test.json(conn, answer.())

      %{method: "POST", request_path: "/peer/v1/operator/settings/servers"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        params = Jason.decode!(body)
        send(test, {:sent, params})

        case LinkedServers.run(params, nil) do
          {:ok, answer} -> Req.Test.json(conn, answer)
          {:error, errors} -> Req.Test.json(conn, %{errors: errors})
        end

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/instances/annex/settings")
    render_async(view)
    view
  end

  defp press(view, id) do
    view |> element(id) |> render_click()
    settled(view)
  end

  # The answer to a tap, then the settings that the page reads after it.
  defp settled(view) do
    render_async(view, 2_000)
    render_async(view, 2_000)
  end

  defp send_form(view, params) do
    view |> form("#mcp-server-form", server: params) |> render_submit()
    settled(view)
  end

  test "the owner adds one from here, and what they typed is sent once and gone", c do
    annex!()
    view = open(c.conn)
    press(view, "#add-mcp-server")

    # What can be said here is said before anything is sent.
    assert send_form(view, %{name: "my notes", run_token: c.run}) =~
             "Use letters, digits and dashes."

    refute_received {:sent, _params}
    assert has_element?(view, "#mcp-server-run-token-0-new")

    # What does not start is not kept on either side.
    File.chmod!(c.program, 0o600)
    refute send_form(view, %{name: "notes", run_token: c.run}) =~ c.key
    assert_receive {:sent, %{"set" => "ask"}}
    assert has_element?(view, "#mcp-server-form", "It started no MCP session.")
    refute File.exists?(Servers.path())
    File.chmod!(c.program, 0o755)
    assert has_element?(view, "#mcp-server-run-token-1-new")

    html = send_form(view, %{name: "notes", run_token: c.run, domains: ["work"]})
    assert_receive {:sent, %{"run_token" => _}}
    refute html =~ c.key

    refute inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity) =~
             c.key

    assert has_element?(view, "#mcp-server-runs", "Runs notes-mcp with NOTES_KEY set.")
    assert has_element?(view, "input[name='server[run_token]'][value=''][placeholder^=Saved]")
    assert has_element?(view, "#mcp-server-read-0 input[checked]")

    send_form(view, %{domains: ["work"]})
    assert_receive {:sent, %{"set" => "save"} = sent}
    refute sent["run_token"]
    assert has_element?(view, "#toast-info-text", "The server notes is saved on annex.")
    assert has_element?(view, "#mcp-server-notes", "1 read")
    assert grants(:work) == ["local.notes_find_note"]

    press(view, "#mcp-server-notes")
    press(view, "#mcp-server-remove")
    assert has_element?(view, "#toast-info-text", "Removed notes from annex.")
    refute has_element?(view, "#mcp-server-notes")
    render_click(view, "undo-mcp-server", %{"name" => "notes"})
    settled(view)
    assert has_element?(view, "#mcp-server-notes")
  end

  test "a machine on an older Ontic says what it needs", %{conn: conn} do
    annex!(fn -> Map.delete(LinkedSettings.answer(), "servers") end)
    view = open(conn)
    assert has_element?(view, "#linked-servers-older", "Update Ontic on annex")
    refute has_element?(view, "#add-mcp-server")
  end
end
