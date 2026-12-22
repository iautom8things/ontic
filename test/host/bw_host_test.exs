defmodule Ontic.Host.BwHostTest do
  # bw.create and bw.show over /mcp against the real bw, on a temp git repo
  # with no remote as the only configured board, with HOME and XDG_DATA_HOME
  # in tmp, so bw sync has nowhere to push and no real board or registry
  # changes. bw-url, finding no remote, exits 3, so tickets carry no link.
  use OnticWeb.ConnCase, async: false

  import Ontic.ToolsHelpers

  @moduletag :host

  setup :clean_secrets

  setup do
    seeded = seed!()
    root = Ontic.TestTmp.dir!("bw-host")

    {home, xdg, repo} =
      {Path.join(root, "home"), Path.join(root, "xdg"), Path.join(root, "board")}

    Enum.each([home, xdg, repo], &File.mkdir_p!/1)

    env = [
      {"HOME", home},
      {"XDG_DATA_HOME", xdg},
      {"GIT_AUTHOR_NAME", "Ontic test"},
      {"GIT_AUTHOR_EMAIL", "ontic-test@example.test"},
      {"GIT_COMMITTER_NAME", "Ontic test"},
      {"GIT_COMMITTER_EMAIL", "ontic-test@example.test"}
    ]

    run!(repo, env, "git", ["init", "-q", "-b", "main", "."])
    run!(repo, env, "git", ["commit", "-q", "--allow-empty", "-m", "init"])
    run!(repo, env, "bw", ["init"])
    assert run!(repo, env, "git", ["remote"]) == ""

    put_env(Ontic.Bw, boards: [{repo, :work}], impl: Ontic.Bw.CLI)
    put_env(Ontic.Bw.CLI, env: env)

    %{bearer: seeded.pm |> session!() |> bearer!(), repo: repo}
  end

  @tag spec: "ontic.platform.boundary_fakes_and_host_contracts"
  @tag spec: "ontic.attention.bw_index_snapshot"
  test "the supervised index hydrates the real board and applies its next write", %{repo: board} do
    alias Ontic.Bw
    alias Ontic.Bw.{Boards, Store}

    Store.reset!()
    on_exit(&Store.reset!/0)
    Phoenix.PubSub.subscribe(Ontic.PubSub, "bw:tickets")
    assert {:ok, %{"id" => id}} = Bw.create(:owner, board, %{title: "Before"}, links: false)

    assert :ok = Store.refresh_active()
    assert_receive {:bw_board_state, ^board, :ready}
    assert %{"title" => "Before"} = Store.get_detail(board, id)

    assert {:ok, %{"id" => ^id}} = Bw.update(:owner, board, id, %{title: "After"}, links: false)
    assert {:ok, sha} = Boards.head_sha(board)
    assert_receive {:bw_tickets_changed, ^board, [^id], ^sha}
    assert %{"title" => "After"} = Store.get_detail(board, id)
  end

  defp run!(dir, env, command, args) do
    {out, 0} = System.cmd(command, args, cd: dir, env: env, stderr_to_stdout: true)
    String.trim(out)
  end

  @tag spec: "ontic.tools.bw_configured_boards"
  @tag spec: "ontic.platform.boundary_fakes_and_host_contracts"
  @tag spec: "ontic.attention.bw_local_dates"
  test "MCP tools and direct dependency, comment, status, history and export operations use the real board",
       ctx do
    alias Ontic.Bw
    board = ctx.repo

    assert {:ok, %{"ticket" => %{"id" => id} = created}} =
             call_tool(ctx.bearer, "bw.create", %{
               "board" => board,
               "title" => "Rehearse the grader"
             })

    assert created["title"] == "Rehearse the grader"
    refute Map.has_key?(created, "link")

    assert {:ok, %{"ticket" => %{"assignee" => "Reviewer"}}} =
             call_tool(ctx.bearer, "bw.update", %{
               "board" => board,
               "id" => id,
               "assignee" => "Reviewer"
             })

    assert {:ok, %{"ticket" => shown}} =
             call_tool(ctx.bearer, "bw.show", %{"board" => board, "id" => id})

    assert %{"id" => ^id, "title" => "Rehearse the grader", "status" => "open"} = shown
    assert shown["assignee"] == "Reviewer"
    assert {:ok, [%{"id" => ^id, "assignee" => "Reviewer"}]} = Bw.export(:owner, board)

    assert {:ok, %{"tickets" => [%{"id" => ^id}]}} =
             call_tool(ctx.bearer, "bw.list", %{"board" => board})

    assert {:ok, %{"ticket" => %{"labels" => ["needs-owner"]}}} =
             call_tool(ctx.bearer, "bw.label", %{
               "board" => board,
               "id" => id,
               "add" => ["needs-owner"]
             })

    assert {:ok, %{"created" => created_ts}} = Bw.show(:owner, board, id, links: false)
    assert {:ok, [%{"timestamp" => minute} | _]} = Bw.history(:owner, board, id)
    assert {:ok, timestamp} = Ontic.Stamp.parse_local(minute)
    assert {:ok, created_at, _offset} = DateTime.from_iso8601(created_ts)
    assert abs(DateTime.diff(created_at, timestamp)) < 60

    assert {:ok, %{"id" => second}} =
             Bw.create(:owner, board, %{title: "Blocked", parent: id}, links: false)

    assert {:ok, _} = Bw.dep_add(:owner, board, id, second)
    assert {:ok, %{"blocks" => [^second]}} = Bw.show(:owner, board, id, links: false)
    assert {:ok, before} = Bw.history(:owner, board, second)
    assert {:ok, _} = Bw.dep_add(:owner, board, id, second)
    assert {:ok, ^before} = Bw.history(:owner, board, second)
    assert {:ok, _} = Bw.dep_remove(:owner, board, id, second)
    assert {:ok, after_remove} = Bw.history(:owner, board, second)
    assert {:ok, _} = Bw.dep_remove(:owner, board, id, second)
    assert {:ok, ^after_remove} = Bw.history(:owner, board, second)

    assert {:ok, %{"comments" => [%{"text" => "\n--- keep the dash", "author" => "Reviewer"}]}} =
             Bw.comment(:owner, board, second, "--- keep the dash", author: "Reviewer")

    assert {:ok, %{"status" => "deferred"}} = Bw.defer(:owner, board, second, "tomorrow")
    assert {:ok, %{"status" => "open"}} = Bw.undefer(:owner, board, second)

    assert {:ok, %{ticket: %{"status" => "closed"}}} =
             Bw.close(:owner, board, second, reason: "Done")

    assert {:error, "Use reopen to reopen a closed ticket."} =
             Bw.update(:owner, board, second, %{status: "open"})

    assert {:error, "Use reopen to reopen a closed ticket."} =
             Bw.defer(:owner, board, second, "tomorrow")

    assert {:ok, [ticket]} = Bw.export(:owner, board, status: "closed")
    assert %{"id" => ^second, "type" => "task", "parent" => ^id, "created" => _} = ticket
    assert [%{"timestamp" => _}] = ticket["comments"]
    assert {:ok, %{"status" => "open"}} = Bw.reopen(:owner, board, second)
  end
end
