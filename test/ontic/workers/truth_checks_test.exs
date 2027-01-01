defmodule Ontic.Workers.TruthChecksTest do
  use Ontic.RuntimeCase, async: true, group: :logins
  @moduletag :workers
  @moduletag :tmp_dir

  alias Ontic.{Holds, Ontology, Repo}
  alias Ontic.Workers.{Apply, Preflight, Publish, TruthCheck}

  @patch """
  diff --git a/frozen b/frozen
  --- a/frozen
  +++ b/frozen
  @@ -1 +1 @@
  -before
  +after
  """

  @add """
  diff --git a/allowed b/allowed
  new file mode 100644
  --- /dev/null
  +++ b/allowed
  @@ -0,0 +1 @@
  +new
  """

  setup %{tmp_dir: dir, seeded: s} do
    git(dir, ~w(init -q))
    file = Path.join(dir, "frozen")
    File.write!(file, "before\n")
    git(dir, ~w(add frozen))
    id = worker(s, dir)

    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: "decision",
        name: Ecto.UUID.generate(),
        project_id: s.triage.id
      })

    ref = protect(node, "frozen")
    %{id: id, frozen: file, ref: ref, node: node, base: git(dir, ~w(write-tree))}
  end

  defp other_checkout(dir) do
    copy = Ontic.TestTmp.physical_dir!("other-checkout")
    File.cp_r!(dir, copy)
    git(copy, ~w(update-index --refresh))
    copy
  end

  defp worker(s, dir, mode \\ :ask) do
    start!(s.worker,
      kind: :worker,
      ticket_ref: "bw-#{System.unique_integer([:positive])}",
      project: s.triage,
      worktree: dir,
      permission: mode
    )
  end

  defp git(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir)
    out
  end

  defp protect(node, path) do
    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        project_id: node.project_id,
        predicate: "note",
        value: "Protect #{path}",
        qualifiers: %{"applies_to" => "protect:" <> path}
      })

    fact.ref
  end

  defp enforce do
    put_env(Preflight, mode: :enforce, certify: fn _ -> :read_only end)
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "work workers cannot see a personal rule or detect its presence in the rule version" do
    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: Ecto.UUID.generate(), domain: :work})

    session = %{project_id: project.id, domain: :personal, harness: :claude, profile: "work"}
    {version, []} = Preflight.check(session, ["frozen"])

    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: "decision",
        name: Ecto.UUID.generate(),
        domain: :personal,
        project_id: project.id
      })

    ref = protect(node, "frozen")
    assert {^version, []} = Preflight.check(session, ["frozen"])
    assert {_, [^ref]} = Preflight.check(%{session | profile: "personal"}, ["frozen"])
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "warn is the default and Run free never requests an exception", %{
    id: id,
    ref: ref,
    seeded: s,
    tmp_dir: dir
  } do
    assert {:ok, %{applied: true, decisions: [^ref]}} =
             Ontic.Tools.Patch.call("patch.apply", %{"patch" => @patch}, %{session: %{id: id}})

    enforce()
    free = worker(s, other_checkout(dir), :run_free)

    assert {:ok, [^ref]} =
             Apply.submit(
               free,
               String.replace(@patch, ["before", "after"], fn
                 "before" -> "after"
                 "after" -> "again"
               end)
             )

    assert Repo.aggregate(Ontic.Holds.Hold, :count) == 0
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag spec: "ontic.workers.scenario.patch_exception"
  test "the broker checks the actual tree and spends a matching approval once", %{
    id: id,
    frozen: file,
    tmp_dir: dir,
    base: base,
    ref: ref,
    seeded: s
  } do
    enforce()
    assert {:held, check, hold} = Publish.submit(id, @patch, nil)
    receipt = Repo.get!(TruthCheck, check)
    refute TruthCheck.matches?(receipt, %{}, receipt.expires_at)
    assert {:error, :invalid_approval} = Apply.submit(id, @patch, check)
    assert File.read!(file) == "before\n"
    assert git(dir, ~w(write-tree)) == base
    assert {:ok, _} = Holds.approve(:owner, hold)

    assert {:error, :invalid_approval} =
             Apply.submit(id, String.replace(@patch, "after", "other"), check)

    assert {:error, :invalid_approval} =
             Apply.submit(worker(s, other_checkout(dir)), @patch, check)

    assert is_nil(Holds.get(hold).used_at)
    assert {:ok, [^ref]} = Apply.submit(id, @patch, check)
    assert File.read!(file) == "after\n"
    assert Holds.get(hold).used_at
    git(dir, ["read-tree", "-u", "-m", String.trim(git(dir, ~w(write-tree))), String.trim(base)])
    assert {:error, :invalid_approval} = Apply.submit(id, @patch, check)
    assert File.read!(file) == "before\n"
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag spec: "ontic.runtime.floor.hold_lifecycle"
  test "expired or superseded checks cannot approve or write", %{
    id: id,
    node: node,
    frozen: file,
    log: log
  } do
    enforce()
    {:held, _, unapproved} = Apply.submit(id, @patch)
    Repo.update_all(TruthCheck, set: [expires_at: DateTime.add(DateTime.utc_now(), -1)])
    # The program of the worker writes down its own start.
    assert eventually(fn -> Ontic.FakeHarness.starts(log) != [] end)
    starts = Ontic.FakeHarness.starts(log)
    prompts = Ontic.FakeHarness.prompts(log)
    assert {:error, :not_live} = Holds.approve(:owner, unapproved)
    assert Holds.get(unapproved).status == :pending
    assert Ontic.FakeHarness.starts(log) == starts
    assert Ontic.FakeHarness.prompts(log) == prompts

    {:held, check, hold} = Apply.submit(id, @patch)
    {:ok, _} = Holds.approve(:owner, hold)
    Repo.update_all(TruthCheck, set: [expires_at: DateTime.add(DateTime.utc_now(), -1)])
    assert {:error, :invalid_approval} = Apply.submit(id, @patch, check)
    {:held, check, hold} = Apply.submit(id, @patch)
    {:ok, _} = Holds.approve(:owner, hold)
    session = Repo.get!(Ontic.Sessions.Session, id)
    {version, _} = Preflight.check(session, ["frozen"])
    protect(node, "other")
    {current, _} = Preflight.check(session, ["frozen"])
    refute current == version
    assert {:error, :invalid_approval} = Apply.submit(id, @patch, check)
    assert File.read!(file) == "before\n"
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "missing certification, forged policy, symlinks and rename bypasses fail closed", %{
    id: id,
    frozen: file
  } do
    put_env(Preflight, mode: :enforce)
    assert {:error, :uncertified} = Apply.submit(id, @patch)
    enforce()

    assert {:error, _} =
             Ontic.Tools.Patch.call("patch.apply", %{"patch" => @patch, "mode" => "warn"}, %{
               session: %{id: id}
             })

    assert {:error, :invalid_patch} =
             Apply.submit(id, """
             diff --git a/link b/link
             new file mode 120000
             --- /dev/null
             +++ b/link
             @@ -0,0 +1 @@
             +frozen
             """)

    assert {:held, _, _} =
             Apply.submit(id, """
             diff --git a/frozen b/other
             similarity index 100%
             rename from frozen
             rename to other
             """)

    assert File.read!(file) == "before\n"
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag :capture_log
  test "a certified worker can add an unprotected file but cannot publish over local edits", %{
    id: id,
    frozen: file,
    tmp_dir: dir
  } do
    enforce()

    # An unrelated dirty tracked file does NOT block patching a clean target file.
    unrelated = Path.join(dir, "unrelated")
    File.write!(unrelated, "v1\n")
    git(dir, ~w(add unrelated))
    File.write!(unrelated, "dirty unrelated\n")

    assert {:ok, []} = Apply.submit(id, @add)
    assert File.read!(Path.join(dir, "allowed")) == "new\n"
    assert File.read!(unrelated) == "dirty unrelated\n"
    File.write!(file, "local edits\n")
    assert {:error, :dirty_or_invalid_worktree} = Apply.submit(id, @patch)
    assert File.read!(file) == "local edits\n"
  end

  @tag spec: "ontic.tools.list_is_the_grant"
  @tag spec: "ontic.workers.req.truth_checks"
  test "only the explicit patch grant exposes the broker", %{id: id} do
    ctx = Ontic.ToolsHelpers.ctx(Repo.get!(Ontic.Sessions.Session, id))

    for grants <- [["workers.*"], ["patch.*"]] do
      refute Ontic.Tools.grants?(grants, "patch.apply")

      refute Enum.any?(
               Ontic.Tools.granted(%{ctx.version | tools: grants}),
               &(&1.name == "patch.apply")
             )
    end

    ctx = %{ctx | version: %{ctx.version | tools: ["patch.apply"]}}
    assert {:ok, %{applied: true}} = Ontic.Tools.call(ctx, "patch_apply", %{"patch" => @patch})
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "a request is scanned with no transaction open, and a session that changed meanwhile gets no hold",
       %{id: id} do
    enforce()

    Ontic.SecretsProbe.use!(fn _ ->
      Repo.update_all(from(s in Ontic.Sessions.Session, where: s.id == ^id),
        set: [profile: Ecto.UUID.generate()]
      )

      :clean
    end)

    assert {:error, :session_changed} = Apply.submit(id, @patch)
    assert_received {:scanned, text, false}
    assert text =~ "Apply patch"
    assert Repo.all(TruthCheck) == []
    assert Repo.all(Ontic.Holds.Hold) == []
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "only one concurrent submission can spend an approval", %{id: id, frozen: file} do
    enforce()
    {:held, check, hold} = Apply.submit(id, @patch)
    {:ok, _} = Holds.approve(:owner, hold)

    results =
      1..2
      |> Task.async_stream(fn _ -> Apply.submit(id, @patch, check) end, timeout: :infinity)
      |> Enum.to_list()

    assert Enum.count(results, &match?({:ok, {:ok, _}}, &1)) == 1
    assert Enum.count(results, &match?({:ok, {:error, _}}, &1)) == 1
    assert File.read!(file) == "after\n"
    assert Holds.get(hold).used_at
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag spec: "ontic.ontology.req.project_decision_writes"
  test "a decision saved while Git writes does not wait, and its owner is told the patch landed",
       %{id: id, node: node, frozen: file, seeded: s} do
    enforce()
    {:held, check, hold} = Apply.submit(id, @patch)
    {:ok, _} = Holds.approve(:owner, hold)
    parent = self()

    result =
      during_git(file, fn -> Apply.submit(id, @patch, check) end, fn ->
        assert is_nil(Holds.get(hold).used_at)
        send(parent, {:rule, protect(node, "other")})
      end)

    assert_received {:rule, rule}
    assert {:ok, [_]} = result
    assert File.read!(file) == "after\n"
    assert Holds.get(hold).used_at
    receipt = Repo.get!(TruthCheck, check)
    assert receipt.published_at

    assert [report] = reports()
    assert report.project_id == s.triage.id
    assert report.refs["check_id"] == check
    assert report.refs["fact_refs"] == [rule]
    assert report.summary =~ "1 file, patch #{String.slice(receipt.patch_digest, 0, 12)}"
    assert report.summary =~ "“#{node.name}” (#{rule}) was added."

    row =
      Enum.find(Ontic.Attention.state().notes, &(&1.data[:item] && &1.data.item.id == report.id))

    assert row.title == report.summary

    assert {:error, _} = Apply.submit(id, @patch, check)
    assert [_] = reports()

    # The note stays while the rule stands, and goes once it is as the patch expected it.
    Ontic.Pending.Over.settle(DateTime.utc_now())
    assert [_] = reports()
    {:ok, _} = Ontology.retract(:owner, Repo.get_by!(Ontology.Fact, ref: rule).id)
    Ontic.Pending.Over.settle(DateTime.utc_now())
    assert reports() == []
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "a decision that protects the patched file while Git writes is reported, not enforced", %{
    id: id,
    node: node,
    frozen: file
  } do
    enforce()
    parent = self()

    assert {:ok, []} =
             during_git(file, fn -> Apply.submit(id, @add) end, fn ->
               send(parent, {:rule, protect(node, "allowed")})
             end)

    assert_received {:rule, rule}
    assert File.read!(Path.join(Path.dirname(file), "allowed")) == "new\n"
    assert [%{refs: %{"fact_refs" => [^rule]}}] = reports()
  end

  describe "a permission lost while Git writes stops the patch and costs no approval:" do
    setup %{seeded: s, tmp_dir: dir} do
      profile = Ecto.UUID.generate()
      {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, profile}, :work)

      {:ok, project} =
        Ontic.Projects.create(:owner, %{name: Ecto.UUID.generate(), domain: :work})

      {:ok, node} =
        Ontology.create_node(:owner, %{
          kind: "decision",
          name: Ecto.UUID.generate(),
          project_id: project.id
        })

      protect(node, "frozen")
      File.write!(Path.join(dir, "unrelated"), "v1\n")
      git(dir, ~w(add unrelated))
      File.write!(Path.join(dir, "unrelated"), "my edit\n")

      session =
        Ontic.ToolsHelpers.session!(s.worker, %{
          kind: :worker,
          harness: :claude,
          profile: profile,
          project_id: project.id,
          mode: :ask,
          worktree: dir,
          ticket_ref: "test"
        })

      enforce()
      {:held, check, hold} = Apply.submit(session.id, @patch <> @add)
      {:ok, _} = Holds.approve(:owner, hold)
      %{session: session, project: project, check: check, hold: hold, worker: s.worker}
    end

    for {name, reason} <- [
          {"the profile domain", {:refused, "Profile access changed."}},
          {"a project agreement on the profile",
           {:refused, "A project agreement prohibits this profile."}},
          {"the version that grants the tool", :session_changed},
          {"the approval", :invalid_approval},
          {"the session", :invalid_worker},
          {"the mode", :session_changed}
        ] do
      @tag change: name, reason: reason
      @tag spec: "ontic.workers.req.truth_checks"
      test name, %{change: change, reason: reason, tmp_dir: dir, frozen: file} = ctx do
        before = Ontic.TestTmp.checkout!(dir)
        submit = fn -> Apply.submit(ctx.session.id, @patch <> @add, ctx.check) end

        assert {:error, ^reason} = during_git(file, submit, fn -> lose(change, ctx) end)
        assert Ontic.TestTmp.checkout!(dir) == before
        assert is_nil(Holds.get(ctx.hold).used_at)
        assert is_nil(Repo.get!(TruthCheck, ctx.check).published_at)
        assert reports() == []

        if change == "the mode" do
          set_mode(ctx.session, :ask)
          assert {:ok, [_]} = submit.()
          assert File.read!(file) == "after\n"
        end
      end
    end
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag :capture_log
  test "a patch killed at its deadline leaves the checkout alone and keeps the approval", %{
    id: id,
    tmp_dir: dir
  } do
    enforce()
    {:held, check, hold} = Apply.submit(id, @patch <> @add)
    {:ok, _} = Holds.approve(:owner, hold)
    slow_git(dir)
    before = Ontic.TestTmp.checkout!(dir)
    put_env(Apply, git_timeout: 3_000)
    assert {:error, :publish_failed} = Apply.submit(id, @patch <> @add, check)
    assert File.exists?(Path.join(dir, ".git/writing"))
    assert Ontic.TestTmp.checkout!(dir) == before
    assert Path.wildcard(dir <> "/.git/.ontic-patch-*", match_dot: true) == []
    assert is_nil(Holds.get(hold).used_at)

    put_env(Apply, [])
    assert {:ok, [_]} = Apply.submit(id, @patch <> @add, check)
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag :capture_log
  test "a move that fails partway puts the originals back and keeps the approval", %{
    id: id,
    frozen: file,
    tmp_dir: dir
  } do
    enforce()
    closed = Path.join(dir, "ro")
    patch = @patch <> two_files(dir, "ro/x")
    {:held, check, hold} = Apply.submit(id, patch)
    {:ok, _} = Holds.approve(:owner, hold)
    base = git(dir, ~w(write-tree))
    File.chmod!(closed, 0o555)
    on_exit(fn -> File.chmod(closed, 0o755) end)

    assert {:error, :publish_failed} = Apply.submit(id, patch, check)
    assert File.read!(file) == "before\n"
    assert File.read!(Path.join(closed, "x")) == "before\n"
    assert git(dir, ~w(write-tree)) == base
    assert git(dir, ~w(diff-files --name-only)) == ""
    assert is_nil(Holds.get(hold).used_at)

    File.chmod!(closed, 0o755)
    assert {:ok, [_]} = Apply.submit(id, patch, check)
    assert File.read!(Path.join(closed, "x")) == "after\n"
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag :capture_log
  test "a patch never writes over a local file that Git ignores", %{
    id: id,
    frozen: file,
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, ".git/info/exclude"), "allowed\nlocal\n")
    allowed = Path.join(dir, "allowed")
    File.write!(allowed, "local only\n")

    assert {:error, {:refused, why}} = Publish.submit(id, @patch <> @add)
    assert why =~ "does not track"
    assert {File.read!(allowed), File.read!(file)} == {"local only\n", "before\n"}

    # The same where the patch needs a folder.
    File.write!(Path.join(dir, "local"), "local only\n")
    nested = String.replace(@add, "allowed", "local/file")
    assert {:error, {:refused, _}} = Publish.submit(id, nested)
    assert File.read!(Path.join(dir, "local")) == "local only\n"

    File.rm!(allowed)
    assert {:ok, []} = Publish.submit(id, @add)
    assert File.read!(allowed) == "new\n"
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag :capture_log
  test "a patch whose files Git cannot write leaves the checkout alone", %{id: id, tmp_dir: dir} do
    patch = @patch <> two_files(dir, "zz")
    File.mkdir_p!(Path.join(dir, ".git/info"))
    File.write!(Path.join(dir, ".git/info/attributes"), "zz filter=broken\n")
    git(dir, ~w(config filter.broken.smudge false))
    git(dir, ~w(config filter.broken.required true))
    git(dir, ~w(config filter.broken.clean cat))
    before = Ontic.TestTmp.checkout!(dir)

    assert {:error, message} =
             Ontic.Tools.Patch.call("patch.apply", %{"patch" => patch}, %{session: %{id: id}})

    assert message =~ "files are as they were"
    assert Ontic.TestTmp.checkout!(dir) == before
    assert Repo.all(TruthCheck) == []
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "confirming a confirmed rule while Git writes opens no report", %{
    id: id,
    ref: ref,
    frozen: file
  } do
    fact = Repo.get_by!(Ontology.Fact, ref: ref)

    assert {:ok, [^ref]} =
             during_git(file, fn -> Apply.submit(id, @patch) end, fn ->
               {:ok, again} = Ontology.confirm(:owner, fact.id)
               assert DateTime.after?(again.updated_at, fact.updated_at)
             end)

    assert reports() == []
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "a decision note that restricts nothing, saved while Git writes, opens no report", %{
    id: id,
    node: node,
    frozen: file
  } do
    assert {:ok, [_]} =
             during_git(file, fn -> Apply.submit(id, @patch) end, fn ->
               {:ok, _} =
                 Ontology.assert(:owner, %{
                   subject_id: node.id,
                   project_id: node.project_id,
                   predicate: "note",
                   value: "We talked about colors."
                 })
             end)

    assert reports() == []
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag spec: "ontic.tools.reads_scoped"
  test "a work session sees no report that names a personal rule", %{
    frozen: file,
    tmp_dir: dir,
    seeded: s
  } do
    {:ok, project} = Ontic.Projects.create(:owner, %{name: Ecto.UUID.generate(), domain: :work})
    name = Ecto.UUID.generate()

    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: "decision",
        name: name,
        domain: :personal,
        project_id: project.id
      })

    session = fn attrs ->
      Ontic.ToolsHelpers.session!(
        s.worker,
        Map.merge(%{harness: :claude, project_id: project.id, mode: :ask}, attrs)
      )
    end

    since = DateTime.utc_now()
    worker = session.(%{kind: :worker, profile: "personal", worktree: dir, ticket_ref: "test"})

    assert {:ok, []} =
             during_git(file, fn -> Apply.submit(worker.id, @patch) end, fn ->
               protect(node, "other")
             end)

    [report] = reports()
    assert report.summary =~ name

    sees = fn domain ->
      session = session.(%{profile: to_string(domain), domain: domain})
      ctx = Ontic.ToolsHelpers.ctx(session)
      since = %{"since" => DateTime.to_iso8601(since)}
      {:ok, waiting} = Ontic.Tools.Status.call("status.waiting", %{}, ctx)
      {:ok, changes} = Ontic.Tools.Status.call("status.since", since, ctx)
      open = from i in Ontic.Pending.Item, where: i.status == :open
      now = DateTime.utc_now()

      %{
        named: inspect({waiting, changes}, limit: :infinity) =~ name,
        waiting: Enum.any?(waiting.items, &(&1.id == report.id)),
        brief: Enum.any?(Ontic.Context.Snapshot.build(session).asks, &(&1.kind == :report)),
        since:
          open
          |> Ontic.Context.Since.pending(project.id, session.domain, now)
          |> Enum.any?(&(&1.kind == :report))
      }
    end

    assert sees.(:personal) == %{named: true, waiting: true, brief: true, since: true}

    # Thumbs up on Home quotes the report in its change and confirms no rule.
    assert {:ok, %{confirmed: 0, change_id: change}} = Ontic.Attention.thumbs_up(report.id)
    refute sees.(:work).named
    assert :ok = Ontic.Attention.undo(change)
    assert sees.(:work) == %{named: false, waiting: false, brief: false, since: false}
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag :capture_log
  test "an index that cannot be put in place gives back the approval and settles the report", %{
    id: id,
    node: node,
    frozen: file,
    tmp_dir: dir
  } do
    enforce()
    {:held, check, hold} = Apply.submit(id, @patch)
    {:ok, _} = Holds.approve(:owner, hold)
    handler = "lose-index-#{check}"
    :telemetry.attach(handler, [:ontic, :repo, :query], &__MODULE__.lose_index/4, {self(), dir})
    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:error, :publish_failed} =
             during_git(file, fn -> Apply.submit(id, @patch, check) end, fn ->
               protect(node, "other")
             end)

    :telemetry.detach(handler)
    assert File.read!(file) == "before\n"
    assert is_nil(Holds.get(hold).used_at)
    assert is_nil(Repo.get!(TruthCheck, check).published_at)
    assert reports() == []
    assert [%{receipt: "The patch did not land."}] = reports(:settled)
  end

  # Loses the new index once the landing is saved.
  def lose_index(_event, _measurements, %{query: "UPDATE \"truth_checks\"" <> _}, {test, dir}) do
    if test in Process.get(:"$callers", []),
      do: Enum.each(Path.wildcard(dir <> "/.git/index.*-*"), &File.rm!/1)
  end

  def lose_index(_event, _measurements, _meta, _config), do: :ok

  defp reports(status \\ :open) do
    Repo.all(from i in Ontic.Pending.Item, where: i.kind == :report and i.status == ^status)
    |> Enum.filter(&(&1.refs["about"] == "patch_rule_changed"))
  end

  # Tracks `path` beside `frozen` and returns the same edit for it.
  defp two_files(dir, path) do
    file = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "before\n")
    git(dir, ["add", path])
    String.replace(@patch, "frozen", path)
  end

  # The first file Git writes waits for .git/go, so the test runs in the middle.
  defp slow_git(dir) do
    git = Path.join(dir, ".git")
    File.mkdir_p!(Path.join(git, "info"))
    File.write!(Path.join(git, "info/attributes"), "* filter=slow\n")

    script = """
    if mkdir "#{git}/writing" 2>/dev/null; then
      while [ ! -e "#{git}/go" ]; do sleep 0.02; done
    fi
    cat
    """

    path = Path.join(git, "slow.sh")
    File.write!(path, script)
    git(dir, ["config", "filter.slow.smudge", "sh '#{path}'"])
    git
  end

  defp during_git(file, submit, fun) do
    git = slow_git(Path.dirname(file))
    task = Task.async(submit)
    ready = fn -> File.exists?(Path.join(git, "writing")) or not Process.alive?(task.pid) end
    assert eventually(ready, 20_000)
    assert Task.yield(task, 0) == nil
    fun.()
    assert Task.yield(task, 0) == nil
    File.write!(Path.join(git, "go"), "")
    Task.await(task, 30_000)
  end

  defp lose("the profile domain", ctx) do
    profile = {:claude, ctx.session.profile}
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :personal)
  end

  defp lose("a project agreement on the profile", ctx) do
    text = "deny profile claude/#{ctx.session.profile}"
    {:ok, _} = Ontology.capture_agreement(:owner, ctx.project, "Account", text, %{})
  end

  defp lose("the version that grants the tool", ctx) do
    {:ok, %{version: version}} =
      Ontic.Agents.update(:owner, ctx.worker, %{tools: ["ontology.*"]}, ctx.worker.version)

    Repo.update_all(from(s in Ontic.Sessions.Session, where: s.id == ^ctx.session.id),
      set: [agent_version_id: version.id]
    )
  end

  defp lose("the approval", ctx) do
    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Took back an approval", fn _ ->
        Repo.update(Ecto.Changeset.change(Holds.get(ctx.hold), status: :denied))
      end)
  end

  defp lose("the session", ctx),
    do: Ontic.Runtime.Records.end_row!(ctx.session, :finished, DateTime.utc_now())

  defp lose("the mode", ctx), do: set_mode(ctx.session, :run_free)

  defp set_mode(session, mode) do
    Repo.update_all(from(s in Ontic.Sessions.Session, where: s.id == ^session.id),
      set: [mode: mode]
    )
  end

  @tag spec: "ontic.runtime.floor.decision_via_inbox"
  @tag spec: "ontic.workers.req.truth_checks"
  @tag spec: "ontic.runtime.session.req.inbox_survives_restart"
  test "a busy worker skips a patch approval that expired in the inbox", %{id: id, log: log} do
    enforce()
    {:held, _, hold} = Apply.submit(id, @patch)
    say!(id, "first", "!approval Bash\n!reply ok")
    await_event(id, {:approval_requested, _})
    assert {:ok, _} = Holds.approve(:owner, hold)
    assert [%{message_id: "patch-approval:" <> _}] = Ontic.Runtime.Inbox.waiting(id)
    Repo.update_all(TruthCheck, set: [expires_at: DateTime.add(DateTime.utc_now(), -1)])
    :ok = Ontic.Runtime.send_system(id, "next in queue", "test")
    :ok = Ontic.Runtime.answer(id, "req-1", :allow)
    assert eventually(fn -> Ontic.Runtime.Inbox.waiting(id) == [] end)

    assert eventually(fn ->
             Enum.any?(
               Ontic.FakeHarness.prompts(log),
               &String.contains?(&1["text"], "next in queue")
             )
           end)

    refute Enum.any?(
             Ontic.FakeHarness.prompts(log),
             &String.contains?(&1["text"], "Hold #{hold} approved")
           )
  end

  @tag spec: "ontic.runtime.floor.one_time_allowance"
  @tag spec: "ontic.workers.req.truth_checks"
  test "a prohibited worker cannot approve or publish a held patch", %{
    seeded: s,
    id: id,
    frozen: file
  } do
    enforce()

    assert {:ok, %{fact: protection}} =
             Ontology.capture_agreement(:owner, s.triage, "Freeze", "protect:frozen", %{
               "where" => "a held patch"
             })

    assert {:held, check, hold} = Publish.submit(id, @patch, nil)
    binding = Ontic.Ontology.RuntimeBinding.get!(:hold, Holds.get(hold).id)
    assert binding.revisions[protection.ref] == DateTime.to_iso8601(protection.updated_at)
    session = Repo.get!(Ontic.Sessions.Session, id)
    rule = "deny profile #{session.harness}/#{session.profile}"
    assert {:ok, _} = Ontology.capture_agreement(:owner, s.triage, "Worker profile", rule, %{})
    assert {:error, {:refused, _}} = Holds.approve(:owner, hold)
    assert {:error, {:refused, _}} = Apply.submit(id, @patch, check)
    assert File.read!(file) == "before\n"
    assert Holds.get(hold).status == :pending
  end

  @tag spec: "ontic.workers.reliability_and_read"
  @tag :capture_log
  test "Ontic.Tools.Patch surfaces distinct actionable error messages instead of one generic failure",
       %{id: id, seeded: s, frozen: file} do
    # 1. Non-worker chat session -> :invalid_worker
    chat_id = start!(s.pm)

    assert {:error, invalid_worker_msg} =
             Ontic.Tools.Patch.call("patch.apply", %{"patch" => @patch}, %{
               session: %{id: chat_id}
             })

    assert invalid_worker_msg =~ "live worker session"

    # 2. Enforce without certification -> :uncertified
    put_env(Preflight, mode: :enforce)

    assert {:error, uncertified_msg} =
             Ontic.Tools.Patch.call("patch.apply", %{"patch" => @patch}, %{session: %{id: id}})

    assert uncertified_msg =~ "not certified read-only"

    # 3. Bad patch bytes -> :invalid_patch
    enforce()

    assert {:error, invalid_patch_msg} =
             Ontic.Tools.Patch.call("patch.apply", %{"patch" => "not a diff"}, %{
               session: %{id: id}
             })

    assert invalid_patch_msg =~ "could not be parsed or applied cleanly"

    # 4. Bad check_id -> :invalid_approval
    assert {:error, invalid_approval_msg} =
             Ontic.Tools.Patch.call(
               "patch.apply",
               %{"patch" => @patch, "check_id" => Ecto.UUID.generate()},
               %{session: %{id: id}}
             )

    assert invalid_approval_msg =~ "check_id approval"

    # 5. Dirty tracked worktree -> :dirty_or_invalid_worktree
    File.write!(file, "dirty edit\n")

    assert {:error, dirty_msg} =
             Ontic.Tools.Patch.call("patch.apply", %{"patch" => @patch}, %{session: %{id: id}})

    assert dirty_msg =~ "uncommitted tracked edits"

    # Every error message is distinct and non-generic.
    messages = [
      invalid_worker_msg,
      uncertified_msg,
      invalid_patch_msg,
      invalid_approval_msg,
      dirty_msg
    ]

    assert length(Enum.uniq(messages)) == 5
    refute Enum.any?(messages, &(&1 =~ "couldn't apply this patch"))
  end
end
