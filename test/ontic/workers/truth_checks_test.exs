defmodule Ontic.Workers.TruthChecksTest do
  use Ontic.RuntimeCase, async: true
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

    patch = """
    diff --git a/allowed b/allowed
    new file mode 100644
    --- /dev/null
    +++ b/allowed
    @@ -0,0 +1 @@
    +new
    """

    # An unrelated dirty tracked file does NOT block patching a clean target file.
    unrelated = Path.join(dir, "unrelated")
    File.write!(unrelated, "v1\n")
    git(dir, ~w(add unrelated))
    File.write!(unrelated, "dirty unrelated\n")

    assert {:ok, []} = Apply.submit(id, patch)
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
  test "a new decision waits through checkout after authorization commits", %{
    id: id,
    tmp_dir: dir
  } do
    file = Path.join(dir, "allowed")
    parent = self()

    put_env(Preflight,
      mode: :enforce,
      certify: fn session ->
        if Repo.exists?(TruthCheck) do
          refute Repo.in_transaction?()
          refute File.exists?(file)

          writer =
            Task.async(fn ->
              :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
              [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
              send(parent, {:backend, pid})

              {:ok, node} =
                Ontology.create_node(:owner, %{
                  kind: "decision",
                  name: Ecto.UUID.generate(),
                  project_id: session.project_id
                })

              protect(node, "allowed")
              File.read(file)
            end)

          assert_receive {:backend, pid}, 5000

          assert eventually(fn ->
                   Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]).rows ==
                     [[true]]
                 end)

          send(parent, {:writer, writer})
        end

        :read_only
      end
    )

    assert {:ok, []} =
             Apply.submit(id, """
             diff --git a/allowed b/allowed
             new file mode 100644
             --- /dev/null
             +++ b/allowed
             @@ -0,0 +1 @@
             +new
             """)

    assert_received {:writer, writer}
    assert Task.await(writer) == {:ok, "new\n"}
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
             Ontology.capture_agreement(:owner, s.triage, "Freeze", "protect:frozen", %{})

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
