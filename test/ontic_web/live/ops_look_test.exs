defmodule OnticWeb.OpsLookTest do
  # POST /ops/look on the agent endpoint. The ops key lives in this run's tmp
  # config root and the test moves the global look cache, so it runs alone.
  # async: false -- drives global Ontic.Ledger.Listener and Ontic.Look.Cache
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.Ledger.Listener
  alias Ontic.Look
  alias Ontic.Look.{Cache, Version}

  setup do
    # The cache is global; put back the committed look once the sandbox is gone.
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.unboxed_run(Ontic.Repo, &Cache.refresh/0) end)
    :ok
  end

  setup do
    File.mkdir_p!(Ontic.Paths.config_dir())
    File.write!(Ontic.Ops.Key.path(), "ops-key-for-tests")
    on_exit(fn -> File.rm(Ontic.Ops.Key.path()) end)
    :ok
  end

  # Ontic.Ledger.Listener hears of a commit through pg_notify, which never
  # fires inside the SQL sandbox. This hands the running listener the notice
  # a commit of `version` sends, so the production path runs from there: the
  # cache refresh and the look_changed broadcast.
  defp deliver_commit(%Version{change_id: change_id}) do
    payload = Jason.encode!(%{change_id: change_id, tables: ["look_tokens", "look_versions"]})
    send(Listener, {:notification, self(), make_ref(), "ontic_changes", payload})
    _ = :sys.get_state(Listener)
    :ok
  end

  defp post_look(body, bearer \\ "Bearer ops-key-for-tests", endpoint \\ OnticWeb.AgentEndpoint) do
    conn = put_req_header(build_conn(), "content-type", "application/json")
    conn = if bearer, do: put_req_header(conn, "authorization", bearer), else: conn
    dispatch(conn, endpoint, :post, "/ops/look", Jason.encode!(body))
  end

  @change %{
    "changes" => [%{"token" => "kind-note", "light" => "oklch(0.56 0.09 348)"}],
    "what" => "Warmer note tint",
    "ask" => "Make the notes warmer",
    "expected_version" => 1
  }

  @tag spec: "ontic.look.req.ops_endpoint"
  test "POST /ops/look enforces bearer auth, version conflicts, validation, and broadcasts to LiveViews" do
    conn = register_and_log_in_owner(%{conn: build_conn()}).conn
    {:ok, view, _html} = live(conn, ~p"/")

    assert %{"version" => 2, "who" => "system:ops", "what" => "Warmer note tint"} =
             @change |> post_look() |> json_response(200)

    assert %Version{who: "system:ops", via: "ops", ask: "Make the notes warmer"} =
             Look.get_version(2)

    deliver_commit(Look.get_version(2))

    assert view |> element("style#ontic-look") |> render() =~
             "--o-kind-note:oklch(0.56 0.09 348);"

    assert has_element?(view, "#look-toast-text", "Ops changed the look: Warmer note tint")

    assert @change |> post_look(nil) |> json_response(401)
    assert @change |> post_look("Bearer wrong") |> json_response(401)
    assert @change |> post_look(nil, OnticWeb.Endpoint) |> response(404)
    assert Look.version() == 2

    assert %{
             "error" => "The look changed to v2 first. Check History, then try again.",
             "details" => %{"current_version" => 2}
           } =
             @change |> post_look() |> json_response(409)

    assert %{"details" => [%{"token" => "brand"}]} =
             %{"changes" => [%{"token" => "brand", "value" => "#000"}]}
             |> post_look()
             |> json_response(422)
  end
end
