defmodule Ontic.Bw.EngineTest do
  use Ontic.DataCase, async: true

  @moduletag :bw

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Bw
  alias Ontic.Sources.Fetch

  @fake_bin Path.expand("../../support/bin", __DIR__)

  setup do
    board = Ontic.TestTmp.dir!("bw-engine")
    put_env(Bw, boards: [{board, :work}], impl: Bw.CLI)

    %{board: board, log: Path.join(board, "calls")}
  end

  defp cli(ctx, overrides) do
    put_env(Bw.CLI,
      env: [{"PATH", @fake_bin <> ":/usr/bin:/bin"}, {"FAKE_BW_LOG", ctx.log}] ++ overrides
    )
  end

  @tag spec: "ontic.tools.bw_links_from_bw_url"
  test "backfill reads closed descriptions and comments without resolving links", ctx do
    Ontic.TestTmp.board!(ctx.board)

    tickets = [
      %{
        id: "old-1",
        title: "Old ticket",
        status: "closed",
        description: String.duplicate("a", 300),
        comments: [%{text: "Closing note"}]
      }
    ]

    cli(ctx, [{"FAKE_BW_LIST", Jason.encode!(tickets)}])

    assert {:ok, [%{text: text}]} = Fetch.bw(ctx.board)
    assert text == "Old ticket (closed)\n" <> String.duplicate("a", 300) <> "\nClosing note"

    assert File.read!(ctx.log) ==
             Enum.join(["-C", ctx.board, "list", "--json", "--all"], "\x1f") <> "\n"
  end

  @tag spec: "ontic.tools.bw_configured_boards"
  test "status updates cannot close a ticket or reopen a closed one", ctx do
    cli(ctx, [{"FAKE_BW_SHOW", ~s({"id":"old-1","status":"closed"})}])

    assert {:error, "Use close to close a ticket."} =
             Bw.update(:owner, ctx.board, "old-1", %{status: "closed"})

    assert {:error, "Use reopen to reopen a closed ticket."} =
             Bw.update(:owner, ctx.board, "old-1", %{status: "in_progress"})

    assert {:error, "Use reopen to reopen a closed ticket."} =
             Bw.update(:owner, ctx.board, "old-1", %{defer: "tomorrow"})

    assert {:error, "Use reopen to reopen a closed ticket."} =
             Bw.defer(:owner, ctx.board, "old-1", "tomorrow")

    refute File.read!(ctx.log) =~ ~r/update|defer/
  end

  @tag spec: "ontic.tools.bw_configured_boards"
  test "a mutation retries once when the CLI reports CAS or repack contention", ctx do
    for message <- ["ref disappeared", "packfile not found"] do
      cli(ctx, [
        {"FAKE_BW_FAIL_ONCE", Path.join(ctx.board, message)},
        {"FAKE_BW_TRANSIENT", message}
      ])

      assert {:ok, %{"id" => "app-9z1"}} =
               Bw.create(:owner, ctx.board, %{title: "Retry once"}, links: false)
    end

    lines = ctx.log |> File.read!() |> String.split("\n", trim: true)
    assert length(lines) == 4

    assert Enum.uniq(lines) == [
             Enum.join(["-C", ctx.board, "create", "Retry once", "--json"], "\x1f")
           ]
  end

  defmodule Quiet do
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(["-C", _board, "history", _id, "--json"]), do: {:ok, "[]"}

    @impl Ontic.Bw
    def url(_board, _id), do: :bare
  end

  @tag spec: "ontic.attention.bw_collapsed_actions"
  test "Home reads labeled tickets only on boards that show on Home", ctx do
    quiet = Ontic.TestTmp.dir!("bw-quiet")
    put_env(Bw, boards: [{ctx.board, :work}], impl: Quiet)
    labeled = &%{"id" => &1, "title" => &1, "status" => "open", "labels" => ["needs-owner"]}

    :ok = Bw.Store.put_for_test(%{path: ctx.board, domain: :work}, [labeled.("bw-1")])

    :ok =
      Bw.Store.put_for_test(%{path: quiet, domain: :work, watch_on_home: false}, [
        labeled.("bw-2")
      ])

    assert {:ok, [%{id: "bw-1", board: board}]} = Ontic.Attention.Bw.read()
    assert board == ctx.board
  end
end
