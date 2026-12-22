defmodule Ontic.Bw.BridgeTest do
  use Ontic.DataCase, async: true
  @moduletag :bw

  alias Ontic.Bw
  alias Ontic.Bw.Bridge
  alias Ontic.Bw.Bridge.{GitHubIssues, Intent, Linear, Link}
  alias Ontic.Repo
  @behaviour Bw

  setup do
    board = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("bridge"), "repo"))
    tickets = start_supervised!({Agent, fn -> %{} end})
    Ontic.TestEnv.put(Bw, boards: [board], impl: __MODULE__)
    Ontic.TestEnv.put(__MODULE__, tickets)

    %{
      config: %{
        board: board,
        domain: :personal,
        adapter: GitHubIssues,
        scope: "org/repo",
        token: "test"
      },
      tickets: tickets
    }
  end

  @impl Bw
  def url(_, _), do: :bare

  @impl Bw
  def run(["-C", _, "list" | _]) do
    {:ok, Jason.encode!(Ontic.Env.get(:recovered_tickets, []))}
  end

  def run(["-C", _, command | args]) do
    ticket =
      Agent.get_and_update(Ontic.Env.fetch!(__MODULE__), fn tickets ->
        {id, title} =
          case {command, args} do
            {"create", [title | _]} -> {"bw-#{map_size(tickets) + 1}", title}
            {"show", [id | _]} -> {id, Map.fetch!(tickets, id)}
            {"update", [id, "--json", "--title", title]} -> {id, title}
          end

        {%{"id" => id, "title" => title}, Map.put(tickets, id, title)}
      end)

    {:ok, Jason.encode!(ticket)}
  end

  defp poll(config, plug), do: Bridge.poll(Map.put(config, :plug, plug))

  defp github(title) do
    fn %{method: "GET", request_path: "/repos/org/repo/issues"} = conn ->
      Req.Test.json(conn, [%{number: 12, title: title}])
    end
  end

  defp imported(config) do
    assert :ok = poll(config, github("first"))
    Repo.get_by!(Link, board_uuid: Bw.Identity.ensure!(config.board).id)
  end

  defp edit(config, title) do
    assert {:ok, _} = Bw.update(:owner, config.board, "bw-1", %{title: title}, links: false)
  end

  @tag spec: "ontic.worktrees.bridge"
  test "a tracker cannot poll a board in another domain", %{config: config} do
    never = fn _ -> flunk("unexpected network request") end
    assert {:error, :unlisted_board} = poll(%{config | domain: :work}, never)
    Ontic.TestEnv.put(Bw, boards: [{config.board, :work}], impl: __MODULE__)
    assert {:error, :wrong_domain} = poll(config, never)
  end

  @tag spec: "ontic.worktrees.bridge"
  test "a finding or failed screen keeps titles out of storage and writes", %{
    config: config,
    tickets: tickets
  } do
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.FoundSecrets)
    assert :ok = poll(config, github("ghp_example"))
    assert Repo.get_by(Link, board_uuid: Bw.Identity.ensure!(config.board).id) == nil
    assert Agent.get(tickets, & &1) == %{}
    link = imported(config)
    assert {:ok, _} = Bridge.set_outbound(:owner, link.id, true)
    assert :ok = poll(config, github("ghp_example"))
    assert Agent.get(tickets, & &1) == %{"bw-1" => "first"}
    edit(config, "ghp_example")
    assert :ok = poll(config, github("first"))
    refute Intent.pending(link.id)
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.UnfinishedSecrets)
    edit(config, "local")
    assert :ok = poll(config, github("first"))
    refute Intent.pending(link.id)
  end

  @tag spec: "ontic.worktrees.bridge"
  test "a redirect cannot forward the tracker credential" do
    plug = fn %{host: "api.github.com"} = conn ->
      conn
      |> Plug.Conn.put_resp_header("location", "https://example.org/issues")
      |> Plug.Conn.send_resp(302, "")
    end

    assert {:error, {:http, 302}} =
             Bridge.HTTP.request(%{plug: plug},
               url: "https://api.github.com/issues",
               auth: {:bearer, "test"}
             )
  end

  @tag spec: "ontic.worktrees.bridge"
  test "both trackers stop on revoked credentials and rate limits", %{config: config} do
    denied = Map.put(config, :plug, &Plug.Conn.send_resp(&1, 401, ""))
    assert {:error, :revoked} = GitHubIssues.pull(denied, nil)
    assert {:error, :revoked} = Linear.pull(denied, nil)

    limited =
      Map.put(config, :plug, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("x-ratelimit-remaining", "0")
        |> Plug.Conn.send_resp(403, "")
      end)

    assert {:error, :rate_limited} = GitHubIssues.lookup(limited, "12")
  end

  @tag spec: "ontic.worktrees.bridge"
  test "a configured poller reads its credential and requests the listed board", %{config: config} do
    parent = self()

    source =
      config
      |> Map.delete(:token)
      |> Map.merge(%{
        token_env: "HOME",
        plug: fn conn ->
          send(
            parent,
            {:polled, conn.request_path, Plug.Conn.get_req_header(conn, "authorization")}
          )

          Req.Test.json(conn, [])
        end
      })

    Ontic.TestEnv.put(Bridge, [source])
    [child] = Bridge.Poller.children()
    start_supervised!(child)
    expected = "Bearer " <> System.fetch_env!("HOME")
    assert_receive {:polled, "/repos/org/repo/issues", [^expected]}
  end

  @tag spec: "ontic.worktrees.bridge"
  test "a stalled poll holds no board writer and the same connection cannot overlap", %{
    config: config
  } do
    imported(config)
    parent = self()

    task =
      Task.async(fn ->
        poll(config, fn conn ->
          send(parent, :waiting)

          receive do
            :resume -> github("remote").(conn)
          end
        end)
      end)

    assert_receive :waiting, to_timeout(second: 5)
    assert {:error, :busy} = poll(config, github("first"))
    edit(config, "local")
    assert {:error, :title_changed} = Bw.import_title(config.board, "bw-1", "first", "remote")
    send(task.pid, :resume)
    assert :ok = Task.await(task)
    assert {:ok, %{"title" => "local"}} = Bw.show(:owner, config.board, "bw-1", links: false)
  end

  @tag spec: "ontic.worktrees.bridge"
  test "GitHub pages count PRs, skip them and import edits only once", %{
    config: config,
    tickets: tickets
  } do
    for title <- ["first", "second", "second"] do
      assert :ok =
               poll(config, fn conn ->
                 case URI.decode_query(conn.query_string)["page"] do
                   nil -> Req.Test.json(conn, %{number: 12, title: title})
                   "1" -> Req.Test.json(conn, List.duplicate(%{pull_request: %{}}, 100))
                   "2" -> github(title).(conn)
                 end
               end)
    end

    assert Agent.get(tickets, & &1) == %{"bw-1" => "second"}
  end

  @tag spec: "ontic.worktrees.bridge"
  test "offline work survives conflicts, revoked credentials, rate limits and unlink", %{
    config: config,
    tickets: tickets
  } do
    link = imported(config)
    assert {:error, :owner_required} = Bridge.set_outbound(:agent, link.id, true)
    assert {:error, :offline} = poll(config, &Req.Test.transport_error(&1, :timeout))
    edit(config, "local")
    assert :ok = poll(config, github("first"))
    assert {:ok, _} = Bridge.set_outbound(:owner, link.id, true)
    assert :ok = poll(config, github("different"))
    assert {:error, :rate_limited} = poll(config, &Plug.Conn.send_resp(&1, 429, ""))
    assert {:error, :revoked} = poll(config, &Plug.Conn.send_resp(&1, 401, ""))
    assert {:ok, _} = Bridge.unlink(:owner, link.id)
    assert :ok = poll(config, github("another"))
    assert Link.active(link.board_uuid) == []
    assert Agent.get(tickets, & &1) == %{"bw-1" => "local"}
  end

  @tag spec: "ontic.worktrees.bridge"
  test "a timeout after success reconciles by lookup before replay and suppresses the echo", %{
    config: config
  } do
    link = imported(config)
    edit(config, "local")
    assert {:ok, _} = Bridge.set_outbound(:owner, link.id, true)

    assert {:error, :offline} =
             poll(config, fn
               %{method: "GET", request_path: "/repos/org/repo/issues/12"} = conn ->
                 Req.Test.json(conn, %{number: 12, title: "first"})

               %{method: "PATCH"} = conn ->
                 assert %Intent{title: "local"} = Intent.pending(link.id)
                 {:ok, body, conn} = Plug.Conn.read_body(conn)
                 assert Jason.decode!(body) == %{"title" => "local"}
                 Req.Test.transport_error(conn, :timeout)

               conn ->
                 github("first").(conn)
             end)

    assert :ok =
             poll(config, fn
               %{method: "GET", request_path: "/repos/org/repo/issues/12"} = conn ->
                 Req.Test.json(conn, %{number: 12, title: "local"})

               conn ->
                 github("first").(conn)
             end)

    refute Intent.pending(link.id)
    assert Repo.reload!(link).baseline == "local"
    assert :ok = poll(config, github("local"))
  end

  @tag spec: "ontic.worktrees.bridge"
  test "Linear follows cursors, checks the team, writes once and rejects partial results", %{
    config: config
  } do
    config = %{config | adapter: Linear, scope: "team"}
    item = %{id: "issue", title: "first", team: %{id: "team"}}
    parent = self()

    plug = fn team, conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      data =
        case Jason.decode!(body)["variables"] do
          %{"after" => nil} ->
            %{team: %{issues: %{nodes: [], pageInfo: %{hasNextPage: true, endCursor: "next"}}}}

          %{"after" => "next"} ->
            %{team: %{issues: %{nodes: [item], pageInfo: %{hasNextPage: false}}}}

          %{"id" => "issue", "title" => "local"} ->
            send(parent, :mutation)
            %{issueUpdate: %{success: true, issue: %{item | title: "local"}}}

          %{"id" => "issue"} ->
            %{issue: %{item | team: %{id: team}}}
        end

      Req.Test.json(conn, %{data: data})
    end

    assert :ok = poll(config, &plug.("team", &1))
    link = Repo.get_by!(Link, board_uuid: Bw.Identity.ensure!(config.board).id)
    edit(config, "local")
    {:ok, _} = Bridge.set_outbound(:owner, link.id, true)

    assert {:error, :wrong_issue} =
             Linear.lookup(Map.put(config, :plug, &plug.("different", &1)), "issue")

    assert :ok = poll(config, &plug.("different", &1))
    refute_received :mutation
    assert :ok = poll(config, &plug.("team", &1))
    assert_received :mutation
    refute_received :mutation
    assert Repo.reload!(link).baseline == "local"

    assert {:error, :rate_limited} =
             poll(
               config,
               &Req.Test.json(&1, %{errors: [%{extensions: %{code: "RATELIMITED"}}], data: %{}})
             )
  end

  @tag spec: "ontic.worktrees.bridge"
  test "shared board paths cannot transfer approval to another domain", %{config: config} do
    personal = Path.join(config.board, "personal")
    work = Path.join(config.board, "work")
    File.mkdir_p!(personal)
    File.mkdir_p!(work)
    assert Bw.Identity.ensure!(personal).id == Bw.Identity.ensure!(work).id
    Ontic.TestEnv.put(Bw, boards: [personal], impl: __MODULE__)
    config = %{config | board: personal}
    link = imported(config)
    {:ok, _} = Bridge.set_outbound(:owner, link.id, true)
    edit(config, "private")
    never = fn _ -> flunk("cross-domain request") end
    Ontic.TestEnv.put(Bw, boards: [{personal, :personal}, {work, :work}], impl: __MODULE__)
    other = %{config | board: work, domain: :work}
    assert {:error, :wrong_domain} = poll(config, never)
    assert {:error, :wrong_domain} = poll(other, never)
    Ontic.TestEnv.put(Bw, boards: [{work, :work}], impl: __MODULE__)
    assert {:error, :wrong_domain} = poll(other, never)
    assert Bridge.links(work) == []
    refute Intent.pending(link.id)
  end

  @tag spec: "ontic.worktrees.bridge"
  test "request options supply the test plug and unsafe URLs never reach it", %{config: config} do
    Req.Test.stub(Ontic.Req, fn %{host: "api.github.com", request_path: "/repos/org/repo/issues"} =
                                  conn ->
      Req.Test.json(conn, [])
    end)

    assert {:ok, [], nil} = GitHubIssues.pull(config, nil)
    never = Map.put(config, :plug, fn _ -> flunk("invalid request reached transport") end)

    for url <- [
          "http://api.github.com/issues",
          "https://example.org/issues",
          "https://api.github.com:444/issues",
          "https://api.github.com@example.org",
          "https://user@api.linear.app/graphql",
          nil
        ] do
      assert {:error, :invalid_url} = Bridge.HTTP.request(never, url: url)
    end

    for scope <- [nil, 1, "org", "org/..", "a/b/c", "o/r?x", "-o/repo", "o/r%2F"] do
      source = %{never | scope: scope}
      assert {:error, :invalid_scope} = Bridge.poll(source)
      assert {:error, :invalid_scope} = GitHubIssues.pull(source, nil)
      assert {:error, :invalid_scope} = GitHubIssues.lookup(source, "12")
    end

    for id <- [nil, 1, "0", "-1", "12/pulls", "1?query", "01"] do
      assert {:error, :invalid_id} = GitHubIssues.lookup(never, id)
      assert {:error, :invalid_id} = GitHubIssues.apply(never, %{id: id, title: "x"})
    end
  end
end
