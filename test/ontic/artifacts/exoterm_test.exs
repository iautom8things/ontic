defmodule Ontic.Artifacts.ExotermTest do
  # Reading an Exoterm page with a token or through mcpd
  # (ontic.artifacts.exoterm_preview), over stubs.
  use ExUnit.Case, async: true

  @moduletag :mcpd

  alias Ontic.Artifacts.Exoterm
  alias Ontic.HostCatalog

  defmodule Mcpd do
    def call_tool("exoterm-artifacts", "artifact_read", %{"id" => _id}, _opts) do
      json = %{
        "artifact" => %{"title" => "Plan"},
        "version" => %{"number" => 2, "content_type" => "markdown"},
        "source" => "# Plan",
        "truncated" => false
      }

      {:ok, %{"content" => [%{"type" => "text", "text" => Jason.encode!(json)}]}}
    end
  end

  setup do
    Ontic.TestEnv.mark_async()
  end

  defp stub(fun) do
    Ontic.TestEnv.put(Exoterm, token: "harness-tok")
    Req.Test.stub(Ontic.Req, fun)
  end

  @tag spec: "ontic.artifacts.exoterm_preview"
  test "with a token it asks Exoterm for the source, and asks once in two minutes" do
    id = Ecto.UUID.generate()
    test = self()

    stub(fn conn ->
      send(test, {:asked, conn.request_path, Plug.Conn.get_req_header(conn, "x-exoterm-token")})

      conn
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.put_resp_header("x-exoterm-version", "4")
      |> Plug.Conn.send_resp(200, "<h1>Hi</h1>")
    end)

    page = {:ok, %{source: "<h1>Hi</h1>", type: "html", version: 4}}
    assert Exoterm.read(id) == page
    assert Exoterm.read(id) == page
    path = "/api/artifacts/#{id}/source"
    assert_received {:asked, ^path, ["harness-tok"]}
    refute_received {:asked, _path, _token}
  end

  @tag spec: "ontic.artifacts.exoterm_preview"
  test "a page published again with no version is read again, and one publish is read once" do
    {:ok, asked} = Agent.start_link(fn -> 0 end)

    stub(fn conn ->
      n = Agent.get_and_update(asked, &{&1 + 1, &1 + 1})

      conn
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, "<h1>Publish #{n}</h1>")
    end)

    first = %{
      provider: "exoterm",
      external_id: Ecto.UUID.generate(),
      at: ~U[2026-12-28 12:00:00.000000Z]
    }

    again = %{first | at: ~U[2026-12-28 12:01:00.000000Z]}
    read = fn row -> Ontic.Artifacts.preview(row, fn _session, _id -> nil end) end

    assert {:ok, %{source: "<h1>Publish 1</h1>"}} = read.(first)
    assert {:ok, %{source: "<h1>Publish 1</h1>"}} = read.(first)
    assert {:ok, %{source: "<h1>Publish 2</h1>"}} = read.(again)
  end

  @tag spec: "ontic.artifacts.exoterm_preview"
  test "with no token it reads through mcpd where mcpd serves Exoterm" do
    Ontic.TestEnv.put(Exoterm, token: nil)
    Ontic.TestEnv.put(Ontic.Mcpd.Client, impl: Mcpd)

    HostCatalog.put_for_test(%{mounts: []})
    assert {:error, "Ontic has no way to read Exoterm" <> _} = Exoterm.read(Ecto.UUID.generate())

    HostCatalog.put_for_test(%{mounts: [%{name: "exoterm-artifacts", profiles: nil}]})

    assert Exoterm.read(Ecto.UUID.generate()) ==
             {:ok, %{source: "# Plan", type: "markdown", version: 2}}
  end
end
