defmodule Ontic.SharedToolsTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers,
    only: [
      bearer!: 1,
      call_tool: 3,
      ctx: 1,
      put_env: 2,
      session!: 1,
      unfinished_secrets: 0
    ]

  import Ontic.Repo.Dialect, only: [query_error: 0]

  alias Ontic.{Activity, Ledger, Paths, Projects, Repo, Runtime, Shared, Stamp, Tools}
  alias Ontic.Sessions.Session
  alias Ontic.Shared.Doc

  @name "plans/a.md"
  @bad_name "Name a file inside the shared folder, such as plans/rollout.md."

  setup do
    paths = Application.fetch_env!(:ontic, Paths)
    put_env(Paths, Keyword.put(paths, :state, Ontic.TestTmp.dir!("shared-state")))
    :ok
  end

  @tag spec: "ontic.tools.shared_write"
  test "shared.write records the calling turn, updates history on replacement, survives stop, and refuses deletes",
       %{seeded: s} do
    id = start!(s.pm, kind: :chat)
    await_event(id, {:session_started, _})
    {pid, monitor} = monitor!(id)
    first = Repo.get!(Session, id)
    second = session!(s.chief)
    root = Paths.shared_dir(s.triage.slug)
    refute File.exists?(root)

    text = "A handoff for the next agent.\n"
    path = Path.join(root, @name)
    sha = :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)
    bytes = byte_size(text)
    answer = %{path: path, name: @name, sha: binary_part(sha, 0, 12), bytes: bytes}
    assert write(first, @name, text) == {:ok, answer}
    assert File.read!(path) == text

    assert %Doc{project_id: project_id, name: @name, sha256: ^sha, bytes: ^bytes} =
             doc = Doc.get(s.triage.id, @name)

    assert project_id == s.triage.id
    assert doc.session_id == first.id
    assert [%{op: "INSERT", old: nil}] = history(doc)
    assert {:ok, real} = Ontic.Files.realpath(path)
    assert Shared.writer(real) == {:written, "Triage PM", doc.written_at}

    assert :ok = Runtime.end_session(id)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5_000
    assert File.read!(path) == text

    doc = age_writer!(doc)
    next_text = "An updated handoff.\n"
    assert {:ok, %{replaced: replaced}} = write(second, @name, next_text, s.triage.slug)
    assert replaced == "Replaced the version Triage PM wrote #{Stamp.at(doc.written_at)}."
    assert File.read!(path) == next_text
    assert %{old: %{"agent_id" => first_agent}} = Enum.find(history(doc), &(&1.op == "UPDATE"))
    assert first_agent == doc.agent_id

    assert_raise query_error(), fn ->
      Repo.query!("DELETE FROM shared_docs", [], mode: :savepoint, write: true)
    end

    assert Repo.aggregate(Doc, :count) == 1

    call = Activity.call("mcp__ontic__shared_write", %{"name" => @name})
    assert Activity.words(call) == "Wrote shared/#{@name}"
    assert Activity.words(call, :running) == "Writing shared/#{@name}"
  end

  @tag spec: "ontic.tools.shared_write"
  test "shared.write refuses unfinished secret screens, path traversal/symlinks, and cross-domain projects",
       %{seeded: s} do
    session = session!(s.pm)
    root = Paths.shared_dir(s.triage.slug)
    outside = Ontic.TestTmp.dir!("shared-outside")
    absolute = Path.join(outside, "absolute.md")
    File.mkdir_p!(root)
    File.ln_s!(outside, Path.join(root, "link"))

    for name <- ["", "../x", absolute, "link/x"] do
      assert write(session, name, "Keep this inside.") == {:error, @bad_name}
    end

    refute File.exists?(Path.join(outside, "x"))
    assert Repo.all(Doc) == []

    chief = session!(s.chief)
    assert write(chief, @name, "Plans") == {:error, "Name the project to share into."}
    assert write(chief, @name, "Plans", "unknown") == {:error, "No project named unknown."}

    {:ok, project} =
      Projects.create(:owner, %{slug: "personal-docs", name: "Personal docs", domain: :personal})

    assert write(session, @name, "Plans", project.slug) ==
             {:error, "No project named personal-docs."}

    bearer = session |> bearer!()
    unfinished_secrets()

    assert {:tool_error, message} =
             call_tool(bearer, "shared_write", %{"name" => @name, "text" => "Draft"})

    assert message =~ "Nothing was saved"
    assert Repo.all(Doc) == []
  end

  @tag spec: "ontic.tools.shared_write"
  test "shared.write leaves no record of a failed file write, and a retry works", %{seeded: s} do
    session = session!(s.pm)
    root = Paths.shared_dir(s.triage.slug)
    path = Path.join(root, "a.md")
    assert {:ok, _} = write(session, "a.md", "First")
    changes = Repo.aggregate(Ledger.Change, :count)
    File.chmod!(path, 0o400)

    assert {:error, "Could not write shared/a.md: " <> _} = write(session, "a.md", "Second")

    assert {:error, "Could not write shared/a.md/b.md: " <> _} =
             write(session, "a.md/b.md", "New")

    assert [%Doc{name: "a.md", bytes: 5}] = Repo.all(Doc)
    assert Repo.aggregate(Ledger.Change, :count) == changes

    File.chmod!(path, 0o600)
    assert {:ok, %{bytes: 6}} = write(session, "a.md", "Second")
    assert [%Doc{bytes: 6}] = Repo.all(Doc)
  end

  @tag spec: "ontic.tools.shared_list"
  test "shared.list is granted to helpers, reports writer metadata, and flags outside edits",
       %{seeded: s} do
    helper = Ontic.Agents.get("helper")
    granted = helper |> Ontic.Agents.current_version() |> Tools.granted()

    assert [%{name: "shared.list"} = tool] =
             Enum.filter(granted, &(&1.family == Ontic.Tools.Shared))

    assert Map.delete(tool, :family) in Ontic.Tools.Shared.tools()

    session = session!(s.pm)

    assert Tools.call(ctx(session), "shared.list", %{}) ==
             {:ok, %{files: [], note: "Nothing shared yet."}}

    assert {:ok, %{path: path, sha: sha}} = write(session, @name, "Draft")
    doc = age_writer!(Doc.get(s.triage.id, @name))
    File.touch!(path, DateTime.to_unix(doc.written_at))
    assert {:ok, %{files: [file]}} = Tools.call(ctx(session), "shared.list", %{})
    assert %{name: @name, path: ^path, sha: ^sha, bytes: 5, written_by: "Triage PM"} = file

    File.write!(path, "Edited")
    File.write!(Path.join(Paths.shared_dir(s.triage.slug), ".notes"), "Found")
    assert {:ok, %{files: [direct, edited]}} = Tools.call(ctx(session), "shared.list", %{})
    assert %{name: ".notes", note: "Changed outside shared_write"} = direct
    assert %{name: @name, note: "Changed outside shared_write"} = edited
    refute Map.has_key?(edited, :written_by)
    refute edited.sha == sha
  end

  defp age_writer!(doc) do
    at = DateTime.add(DateTime.utc_now(), -3, :day)

    assert {:ok, {_change, updated}} =
             Ledger.transact(:owner, "Set the fixture's date", fn _ ->
               doc |> Ecto.Changeset.change(written_at: at) |> Repo.update()
             end)

    updated
  end

  defp write(session, name, text, project \\ nil) do
    Tools.call(ctx(session), "shared.write", %{
      "name" => name,
      "text" => text,
      "project" => project
    })
  end

  defp history(doc) do
    Repo.all(
      from r in "change_rows",
        where: r.table_name == "shared_docs" and r.row_id == ^doc.id,
        select: %{op: r.op, old: type(r.old, :map)}
    )
  end
end
