defmodule Ontic.Fleet.Copies.ArchiveTest do
  # The threads of a retired machine, made from its copies, read and gone on with.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_archive"

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{
    Artifacts,
    ClaudeTranscript,
    FakeHarness,
    Instances,
    Projects,
    Repo,
    Runtime,
    TestEnv,
    Threads
  }

  alias Ontic.Fleet.Copies.{Archive, Kept, KeptFile, Pieces, Unpacked}
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Antigravity
  alias Ontic.Jobs.KeptThreads
  alias Ontic.Projects.Instance
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Away, Place}
  alias OnticWeb.ThreadLive.Thread, as: Page

  @at "2026-12-09T09:00:00.000000Z"
  @retired ~U[2026-12-20 10:00:00.000000Z]

  setup do
    TestEnv.put(Instances.Config, domains: [:work, :personal], lifetime: :lasting)
    state = Ontic.TestTmp.dir!("archive")
    TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.get(Ontic.Paths), :state, state))
    TestEnv.put(Antigravity, home: Path.join(state, ".gemini"))
    Repo.insert!(%Instance{name: "annex", host: "annex", self: false, retired_at: @retired})
    :ok
  end

  defp uuid, do: Ecto.UUID.generate(version: 7)

  defp keep!(kind, key, body, domain \\ :personal) do
    Repo.insert!(
      %Kept{
        machine: "annex",
        kind: kind,
        key: key,
        domain: domain,
        version: "1",
        sha256: "x",
        body: Jason.encode!(body),
        at: @retired
      },
      on_conflict: {:replace, [:body]},
      conflict_target: [:machine, :kind, :key]
    )
  end

  defp thread!(fields \\ %{}, domain \\ :personal) do
    id = fields["id"] || uuid()

    body = %{
      "title" => "Order the paint",
      "harness" => "claude",
      "profile" => "personal",
      "permission" => "ask",
      "started_by" => "owner",
      "inserted_at" => @at,
      "updated_at" => @at
    }

    keep!("thread", id, Map.merge(body, fields), domain)
    id
  end

  defp session!(thread, fields \\ %{}) do
    id = uuid()

    body = %{
      "kind" => "chat",
      "thread_id" => thread,
      "harness" => "claude",
      "profile" => "personal",
      "harness_session_id" => id,
      "cwd" => "/there/paint",
      "started_at" => @at,
      "inserted_at" => @at,
      "updated_at" => @at
    }

    keep!("session", id, Map.merge(body, fields))
    id
  end

  defp file!(kind, key, name, bytes) do
    :ok = KeptFile.put_piece!("annex", kind, key, 0, bytes)

    KeptFile.keep!("annex", kind, key, %{
      harness: nil,
      domain: :personal,
      name: name,
      folder: "there",
      size: byte_size(bytes),
      pieces: [Pieces.sha(bytes)]
    })
  end

  defp conversation(words),
    do: Jason.encode!(ClaudeTranscript.prompt(words, "2026-12-09T09:00:00Z")) <> "\n"

  defp said(thread) do
    page = thread |> Place.last() |> Page.window(nil, nil)
    for %{role: :user, text: text} <- page.messages, do: text
  end

  defp unpacked, do: Path.wildcard(Path.join([Ontic.Paths.state_dir(), "unpacked", "annex", "*"]))

  test "its threads stand here once, the pinned ones first, and one of this machine stays" do
    {:ok, mine} = Threads.create_standalone(%{title: "Mine", harness: :claude}, by: :owner)
    thread!(%{"id" => mine.id, "title" => "Theirs"})
    pinned = thread!(%{"pinned_at" => @at, "harness" => "not-known-here", "title" => "Pinned"})
    old = thread!()
    session!(old)
    moved = thread!(%{"away" => %{"state" => "gone", "instance" => Instances.name()}})

    for _twice <- 1..2, do: assert(:ok = perform_job(KeptThreads, %{machine: "annex"}))
    assert Threads.get(mine.id).title == "Mine"
    assert Threads.get(moved) == nil
    assert %{title: "Pinned", settled_at: nil, pinned_at: %DateTime{}} = Threads.get(pinned)
    assert %{title: "Order the paint", settled_at: @retired} = thread = Threads.get(old)
    assert %{status: :ended, cwd: "/there/paint", thread_id: ^old} = Place.last(thread)
    assert Archive.machine(thread) == "annex"

    # Nothing starts in it, and it goes nowhere.
    agent = Ontic.Agents.get(thread.agent_id)
    assert {:error, :archived} = Runtime.start_session(agent, thread_id: old)
    assert {:error, "This thread is kept from annex" <> _} = Place.go(thread, nil, :own)
    to = %{move: uuid(), instance: "studio", project: nil}
    assert {:error, "This thread is kept from annex" <> _} = Away.leave(thread, to)
  end

  test "how full its context was and when it was compacted come with it, and again when that changed" do
    thread = thread!()
    told = %{"fill" => %{"used" => 5, "window" => 9}, "compactions_total" => 1}
    id = session!(thread, told)
    Archive.put("annex")

    assert %{fill: %{"used" => 5}, compactions: nil, compactions_total: 1} =
             Repo.get!(Session, id)

    %{body: body} = Repo.get_by!(Kept, kind: "session", key: id)

    newer = %{
      "fill" => %{"used" => 7},
      "compactions" => [%{"id" => "c-2"}],
      "compactions_total" => 2,
      "compactions_backfilled_at" => @at
    }

    keep!("session", id, body |> Jason.decode!() |> Map.merge(newer))
    Archive.put("annex")

    assert %{fill: %{"used" => 7}, compactions: [%{"id" => "c-2"}], compactions_total: 2} =
             session = Repo.get!(Session, id)

    assert %DateTime{} = session.compactions_backfilled_at
  end

  test "it stands in the same project here, unless it is of another domain" do
    {:ok, project} = Projects.create(:owner, %{name: "Paint", domain: :work})
    there = %{"project" => %{"slug" => project.slug, "domain" => "work", "repo_key" => nil}}
    work = thread!(there, :work)
    personal = thread!(there, :personal)
    :ok = Archive.put("annex")
    assert Threads.get(work).project_id == project.id
    assert %{project_id: nil, domain: :personal} = Threads.get(personal)
  end

  test "its conversation is unpacked when it is read, and again after a week" do
    id = thread!()
    session = session!(id)
    file!("transcript", "claude:#{session}", session <> ".jsonl", conversation("Blue"))
    # It was changed there, and not only longer.
    file!("transcript", "claude:#{session}#2", session <> ".jsonl", conversation("Green"))
    :ok = Archive.put("annex")
    assert unpacked() == []
    assert said(Threads.get(id)) == ["Green"]
    assert [path] = unpacked()
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600

    Unpacked.sweep()
    assert unpacked() == [path]
    Unpacked.sweep(System.os_time(:second) + 8 * 24 * 60 * 60)
    assert unpacked() == []
    assert said(Threads.get(id)) == ["Green"]
  end

  test "a damaged copy is not shown as if it were the conversation" do
    id = thread!()
    session = session!(id)
    file!("transcript", "claude:#{session}", session <> ".jsonl", conversation("Blue"))
    :ok = KeptFile.put_piece!("annex", "transcript", "claude:#{session}", 0, "other")
    :ok = Archive.put("annex")

    assert ExUnit.CaptureLog.capture_log(fn -> assert said(Threads.get(id)) == [] end) =~
             "damaged"

    assert unpacked() == []
  end

  test "an artifact its thread made opens from its newest copy, and no other file of this machine" do
    id = thread!()
    session = session!(id)
    here = Path.join(Ontic.TestTmp.dir!("made"), "plan.md")
    File.write!(here, "# Of this machine")
    [page, lost, other, scratch] = for _ <- 1..4, do: uuid()

    for {artifact, by} <- [{page, session}, {lost, session}, {other, uuid()}, {scratch, session}] do
      own? = artifact == scratch

      keep!("artifact_record", artifact, %{
        "name" => "Plan #{artifact}",
        "props" => %{
          "provider" => if(own?, do: "file", else: "field_note"),
          "content_type" => if(own?, do: "html", else: "markdown"),
          "path" => if(own?, do: "/tmp/draft.html", else: here),
          "session_id" => session,
          "turn_seq" => 1,
          "last_published_at" => @at
        },
        "made" => [%{"session_id" => by, "turn" => 1}],
        "inserted_at" => @at,
        "updated_at" => @at
      })
    end

    for {text, day} <- [{"# First", 10}, {"# Second", 11}] do
      key = "artifact:#{page}:#{Pieces.sha(text)}"
      file!("artifact", key, "plan.md", text)
      at = DateTime.new!(Date.new!(2026, 12, day), ~T[09:00:00.000000])
      Repo.update_all(from(k in Kept, where: k.key == ^key), set: [at: at])
    end

    for _twice <- 1..2, do: :ok = Archive.put("annex")
    none = fn _session, _call -> nil end
    keys = for row <- Artifacts.list({:thread, {:thread, id}}), do: row.key
    assert Enum.sort(keys) == Enum.sort(["n-" <> page, "n-" <> lost])
    row = Artifacts.get("n-" <> page)
    refute File.exists?(row.path)
    assert {:ok, %{source: "# Second"}} = Artifacts.preview(row, none)
    assert {:error, _words} = Artifacts.preview(Artifacts.get("n-" <> lost), none)

    :ok = Archive.hide("annex")
    assert Artifacts.get("n-" <> page) == nil
    :ok = Archive.put("annex")
    assert Artifacts.get("n-" <> page)
  end

  test "what a widget was drawn from comes from its copy" do
    session = thread!() |> session!()
    name = Pieces.sha("call-1") <> ".json"
    file!("part", "part:#{session}:#{name}", name, ~s({"kind": "html"}))
    :ok = Archive.put("annex")
    assert Artifacts.KeptInputs.read(session, "call-1") == %{"kind" => "html"}
    assert Artifacts.KeptInputs.read(session, "call-2") == nil
  end

  test "while the link is on, its threads are in no list here" do
    id = thread!(%{"pinned_at" => @at})
    :ok = Archive.put("annex")
    ids = fn opts -> Enum.map(Threads.list_standalone(opts), & &1.id) end
    assert id in ids.([])
    :ok = Archive.hide("annex")
    refute id in ids.([])
    assert id in ids.(archived: true)
    peer = %{name: "annex", enabled: true, status: :online, allowed_domains: [:personal]}
    :ok = Ontic.Fleet.Store.replace([peer])
    refute id in ids.(archived: true)

    :ok = Ontic.Fleet.Store.replace([])
    :ok = Archive.put("annex")
    assert id in ids.([])
  end

  describe "going on" do
    setup :register_and_log_in_owner

    setup do
      owner = self()
      Ontic.ToolsHelpers.clean_secrets(%{})
      Ontic.ToolsHelpers.seed!()
      FakeHarness.setup()
      on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    end

    test "Continue goes on with the whole conversation in one new thread" do
      id = thread!()
      session = session!(id)
      words = conversation("Blue")
      file!("transcript", "claude:#{session}", session <> ".jsonl", words)
      :ok = Archive.put("annex")
      thread = Threads.get(id)
      assert Archive.comes(thread) == :all

      assert {:ok, made} = Archive.go_on(thread)
      assert made.title == "Order the paint"
      assert made.id != id
      assert Place.comes(made) == :all
      was = Place.last(made)
      assert was.harness_session_id == session
      assert File.read!(was.pointer["store"]) == words
      assert Away.from(was) == "annex"

      assert %{"state" => "kept", "slug" => slug} = Threads.get(id).away
      assert slug == made.id
      assert {:ok, %{id: ^slug}} = Archive.go_on(thread)
      assert {:ok, %{id: ^slug}} = Archive.go_on(Threads.get(id))

      # Made once more, it keeps the way to the thread it went on as.
      :ok = Archive.put("annex")
      assert Threads.get(id).away["slug"] == slug
    end

    test "a database of Antigravity goes where Antigravity looks, and never over one there" do
      id = thread!(%{"harness" => "antigravity", "profile" => "default"})
      session = session!(id, %{"harness" => "antigravity", "profile" => "default"})
      file!("antigravity_store", "store:#{session}", session <> ".db", "a database")
      :ok = Archive.put("annex")
      thread = Threads.get(id)
      assert Archive.comes(thread) == :all
      assert {:ok, made} = Archive.go_on(thread)
      was = Place.last(made)

      assert was.harness_session_id == session
      assert File.read!(AgyStore.path(Antigravity.home(), session)) == "a database"
      assert Place.comes(made) == :all

      # A second one of the same conversation finds it there, and takes a copy of its own.
      other = thread!(%{"harness" => "antigravity", "profile" => "default"})
      fields = %{"harness" => "antigravity", "harness_session_id" => session}
      session!(other, fields)
      :ok = Archive.put("annex")
      File.write!(AgyStore.path(Antigravity.home(), session), "it went on")
      assert {:ok, made} = Archive.go_on(Threads.get(other))
      assert Place.last(made).harness_session_id == nil
      assert File.read!(AgyStore.path(Antigravity.home(), session)) == "it went on"
    end

    test "with no copy of its conversation it goes on from the last summary" do
      id = thread!()
      session = session!(id)
      said = %{"session_id" => session, "inserted_at" => @at, "summary" => "We chose blue."}
      keep!("checkpoint", uuid(), said)
      later = %{said | "inserted_at" => "2026-12-10T09:00:00.000000Z", "summary" => "Now green."}
      keep!("checkpoint", uuid(), later)
      :ok = Archive.put("annex")
      thread = Threads.get(id)
      assert Archive.comes(thread) == :summary
      assert {:ok, made} = Archive.go_on(thread)
      assert Place.last(made).harness_session_id == nil
      assert Repo.get_by!(Ontic.Context.Checkpoint, thread_id: made.id).summary == "Now green."
    end

    test "the page says whose thread it is and offers Continue in place of the field", %{
      conn: conn
    } do
      id = thread!()
      session = session!(id)
      file!("transcript", "claude:#{session}", session <> ".jsonl", conversation("Blue"))
      :ok = Archive.put("annex")
      {:ok, view, _html} = live(conn, "/chat/#{id}")
      assert has_element?(view, "#kept-thread", "Archived from annex on Dec 20")
      assert has_element?(view, "#thread-kept", "Archived")
      assert has_element?(view, "#thread-retired", "Retired")
      refute has_element?(view, "#thread-tucked")
      assert has_element?(view, "#kept-thread", "The whole conversation goes along.")
      refute has_element?(view, "#composer")
      refute has_element?(view, "#permission-switch")
      view |> element("#workbench-toggle") |> render_click()
      assert has_element?(view, "#workbench-list")
      refute has_element?(view, "#thread-meters")
      assert has_element?(view, "#thread-info")
      assert has_element?(view, "#thread-machine", "annex")
      view |> element("#kept-continue", "Continue in new thread") |> render_click()
      {path, _flash} = assert_redirect(view, 5_000)
      assert path == "/chat/" <> Threads.get(id).away["slug"]

      {:ok, view, _html} = live(conn, "/chat/#{id}")
      assert has_element?(view, "#kept-thread", "Went on as a new thread on #{Instances.name()}.")
      assert has_element?(view, "#kept-open[href='#{path}']")
      refute has_element?(view, "#kept-continue")
      {:ok, view, _html} = live(conn, path)
      assert eventually(fn -> has_element?(view, "#composer") end, 5_000)
      assert has_element?(view, "#permission-switch")
      view |> element("#workbench-toggle") |> render_click()
      assert has_element?(view, "#thread-meters")
    end

    test "the page says so when only a summary goes on", %{conn: conn} do
      id = thread!()
      session = session!(id)
      said = %{"session_id" => session, "inserted_at" => @at, "summary" => "We chose blue."}
      keep!("checkpoint", uuid(), said)
      other = thread!()
      session!(other)
      :ok = Archive.put("annex")
      {:ok, view, _html} = live(conn, "/chat/#{id}")

      assert has_element?(
               view,
               "#kept-thread",
               "goes on from a summary, not from the whole"
             )

      {:ok, view, _html} = live(conn, "/chat/#{other}")

      assert has_element?(
               view,
               "#kept-thread",
               "was not copied, so the new thread starts without it"
             )
    end
  end
end
