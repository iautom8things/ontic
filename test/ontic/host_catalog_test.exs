defmodule Ontic.HostCatalogTest do
  # Ontic.HostCatalog against a tmp machine: the shared skills fixture, the
  # 4 KiB head, symlinks, mcpd's files, a stalled read beside Ontic.Ops.Disk,
  # and the lazy TTL with one scan at a time. Each test runs its own catalog
  # on its own table, so none touches the app's.
  use ExUnit.Case, async: true

  @moduletag :ops

  alias Ontic.HostCatalog
  alias Ontic.HostCatalog.Skills
  alias Ontic.Ops.Disk
  alias Ontic.{RuntimeCase, StuckRead, TestTmp}

  @no_io &__MODULE__.direct/2

  # Config overrides stay with this test's processes.
  setup do: Ontic.TestEnv.mark_async()

  def direct(_path, read), do: read.()

  # A checkout like dotfiles with 58 entries in llms/skills: 40
  # skills, one skill-shaped file at the root and the rest skipped or
  # flagged.
  defp skills_fixture! do
    checkout = TestTmp.dir!("dotfiles")
    root = Path.join(checkout, "llms/skills")
    outside = TestTmp.dir!("dotfiles-worktree")

    for n <- 1..40 do
      manual = if n == 40, do: "\ndisable-model-invocation: true", else: ""

      skill!(
        root,
        "skill-#{pad(n)}",
        "name: skill-#{pad(n)}\ndescription: Does thing #{n}." <> manual
      )
    end

    # 5 notes at the root, 3 retired folders left empty, plugins and synced
    # with a SKILL.md inside each, .trash and another dot folder.
    for name <-
          ~w(BEADWORK-LIFECYCLE.md CAPABILITIES.md PLANNER-HANDOFF.md TICKET-CONTRACT.md WORKFLOW-SCRIPTS.md),
        do: File.write!(Path.join(root, name), "# notes\n")

    for n <- 1..3, do: File.mkdir_p!(Path.join(root, "retired-#{n}"))
    skill!(root, "plugins", "name: plugins")
    skill!(root, "synced", "name: synced")
    skill!(root, ".trash", "name: trash")
    skill!(root, ".cache", "name: cache")

    # No frontmatter, a folder whose SKILL.md is a folder, and a file link.
    File.mkdir_p!(Path.join(root, "no-front"))
    File.write!(Path.join(root, "no-front/SKILL.md"), "# Just a heading\n")
    File.mkdir_p!(Path.join(root, "odd/SKILL.md"))
    File.ln_s!(Path.join(root, "CAPABILITIES.md"), Path.join(root, "file-link"))

    # Links: one inside the checkout, one to a worktree's copy, one to nothing.
    skill!(
      Path.join(checkout, "llms/extra"),
      "linked",
      "name: linked\ndescription: In the checkout."
    )

    File.ln_s!(Path.join(checkout, "llms/extra/linked"), Path.join(root, "linked"))
    skill!(outside, "from-worktree", "name: from-worktree\ndescription: A copy.")
    File.ln_s!(Path.join(outside, "from-worktree"), Path.join(root, "from-worktree"))
    File.ln_s!(Path.join(outside, "gone"), Path.join(root, "gone"))

    {:ok, names} = File.ls(root)
    assert length(names) == 58
    %{checkout: checkout, root: root}
  end

  defp skill!(root, name, front) do
    dir = Path.join(root, name)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "SKILL.md"), "---\n#{front}\n---\n\n# #{name}\n")
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp mcpd_fixture! do
    home = TestTmp.dir!("mcpd")
    share = Path.join(home, "share")
    dir = Path.join(home, "config")
    File.mkdir_p!(share)
    File.mkdir_p!(dir)

    File.write!(
      Path.join(share, "mounts.json"),
      Jason.encode!(%{
        "base_url" => "http://127.0.0.1:9",
        "mounts" => %{"slack" => %{}, "jira" => %{}, "sql-mcp" => %{}}
      })
    )

    File.write!(
      Path.join(dir, "config.json"),
      Jason.encode!(%{
        "mounts" => %{
          "jira" => %{
            "credentials" => %{"token" => "not-a-real-credential"},
            "profiles" => ["claude-work", "codex-work"]
          },
          "slack" => %{"config" => %{}}
        }
      })
    )

    File.write!(Path.join(dir, "token"), "never read")
    %{mounts_path: Path.join(share, "mounts.json"), mcpd_dir: dir}
  end

  # A catalog of the test's own, with a clock it moves by hand.
  defp start_catalog!(config, opts \\ []) do
    name = :"host_catalog_#{System.unique_integer([:positive])}"
    tasks = :"#{name}_tasks"
    clock = :atomics.new(1, signed: true)

    start_supervised!({Task.Supervisor, name: tasks, max_children: 1}, id: tasks)

    start_supervised!(
      {HostCatalog,
       [name: name, tasks: tasks, config: config, clock: fn -> :atomics.get(clock, 1) end] ++
         opts}
    )

    %{name: name, tasks: tasks, tick: &:atomics.add(clock, 1, &1)}
  end

  defp scanned?(name), do: HostCatalog.snapshot(name).checked_at != nil

  describe "skills" do
    @tag spec: "ontic.platform.host_catalog"
    test "the 58-entry folder yields its 40 skills and the links, skipping the rest" do
      %{checkout: checkout, root: root} = skills_fixture!()

      assert {:ok, skills} = Skills.scan(root, @no_io)
      names = Enum.map(skills, & &1.name)

      expected = for(n <- 1..40, do: "skill-#{pad(n)}") ++ ~w(from-worktree gone linked)
      assert Enum.sort(names) == Enum.sort(expected)
      assert names == Enum.sort(names)

      by_name = Map.new(skills, &{&1.name, &1})

      assert by_name["skill-07"] == %{
               name: "skill-07",
               description: "Does thing 7.",
               path: Path.join(root, "skill-07"),
               manual?: false,
               link: nil
             }

      assert by_name["skill-40"].manual?
      assert by_name["linked"].link == nil
      assert by_name["linked"].path == Path.join(checkout, "llms/extra/linked")

      assert %{description: "A copy.", link: :worktree, path: copy} = by_name["from-worktree"]
      assert Path.basename(copy) == "from-worktree"
      refute String.starts_with?(copy, checkout)

      assert by_name["gone"] == %{
               name: "gone",
               description: nil,
               path: Path.join(root, "gone"),
               manual?: false,
               link: :broken
             }
    end
  end

  describe "a scan" do
    @tag spec: "ontic.platform.host_catalog"
    test "reads the profiles, the skills beside the profile registry and mcpd's files, and nothing else" do
      %{checkout: checkout} = skills_fixture!()
      mcpd = mcpd_fixture!()
      registry_root = TestTmp.dir!("registries")
      File.mkdir_p!(Path.join(checkout, "llms/claude-profiles"))

      File.write!(
        Path.join(checkout, "llms/claude-profiles/config.json"),
        Jason.encode!(%{
          "profiles" => %{
            "personal" => %{"config_dir" => "/tmp/p"},
            "k3" => %{"config_dir" => "/tmp/k"}
          }
        })
      )

      File.ln_s!(
        Path.join(checkout, "llms/claude-profiles"),
        Path.join(registry_root, "claude-profiles")
      )

      File.write!(Path.join(mcpd.mcpd_dir, "disabled"), "")
      Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: registry_root)

      me = self()
      fields = HostCatalog.scan(Map.to_list(mcpd), &send(me, {:read, &1}))
      read = collect_reads([])

      assert fields.profiles.claude == ["k3", "personal"]
      assert fields.profiles.antigravity == ["personal"]
      assert fields.profiles.codex == []
      assert length(fields.skills) == 43
      assert fields.skills_error == nil
      assert fields.skills_root == Path.join(checkout, "llms/skills")
      assert fields.mcpd_off?

      assert fields.mounts == [
               %{name: "jira", profiles: ["claude-work", "codex-work"]},
               %{name: "slack", profiles: nil},
               %{name: "sql-mcp", profiles: nil}
             ]

      refute inspect(fields) =~ "not-a-real-credential"
      refute Enum.any?(read, &(Path.basename(&1) in ["token", ".claude.json"]))
      assert Path.join(mcpd.mcpd_dir, "config.json") in read
      assert Path.join(checkout, "llms/skills") in read
    end
  end

  defp collect_reads(acc) do
    receive do
      {:read, path} -> collect_reads([path | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "the catalog" do
    @tag spec: "ontic.platform.host_catalog"
    @tag :capture_log
    test "a stalled read marks the catalog stalled while Ops.Disk keeps answering, and one task reads" do
      root = TestTmp.dir!("skills-stall")
      skill!(root, "first", "name: first")
      File.mkdir_p!(Path.join(root, "stuck"))
      fifo = StuckRead.fifo!(Path.join(root, "stuck"), "SKILL.md")
      mcpd = mcpd_fixture!()

      %{name: name, tasks: tasks} =
        start_catalog!([skills_root: root] ++ Map.to_list(mcpd), deadline: 100)

      assert HostCatalog.refresh(name) == :started
      assert RuntimeCase.eventually(fn -> HostCatalog.snapshot(name).stalled == fifo end)
      assert HostCatalog.snapshot(name).scanning?

      # The gate's symlink lookups go through Ops.Disk, whose turns the stuck
      # read never took.
      link = Path.join(TestTmp.dir!("gate"), "link")
      File.ln_s!("/tmp", link)
      assert {:ok, "/tmp"} = Disk.read_link(link, timeout: 1_000)

      # No second reader starts while the first is stuck.
      assert HostCatalog.refresh(name) == :running
      HostCatalog.ensure_fresh(name)
      _ = :sys.get_state(name)
      assert [_one] = Task.Supervisor.children(tasks)

      StuckRead.unblock(fifo)
      assert RuntimeCase.eventually(fn -> scanned?(name) end)
      snapshot = HostCatalog.snapshot(name)
      assert snapshot.stalled == nil
      refute snapshot.scanning?
      assert Enum.map(snapshot.skills, & &1.name) == ["first"]
    end

    @tag spec: "ontic.platform.host_catalog"
    test "reads ask for a scan only after 5 minutes, and Check now waits 5 s between scans" do
      root = TestTmp.dir!("skills-ttl")
      skill!(root, "one", "name: one")
      %{name: name, tick: tick} = start_catalog!(skills_root: root)

      assert HostCatalog.snapshot(name).checked_at == nil
      HostCatalog.ensure_fresh(name)
      assert RuntimeCase.eventually(fn -> scanned?(name) end)
      assert RuntimeCase.eventually(fn -> :sys.get_state(name).task == nil end)
      first = :sys.get_state(name).started_at

      # Within the TTL, reads leave the snapshot as it is.
      tick.(to_timeout(minute: 5) - 1)
      for _ <- 1..5, do: HostCatalog.ensure_fresh(name)
      assert :sys.get_state(name).started_at == first

      # Past it, many reads start one scan.
      tick.(1)
      for _ <- 1..5, do: HostCatalog.ensure_fresh(name)
      state = :sys.get_state(name)
      assert state.started_at == first + to_timeout(minute: 5)
      assert RuntimeCase.eventually(fn -> :sys.get_state(name).task == nil end)

      # Check now right after a scan waits out the 5 s.
      assert HostCatalog.refresh(name) == :cooldown
      tick.(to_timeout(second: 5))
      assert HostCatalog.refresh(name) in [:started]
      assert HostCatalog.refresh(name) in [:running, :cooldown]
    end
  end
end
