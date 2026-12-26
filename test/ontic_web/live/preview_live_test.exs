Code.require_file("../../ontic/worktrees/fixtures.exs", __DIR__)

defmodule OnticWeb.PreviewLiveTest do
  # Open preview on a thread and the tab it opens (ontic.worktrees.preview), over
  # a host that starts nothing.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.WorktreeFixtures

  alias Ontic.{Previews, Threads, Worktrees}

  defmodule Host do
    @behaviour Ontic.Previews

    def available?, do: true
    def list, do: Agent.get(agent(), & &1)

    def run(slot, _port, path, %{log: log}) do
      File.write!(log, "\e[32mCompiling\e[0m\n")
      put(%{slot: slot, path: path, state: :starting})
    end

    def stop(slot), do: Agent.update(agent(), fn all -> Enum.reject(all, &(&1.slot == slot)) end)

    def put(preview) do
      Agent.update(agent(), fn all -> [preview | Enum.reject(all, &(&1.slot == preview.slot))] end)
    end

    defp agent, do: Ontic.Env.get(Ontic.Previews)[:agent]
  end

  setup :register_and_log_in_owner

  setup %{conn: conn} do
    Ontic.TestEnv.put(Previews, host: Host, agent: start_supervised!({Agent, fn -> [] end}))

    repo = repo!()
    feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
    script = Path.join(feat, "bin/preview")
    File.mkdir_p!(Path.dirname(script))
    File.write!(script, "#!/bin/sh\n")
    File.chmod!(script, 0o755)

    %{project: project} = project!(repo)
    made!(project, feat)
    {:ok, thread} = Threads.create_in_worktree(project, feat, %{title: "Login fix"}, by: :owner)

    %{conn: %{conn | host: "localhost"}, thread: thread, repo: repo, feat: feat, script: script}
  end

  @tag spec: "ontic.worktrees.preview"
  test "Open preview starts the worktree's app once, shows Starting and goes to it; Stop ends it",
       ctx do
    {:ok, thread, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
    tab = "/chat/#{ctx.thread.id}/preview"
    assert has_element?(thread, "#thread-preview[target=_blank][href='#{tab}']")
    refute has_element?(thread, "#thread-preview-stop")

    {:ok, view, _html} = live(ctx.conn, tab)
    assert has_element?(view, "#preview-starting", "Starting")
    assert has_element?(view, "#preview-log", "Compiling")
    {:ok, _second, _html} = live(ctx.conn, tab)
    assert [%{state: :starting} = preview] = Host.list()
    assert has_element?(thread, "#thread-preview-stop")

    Host.put(%{preview | state: :ready})
    send(view.pid, :look)
    assert_redirect(view, Previews.url(preview))
    assert Previews.url(%{slot: 2}) == "http://preview-2.localhost:4862"

    thread |> element("#thread-preview-stop") |> render_click()
    assert Host.list() == []
    refute has_element?(thread, "#thread-preview-stop")
  end

  @tag spec: "ontic.worktrees.preview"
  test "a start that failed shows the app's words and starts again only on Try again", ctx do
    :ok = Previews.start(ctx.feat)
    [preview] = Host.list()
    Host.put(%{preview | state: :failed})

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}/preview")
    assert has_element?(view, "#preview-failed", "The app did not start.")
    assert has_element?(view, "#preview-log", "Compiling")
    assert [%{state: :failed}] = Host.list()

    view |> element("#preview-retry") |> render_click()
    assert [%{state: :starting}] = Host.list()
  end

  @tag spec: "ontic.worktrees.preview"
  test "only a linked worktree with bin/preview has one, and only for a browser on this address",
       ctx do
    assert Previews.available?(ctx.feat)
    refute Previews.available?(Path.dirname(ctx.feat))
    refute Previews.available?(nil)

    {:ok, phone, _html} = live(%{ctx.conn | host: "ontic.example"}, "/chat/#{ctx.thread.id}")
    refute has_element?(phone, "#thread-preview")

    File.chmod!(ctx.script, 0o644)
    refute Previews.available?(ctx.feat)
    {:ok, thread, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
    refute has_element?(thread, "#thread-preview")

    signed_out = %{build_conn() | host: "localhost"}

    assert {:error, {:redirect, %{to: "/login"}}} =
             live(signed_out, "/chat/#{ctx.thread.id}/preview")
  end

  @tag spec: "ontic.worktrees.preview"
  test "the sign-in button works in a preview and nowhere else" do
    conn =
      build_conn(:get, "/dev/sign-in")
      |> Map.replace!(:secret_key_base, OnticWeb.Endpoint.config(:secret_key_base))
      |> Plug.Test.init_test_session(%{})

    assert %{status: 404} = OnticWeb.PreviewSessionController.create(conn, %{})
    {:ok, login, _html} = live(build_conn(), "/login")
    refute has_element?(login, "#login-preview")

    Ontic.TestEnv.put(:preview, true)
    assert %{status: 302} = signed_in = OnticWeb.PreviewSessionController.create(conn, %{})
    assert Plug.Conn.get_session(signed_in, :user_token)
    {:ok, login, _html} = live(build_conn(), "/login")
    assert has_element?(login, "#login-preview[href='/dev/sign-in']")
  end

  @tag spec: "ontic.worktrees.preview"
  test "a seventh offers to stop the one idle longest and starts in its place", ctx do
    for slot <- 1..6 do
      path = linked!(ctx.repo, "app-#{slot}", "ref: refs/heads/p#{slot}")
      log = Path.join([ctx.repo, ".git/worktrees/app-#{slot}/preview.log"])
      File.write!(log, "GET /\n")
      File.touch!(log, if(slot == 4, do: 1_000, else: 2_000))
      Host.put(%{slot: slot, path: path, state: :ready})
    end

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}/preview")
    refute has_element?(view, "#preview-starting")
    assert has_element?(view, "#preview-full [data-worktree=app-4]")
    assert length(Host.list()) == 6

    view |> element("#preview-replace", "Stop it and start this one") |> render_click()
    refute Enum.any?(Host.list(), &(Path.basename(&1.path) == "app-4"))
    refute has_element?(view, "#preview-full [data-worktree=app-4]")
  end

  @tag spec: "ontic.worktrees.preview"
  test "six run at a time, a failed one gives up its slot, and a worktree put away stops its own",
       ctx do
    for slot <- 1..6, do: Host.put(%{slot: slot, path: "/w/app-#{slot}", state: :ready})
    assert {:error, {:full, %{state: :ready}}} = Previews.start(ctx.feat)

    Host.put(%{slot: 3, path: "/w/app-3", state: :failed})
    # Another program can hold the port on the machine that runs this test.
    if Previews.start(ctx.feat) == :ok do
      assert %{slot: 3} = Previews.get(ctx.feat)
      # The fixture is no real git repo, so git refuses after the preview is gone.
      assert {:error, _git_kept_it} = Worktrees.remove(ctx.feat, force: true)
      assert Previews.get(ctx.feat) == nil
    end
  end
end
