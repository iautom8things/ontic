defmodule Ontic.Tools.BwToolsTest do
  # The bw family over /mcp against the fake bw and bw-url in
  # test/support/bin: commands only on configured boards with -C, an Add
  # this board item for any other board, and links only from bw-url.
  use OnticWeb.ConnCase, async: true

  @moduletag :tools

  import Ecto.Query
  import Ontic.ToolsHelpers

  alias Ontic.{Bw, Repo}
  alias Ontic.Pending.Item

  @fake_bin Path.expand("../../support/bin", __DIR__)

  setup :clean_secrets

  setup do
    seeded = seed!()
    dir = Ontic.TestTmp.dir!("bw-tools")
    boards = for name <- ["triage-board", "ontic-board"], do: Path.join(dir, name)
    Enum.each(boards, &File.mkdir_p!/1)
    log = Path.join(dir, "bw.log")

    put_env(Bw, boards: Enum.map(boards, &{&1, :work}), impl: Bw.CLI)
    put_env(Bw.CLI, env: [{"PATH", @fake_bin <> ":/usr/bin:/bin"}, {"FAKE_BW_LOG", log}])

    %{
      bearer: seeded.pm |> session!() |> bearer!(),
      dir: dir,
      log: log,
      ontic_board: List.last(boards)
    }
  end

  defp calls(log) do
    case File.read(log) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&String.split(&1, "\x1f"))
      {:error, :enoent} -> []
    end
  end

  defp bw_calls(log), do: Enum.reject(calls(log), &match?(["bw-url " <> _], &1))

  @tag spec: "ontic.domains.req.scoped_reads"
  test "work sessions see only work boards across the bw and sources tools", ctx do
    personal = Ontic.TestTmp.board!(Path.join(ctx.dir, "private-board"))
    put_env(Bw, boards: [{ctx.ontic_board, :work}, personal], impl: Bw.CLI)

    assert {:ok, %{"boards" => [work]}} = call_tool(ctx.bearer, "bw.list", %{})
    assert work == ctx.ontic_board
    assert {:tool_error, relative} = call_tool(ctx.bearer, "bw.list", %{"board" => "relative"})
    assert relative =~ work
    refute relative =~ personal

    for {tool, extra} <- [
          {"bw.list", %{}},
          {"bw.show", %{"id" => "app-3k2"}},
          {"bw.create", %{"title" => "Do not file this"}},
          {"bw.update", %{"id" => "app-3k2", "title" => "Do not change this"}},
          {"bw.label", %{"id" => "app-3k2", "add" => ["draft"]}},
          {"bw.comment", %{"id" => "app-3k2", "text" => "Do not post this"}},
          {"bw.close", %{"id" => "app-3k2"}},
          {"bw.reopen", %{"id" => "app-3k2"}},
          {"bw.dep", %{"action" => "add", "blocker" => "app-1", "blocked" => "app-2"}},
          {"bw.history", %{"id" => "app-3k2"}},
          {"sources.read", %{"kind" => "bw", "id" => "app-3k2"}}
        ],
        path <- [personal, Path.join(personal, "subfolder")] do
      assert {:tool_error, "Work profiles never read personal boards."} =
               call_tool(ctx.bearer, tool, Map.put(extra, "board", path))

      refute Bw.add_board_item(path)
    end

    assert calls(ctx.log) == []
  end

  @tag spec: "ontic.domains.req.scoped_reads"
  test "project edits cannot decide a board's domain, and personal wins on disagreement", ctx do
    path = Ontic.TestTmp.board!(Path.join(ctx.dir, "new-board"))
    assert {:ok, ^path} = Bw.add_board_path(:owner, path, :work)
    assert Bw.Boards.domain(path) == :work

    assert {:ok, _} =
             Ontic.Projects.create(:owner, %{
               slug: "private",
               name: "Private",
               domain: :personal
             })

    project = Ontic.Projects.get_by_slug("private", as: :owner)

    assert {:ok, _} =
             Ontic.Projects.update(:owner, project, %{slug: "new-slug", workdir: path})

    assert Bw.Boards.domain(path) == :work

    assert {:error, "Work profiles never read personal boards."} =
             Bw.allow_path(Path.join(path, "child"), {:agent, :work})

    put_env(Bw, boards: [{path, :personal}], impl: Bw.CLI)
    assert Bw.Boards.domain(path) == :personal
    assert {:error, :owner_only} = Bw.set_board_domain({:system, :test}, path, :work)
    assert {:ok, %Bw.Board{domain: :personal}} = Bw.set_board_domain(:owner, path, :personal)
  end

  @tag spec: "ontic.tools.bw_configured_boards"
  test "an unlisted board is refused with one Add this board item; the owner's tap lets it run",
       ctx do
    scratch = Ontic.TestTmp.board!(Path.join(ctx.dir, "scratch-board-17"))

    for _ <- 1..2 do
      assert {:tool_error, message} = call_tool(ctx.bearer, "bw.list", %{"board" => scratch})
      assert message =~ scratch
    end

    assert bw_calls(ctx.log) == []

    assert [item] =
             Repo.all(
               from i in Item,
                 where: i.kind == :proposal and fragment("?->>'board' = ?", i.refs, ^scratch)
             )

    assert item.offers == ["add_board"]
    assert item.refs["requested_domain"] == "work"
    assert {:ok, ^scratch} = Bw.add_board(:owner, item.id, :work)
    assert scratch in Bw.boards()
    assert Repo.all(Bw.Board.paths()) == [scratch]
    assert Repo.get!(Item, item.id).status == :settled

    assert {:ok, %{"tickets" => [%{"id" => "app-3k2"}]}} =
             call_tool(ctx.bearer, "bw.list", %{"board" => scratch})

    assert [["-C", ^scratch, "list", "--json"]] = bw_calls(ctx.log)
  end

  @tag spec: "ontic.tools.bw_configured_boards"
  @tag spec: "ontic.handover.unlisted_board_add_and_retry"
  test "Add board on a failed source's board writes it in the owner's one change and settles its item",
       ctx do
    board = Ontic.TestTmp.board!(Path.join(ctx.dir, "support_desk"))

    assert {:error, reason} = Ontic.Sources.Fetch.bw(board)
    assert reason =~ "#{board} is not on the board list"
    assert reason =~ "Add this board"
    assert Bw.unlisted?(board)
    item = Bw.add_board_item(board)

    assert {:error, :owner_only} = Bw.add_board_path({:system, :backfill}, board)
    assert {:error, "board must be an absolute path."} = Bw.add_board_path(:owner, "triage")
    refute Bw.unlisted?("triage")

    assert {:ok, ^board} = Bw.add_board_path(:owner, board)
    refute Bw.unlisted?(board)

    item = Repo.get!(Item, item.id)
    assert item.status == :settled
    change = Repo.get!(Ontic.Ledger.Change, item.settled_change_id)
    assert {change.actor_kind, change.reason} == {:owner, "Added the board #{board}"}

    changes = Repo.aggregate(Ontic.Ledger.Change, :count)
    assert {:ok, ^board} = Bw.add_board_path(:owner, board)
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == changes

    assert {:ok, _items} = Ontic.Sources.Fetch.bw(board)
    assert [["-C", ^board, "list", "--json", "--all"]] = bw_calls(ctx.log)
  end

  @tag spec: "ontic.tools.bw_configured_boards"
  @tag spec: "ontic.tools.scn.non_board_never_added"
  test "only a git repository with a beadwork branch is a board; the others are refused and never offered",
       ctx do
    plain = Path.join(ctx.dir, "support_desk")
    File.mkdir_p!(plain)
    File.write!(Path.join(plain, "dashboard-a.html"), "<html></html>")
    no_branch = Ontic.TestTmp.board!(Path.join(ctx.dir, "no-branch"), beadwork: false)
    board = Ontic.TestTmp.board!(Path.join(ctx.dir, "real-board"))

    assert {Bw.board?(plain), Bw.board?(no_branch), Bw.board?(board)} == {false, false, true}

    refusals = %{
      plain => "No bw board at #{plain}: it is not a git repository.",
      no_branch => "No bw board at #{no_branch}: its repository has no beadwork branch."
    }

    for {path, refusal} <- refusals do
      refute Bw.unlisted?(path)
      assert {:error, ^refusal} = Bw.add_board_path(:owner, path)
      assert {:tool_error, ^refusal} = call_tool(ctx.bearer, "bw.list", %{"board" => path})
      refute Bw.add_board_item(path)
    end

    assert bw_calls(ctx.log) == []
    assert Repo.all(Bw.Board.paths()) == []

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Added the board #{plain}", fn _change ->
        {:ok, Repo.insert!(%Bw.Board{path: plain})}
      end)

    refute plain in Bw.boards()
    assert Bw.unlisted?(board)
    assert {:ok, ^board} = Bw.add_board_path(:owner, board)
    assert board in Bw.boards()
  end

  @tag spec: "ontic.tools.bw_configured_boards"
  @tag spec: "ontic.platform.reads_never_stall"
  test "a board in a folder macOS holds answers why at once, is never offered, and holds no File call",
       ctx do
    board = Ontic.TestTmp.board!(Path.join(ctx.dir, "held-board"))
    held = Ontic.StuckRead.hold!(board)

    {fast, refusal} = :timer.tc(Bw, :check_board, [board], :millisecond)
    assert fast < 1_000
    assert {:error, message} = refusal

    assert message ==
             "No bw board at #{board}: could not read #{Path.join(board, ".git")}: " <>
               Ontic.Ops.Disk.format_error({:stalled, 5_000}) <> "."

    refute Bw.unlisted?(board)
    assert {:tool_error, ^message} = call_tool(ctx.bearer, "bw.list", %{"board" => board})
    refute Bw.add_board_item(board)
    assert bw_calls(ctx.log) == []
    assert File.dir?(Path.join(board, ".git"))

    Ontic.StuckRead.release!(held)
    assert Bw.board?(board)
  end

  @tag spec: "ontic.tools.bw_configured_boards"
  @tag spec: "ontic.visibility.agent_text_screened"
  @tag :capture_log
  test "an unlisted board whose Add this board item a cut-short screen could not open says to try again",
       ctx do
    scratch = Ontic.TestTmp.board!(Path.join(ctx.dir, "scratch-board-18"))
    unfinished_secrets()

    assert {:tool_error, message} = call_tool(ctx.bearer, "bw.list", %{"board" => scratch})
    assert message =~ "the secret screen did not finish, twice"
    assert bw_calls(ctx.log) == []

    refute Repo.exists?(
             from i in Item,
               where: i.kind == :proposal and fragment("?->>'board' = ?", i.refs, ^scratch)
           )
  end

  @tag spec: "ontic.tools.bw_configured_boards"
  @tag spec: "ontic.tools.bw_links_from_bw_url"
  @tag spec: "ontic.tools.mcp_on_agent_endpoint"
  test "bw commands use -C with BW_CONFIG=/dev/null, stamp pipeline comments, and sanitize bw-url links",
       ctx do
    Ontic.Bw.Store.put_for_test(%{path: ctx.ontic_board, slug: "ontic", domain: :personal}, [])

    assert {:ok, %{"ticket" => %{"id" => "app-3k2", "link" => link, "page" => page}}} =
             call_tool(ctx.bearer, "bw.show", %{"board" => ctx.ontic_board, "id" => "app-3k2"})

    assert link == "https://bw.example.test/ontic/app-3k2"
    assert page == "/tickets/ontic/app-3k2"
    assert Enum.any?(calls(ctx.log), &(&1 == ["bw-url app-3k2 " <> real(ctx.ontic_board)]))

    assert {:ok, _} =
             call_tool(ctx.bearer, "bw.comment", %{
               "board" => ctx.ontic_board,
               "id" => "app-9z1",
               "text" => "## Verify\nVerdict: PASS\nAll checks passed."
             })

    assert File.read!(ctx.log) =~
             ~r/## Verify\nVerdict: PASS\nAll checks passed\.\nSession: [0-9a-f-]+ \(claude\)/

    exe = Path.join(ctx.dir, "bw-url")
    File.write!(exe, "#!/bin/sh\necho \"$FAKE_OUTPUT\"\n")
    File.chmod!(exe, 0o755)

    for output <- ["app-3k2", "https://example.test/a\nextra", "https://user@example.test/a"] do
      put_env(Bw.CLI, env: [{"PATH", ctx.dir}, {"FAKE_OUTPUT", output}])
      assert Bw.CLI.url(ctx.ontic_board, "app-3k2") == :bare
    end

    bin = Path.join(ctx.dir, "config-bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "bw"), ~s(#!/bin/sh\nprintf '%s' "$BW_CONFIG"\n))
    File.chmod!(Path.join(bin, "bw"), 0o755)

    put_env(Bw.CLI, env: [{"PATH", bin <> ":/usr/bin:/bin"}])
    assert Bw.CLI.run(["-C", ctx.ontic_board, "list"]) == {:ok, "/dev/null"}
  end

  @tag spec: "ontic.tools.bw_configured_boards"
  @tag spec: "ontic.tools.argument_aliases"
  test "without a board a ticket is on the project's own, also by another name", ctx do
    assert {:tool_error, none} = call_tool(ctx.bearer, "bw.show", %{"id" => "app-3k2"})
    assert none =~ "no project with a linked board"
    assert none =~ "Board tab, Link board"
    assert none =~ ctx.ontic_board

    project = Repo.get_by!(Ontic.Projects.Project, slug: "triage")
    {:ok, _} = Ontic.Projects.BoardLinks.link(project, ctx.ontic_board)

    for args <- [%{"id" => "app-3k2"}, %{"ticket_ref" => "app-3k2"}] do
      assert {:ok, %{"ticket" => %{"id" => "app-3k2"}}} = call_tool(ctx.bearer, "bw.show", args)
    end

    assert Enum.all?(bw_calls(ctx.log), &(ctx.ontic_board in &1))
  end

  defp real(path) do
    {out, 0} = System.cmd("sh", ["-c", "cd \"$1\" && pwd -P", "sh", path])
    String.trim(out)
  end
end
