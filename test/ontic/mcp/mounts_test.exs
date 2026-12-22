defmodule Ontic.Mcp.MountsTest do
  use Ontic.DataCase, async: true
  @moduletag :holds

  alias Ontic.Mcp.{Mounts, Policy}
  alias Ontic.TestEnv

  @write "slack_post_message"
  @mount %{
    transport: {:http, "http://127.0.0.1:8000/mcp"},
    reads: %{"read" => %{}, "lookup" => %{}},
    writes: [@write],
    receipt: "lookup"
  }
  @ctx %{scope: {:agent, :personal}, session: %{kind: :chat}, version: %{tools: ["local.*"]}}

  @tag spec: "ontic.outbox.local_mounts"
  test "unencodable schemas, structs, and trailing newlines stay isolated and never trigger fallback" do
    for invalid <- [<<255>>, {:unsupported, :term}, ["text" | :bad]] do
      schema = %{"properties" => %{"query" => %{"description" => invalid}}}
      broken = %{@mount | reads: Map.put(@mount.reads, "read", schema)}
      assert_isolated("broken", broken, "read")
    end

    for {server, mount, tool} <- [
          {"broken", %{@mount | reads: %URI{}}, "read"},
          {"broken", Map.put(@mount, :__struct__, URI), "read"},
          {"broken", %{@mount | reads: %{"read" => ~D[2026-01-01]}}, "read"},
          {"broken\n", @mount, "read"},
          {"broken", %{@mount | reads: %{"read\n" => %{}, "lookup" => %{}}}, "read\n"}
        ] do
      assert_isolated(server, mount, tool)
      rejected = if tool == "read", do: @write, else: tool
      assert {:error, :unavailable} = Mounts.binding(:personal, server, rejected)
      assert {:error, :unavailable} = Mounts.resolve(:personal, server, rejected, "unbound")
    end

    TestEnv.put(Mounts, %URI{})
    assert [] = Mounts.list(@ctx)
    assert {:error, :unavailable} = Mounts.binding(:personal, "slack", @write)
  end

  @tag spec: "ontic.outbox.local_mounts"
  test "missing, malformed or write-capable lookups cannot bind or resolve" do
    assert Policy.write?(@mount, @write)

    for invalid <- [
          Map.delete(@mount, :receipt),
          %{@mount | reads: %{}},
          %{@mount | receipt: "read", writes: [@write, "read"]}
        ] do
      refute Policy.write?(invalid, @write)
      assert_unavailable(invalid)
    end

    for tool <- ~w(slack_post_message jira_add_comment gated_echo) do
      mount = %{@mount | reads: %{tool => %{}}, receipt: tool}
      refute Policy.read?(Map.delete(mount, :receipt), tool)
      refute Policy.write?(mount, @write)
      assert_unavailable(mount)
    end
  end

  @tag spec: "ontic.outbox.local_mounts"
  test "invalid read-only mounts or invalid write names block reads, delivery, and fallback" do
    mount = %{@mount | writes: []}

    for receipt <- ["", " ", :lookup, nil, <<255>>, "lookup\0", "lookup\n"] do
      assert_unavailable(%{mount | receipt: receipt})
    end

    assert_unavailable(%{mount | transport: nil})
    assert_unavailable(%{mount | reads: %URI{}})

    for valid <- [mount, Map.drop(mount, [:writes, :receipt])] do
      TestEnv.put(Mounts, %{{:personal, "slack"} => valid})
      assert Mounts.binding(:personal, "slack", @write) == "mcpd"
    end

    for writes <- [
          [:post],
          [@write, :post],
          [@write, " "],
          [@write, <<255>>],
          [@write, "post\0"],
          [@write | :bad]
        ] do
      bad = %{@mount | writes: writes, reads: Map.put(@mount.reads, "post", %{})}
      assert_unavailable(bad)
      refute Policy.write?(bad, @write)
      assert {:error, :unavailable} = Mounts.binding(:personal, "slack", "post")
      assert Mounts.list(@ctx) == []
      assert {:error, {:unknown_tool, _}} = Mounts.call(@ctx, "local_slack_post", %{})
    end
  end

  @tag spec: "ontic.outbox.local_mounts"
  test "malformed transports and mount fields deny discovery, calls and delivery" do
    for transport <- [
          {:http, "http://127.0.0.1:8000bad"},
          {:http, "http://localhost:0/mcp"},
          {:http, "http://[::1]:65536/mcp"},
          {:http, "http://localhost/mcp\0"},
          {:http, <<"http://127.0.0.1:", 255>>},
          {:http, nil},
          {:stdio, "/bin/echo", ["-v" | :bad]},
          {:stdio, "/bin/echo", ["-v", nil]},
          {:stdio, "/bin/echo", ["-v\0"]}
        ] do
      assert_unavailable(%{@mount | transport: transport})
      assert Mounts.list(@ctx) == []
      assert {:error, {:unknown_tool, _}} = Mounts.call(@ctx, "local_slack_read", %{})
    end

    for invalid <- [
          nil,
          :bad,
          "bad",
          1,
          %{@mount | receipt: :lookup},
          %{@mount | receipt: nil},
          %{@mount | receipt: " "},
          %{@mount | reads: nil},
          %{@mount | reads: []},
          %{@mount | writes: nil},
          %{@mount | writes: "bad"},
          %{@mount | transport: nil}
        ] do
      assert_unavailable(invalid)
      assert Mounts.list(@ctx) == []
      assert {:error, {:unknown_tool, _}} = Mounts.call(@ctx, "local_slack_lookup", %{})
      assert {:error, {:unknown_tool, _}} = Mounts.call(@ctx, "local_slack_read", %{})
    end
  end

  defp assert_isolated(server, mount, tool) do
    TestEnv.put(Mounts, %{{:personal, server} => mount, {:personal, "healthy"} => @mount})
    conn = Phoenix.Controller.json(Plug.Test.conn(:post, "/mcp"), %{tools: Mounts.list(@ctx)})
    assert %{"tools" => [%{"name" => "local_healthy_read"}]} = Jason.decode!(conn.resp_body)
    name = "local_#{server}_#{tool}"
    assert {:error, {:unknown_tool, ^name}} = Mounts.call(@ctx, name, %{})
    assert is_binary(Mounts.binding(:personal, "healthy", @write))
  end

  defp assert_unavailable(mount) do
    TestEnv.put(Mounts, %{{:personal, "slack"} => mount})
    assert {:error, :unavailable} = Mounts.binding(:personal, "slack", @write)
    assert {:error, :unavailable} = Mounts.resolve(:personal, "slack", @write, "unbound")
  end
end
