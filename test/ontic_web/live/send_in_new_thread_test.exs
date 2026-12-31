Code.require_file("../../ontic/worktrees/fixtures.exs", __DIR__)

defmodule OnticWeb.SendInNewThreadTest do
  # "Send in a new thread" beside Send, on the fake harness.
  use OnticWeb.ConnCase, async: true, group: :logins
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.send_in_new_thread"

  import Ecto.Query, only: [from: 2]
  import Ontic.RuntimeCase, only: [eventually: 2]
  import Ontic.WorktreeFixtures
  import Phoenix.LiveViewTest

  alias Ontic.{FakeHarness, Repo, Runtime, Threads}
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Child, Thread}
  alias OnticWeb.ThreadLive.Kept

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded, log: fake.log}
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp send_new(view, text, mid),
    do:
      view
      |> element("#composer")
      |> render_hook("send_new", %{"text" => text, "message_id" => mid})

  defp children, do: Repo.all(from t in Thread, where: not is_nil(t.parent_thread_id))

  defp run_jobs, do: for(job <- all_enqueued(worker: Kept), do: Kept.perform(job))

  test "the text opens one thread under this one, which goes on", %{conn: conn, s: s, log: log} do
    {:ok, parent} =
      Threads.create(s.triage, %{title: "Release", model: "sonnet", permission: :run_free},
        by: :owner
      )

    view = page(conn, ~p"/chat/#{parent.id}")

    assert has_element?(
             view,
             "#composer[data-new-thread] #composer-send-new",
             "Send in a new thread"
           )

    refute has_element?(view, "#composer-send-new", "worktree")

    # A double tap, and a try after a lost answer.
    for _ <- 1..3, do: send_new(view, "Check the changelog.", "m-1")
    slug = parent.id
    assert_push_event(view, "draft:sent", %{thread: ^slug, message_id: "m-1"})

    assert [child] = children()
    assert child.parent_thread_id == parent.id
    assert child.title == "Check the changelog."
    assert Map.take(child, picks()) == Map.take(parent, picks())
    assert [job] = all_enqueued(worker: Kept)
    assert job.args["thread"] == child.id

    assert_patched_nowhere(view, parent)
    assert has_element?(view, "#child-toast", "Sent in “Check the changelog.”")
    refute has_element?(view, "#entry-you-m-1")

    assert [:ok] = run_jobs()
    assert eventually(fn -> length(FakeHarness.prompts(log)) == 1 end, 5_000)
    assert Runtime.lookup({:thread, child.id})
    assert Runtime.lookup({:thread, parent.id}) == nil

    view |> element("#child-toast-open") |> render_click()
    assert_patch(view, "/chat/#{child.id}")
  end

  defp picks,
    do: ~w(project_id agent_id harness profile model effort permission service_tier folder)a

  defp assert_patched_nowhere(view, parent),
    do: assert(:sys.get_state(view.pid).socket.assigns.slug == parent.id)

  test "attachments and chips go along from the agent's own chat", %{conn: conn, s: s, log: log} do
    view = page(conn, ~p"/chat/triage-pm")
    view |> element("#composer") |> render_hook("allow_files", %{})

    upload =
      file_input(view, "#composer-image-upload", :files, [
        %{name: "app.log", content: "line\n", type: "text/plain"}
      ])

    render_upload(upload, "app.log")
    assert eventually(fn -> has_element?(view, "#composer-chips [data-chip=file]") end, 5_000)

    view
    |> element("#composer")
    |> render_hook("chip-add", %{
      "kind" => "quote",
      "label" => "You",
      "by" => "owner",
      "body" => "Is it red?"
    })

    send_new(view, "Read the log.", "m-file")
    refute has_element?(view, "#composer-chips")

    opener = "chat:" <> s.pm.id
    assert %Thread{opener: ^opener, parent_thread_id: nil} = child = Child.of("m-file")
    assert [:ok] = run_jobs()
    assert eventually(fn -> length(FakeHarness.prompts(log)) == 1 end, 5_000)

    assert %Row{} = row = Repo.get_by(Row, message_id: "m-file")
    assert hd(FakeHarness.prompts(log))["text"] =~ "> Is it red?"
    assert [file] = Row.images(row.attachments)

    assert Ontic.Attachments.in_scope?(
             file,
             Ontic.Attachments.scope(Repo.get!(Session, row.session_id))
           )

    assert File.read!(file.path) == "line\n"
    assert Repo.get!(Session, row.session_id).thread_id == child.id
  end

  test "what does not open says why, keeps the text and leaves no thread", %{conn: conn, s: s} do
    {:ok, parent} = Threads.create(s.triage, %{title: "Release"}, by: :owner)
    view = page(conn, ~p"/chat/#{parent.id}")

    send_new(view, "/decide We ship on Friday.", "m-1")
    assert has_element?(view, "#composer-error", "That command works in this thread only.")

    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {parent.harness, parent.profile}, true)
    send_new(view, "Check the changelog.", "m-2")
    assert has_element?(view, "#composer-error")

    assert children() == []
    assert all_enqueued(worker: Kept) == []
    refute_push_event(view, "draft:sent", %{message_id: "m-2"})
    refute has_element?(view, "#child-toast")
  end

  test "an answer that was lost with the connection is found again", %{conn: conn, s: s} do
    {:ok, parent} = Threads.create(s.triage, %{title: "Release"}, by: :owner)
    first = page(conn, ~p"/chat/#{parent.id}")
    send_new(first, "Check the changelog.", "m-1")

    view = page(conn, ~p"/chat/#{parent.id}")
    view |> element("#composer") |> render_hook("sent_new", %{"message_id" => "m-never"})
    refute has_element?(view, "#child-toast")
    view |> element("#composer") |> render_hook("sent_new", %{"message_id" => "m-1"})
    assert_push_event(view, "draft:sent", %{message_id: "m-1"})
    assert [_one] = children()
  end

  test "the child of a thread in a worktree waits for its own and says when there is none", %{
    conn: conn
  } do
    repo = repo!()
    %{project: project} = project!(repo)
    path = linked!(repo, "app-fix", "ref: refs/heads/fix")
    {:ok, parent} = Threads.create_in_worktree(project, path, %{title: "Fix"}, by: :owner)

    view = page(conn, ~p"/chat/#{parent.id}")
    assert has_element?(view, "#composer-send-new", "In its own worktree, from main.")
    send_new(view, "Check the changelog.", "m-1")

    assert [%{worktree_state: :pending, worktree: nil, worktree_branch: "thread/" <> _} = child] =
             children()

    assert_enqueued(worker: Ontic.Jobs.WorktreeCreate, args: %{repo: repo, thread_id: child.id})
    assert [{:snooze, _}] = run_jobs()

    child_view = page(conn, ~p"/chat/#{child.id}")
    assert has_element?(child_view, "#entry-you-m-1", "Starting")
    {:ok, _} = Threads.worktree_made(child, {:error, "The disk is full."})
    assert [{:snooze, _}] = run_jobs()

    assert eventually(
             fn ->
               has_element?(child_view, "#entry-you-m-1", "could not be made: The disk is full.")
             end,
             5_000
           )
  end

  test "a worker's thread offers it nowhere", %{conn: conn, s: s} do
    worker = Ontic.ToolsHelpers.session!(s.pm, %{kind: :worker, ticket_ref: "demo-1"})
    view = page(conn, ~p"/chat/#{worker.ticket_ref}")
    assert has_element?(view, "#composer")
    refute has_element?(view, "#composer-more")
    send_new(view, "Check the changelog.", "m-1")
    assert Child.of("m-1") == nil
  end
end
