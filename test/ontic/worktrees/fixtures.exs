defmodule Ontic.WorktreeFixtures do
  @moduledoc """
  Repos written straight to disk the way git lays them out, so the
  worktree tests read real metadata with no git, and a personal project
  with a PM whose working folder is such a repo. Each test file loads it
  with Code.require_file/2.
  """
  alias Ontic.{Agents, Projects}

  @doc "A primary checkout on `main` under a fresh tmp root, by its real path, as git prints it."
  def repo!(label \\ "wt") do
    root = label |> Ontic.TestTmp.dir!() |> real()
    repo = Path.join(root, "app")
    git = Path.join(repo, ".git")
    File.mkdir_p!(Path.join(git, "refs/heads"))
    File.write!(Path.join(git, "HEAD"), "ref: refs/heads/main\n")
    File.write!(Path.join(git, "config"), "[core]\n\tbare = false\n")
    File.write!(Path.join([git, "refs", "heads", "main"]), String.duplicate("a", 40) <> "\n")
    repo
  end

  @doc "Makes the folder `repo` lies in one for work, as the owner's path rules would."
  def work_folder!(repo) do
    Ontic.TestEnv.put(Ontic.Repos,
      roots: [],
      domain_rules: [{Path.dirname(repo), :work}],
      work_owners: ["northwind"]
    )
  end

  @doc "Registers a linked worktree of `repo` in the folder `name` beside it, with `head`."
  def linked!(repo, name, head, opts \\ []) do
    path = Path.join(Path.dirname(repo), name)
    meta = Path.join([repo, ".git", "worktrees", name])
    File.mkdir_p!(path)
    File.mkdir_p!(meta)
    File.write!(Path.join(meta, "HEAD"), head <> "\n")
    File.write!(Path.join(meta, "gitdir"), Path.join(path, ".git") <> "\n")
    File.write!(Path.join(meta, "commondir"), "../..\n")
    File.write!(Path.join(path, ".git"), "gitdir: #{meta}\n")
    if opts[:locked], do: File.write!(Path.join(meta, "locked"), "")
    path
  end

  @doc "Writes a local branch ref, as `git branch` would."
  def branch!(repo, branch) do
    file = Path.join([repo, ".git", "refs", "heads", branch])
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, String.duplicate("b", 40) <> "\n")
  end

  @doc "A personal project whose working folder is `repo`, led by a fresh Claude PM."
  def project!(repo, opts \\ []) do
    u = System.unique_integer([:positive])
    domain = Keyword.get(opts, :domain, :personal)

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Worktree app #{u}",
        slug: "wt-app-#{u}",
        domain: domain,
        workdir: repo
      })

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "wt-pm-#{u}",
        name: "App PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: if(domain == :personal, do: "personal", else: "work"),
        permission: :ask
      })

    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    %{project: project, pm: pm}
  end

  @doc """
  Marks `path` a worktree Ontic made, as `Ontic.Jobs.WorktreeCreate` would:
  a thread of `project` its job bound there, archived so it lists nowhere.
  """
  def made!(project, path) do
    branch = "made-#{System.unique_integer([:positive])}"

    {:ok, thread} =
      Ontic.Threads.create_in_worktree(project, {:new, branch}, %{}, by: :owner)

    {:ok, thread} = Ontic.Threads.worktree_made(thread, {:ok, path})
    {:ok, _thread} = Ontic.Threads.archive(thread)
    path
  end

  @doc """
  A fake git on a PATH of its own that logs each call and answers `exit`.
  With exit 0, `worktree add -b BRANCH PATH` and `worktree add PATH BRANCH`
  make PATH and register it in the repo it runs in, as git would. It leaves
  `worktree prune` out of the log.
  """
  def fake_git!(exit_status \\ 0) do
    bin = Ontic.TestTmp.dir!("fake-git")
    log = Path.join(bin, "git.log")

    File.write!(Path.join(bin, "git"), """
    #!/bin/sh
    [ "$1 $2" = "worktree prune" ] && exit 0
    printf '%s\\n' "$*" >> #{log}
    [ #{exit_status} -ne 0 ] && exit #{exit_status}
    if [ "$1 $2" = "worktree add" ]; then
      path=$3
      [ "$3" = -b ] && path=$5
      name=${path##*/}
      /bin/mkdir -p "$path" ".git/worktrees/$name"
      printf 'ref: refs/heads/%s\\n' "$4" > ".git/worktrees/$name/HEAD"
      printf '%s/.git\\n' "$path" > ".git/worktrees/$name/gitdir"
      printf '../..\\n' > ".git/worktrees/$name/commondir"
      printf 'gitdir: %s/.git/worktrees/%s\\n' "$(pwd)" "$name" > "$path/.git"
    fi
    exit 0
    """)

    File.chmod!(Path.join(bin, "git"), 0o755)
    Ontic.TestEnv.put(Ontic.Worktrees, env: [{"PATH", bin}])
    log
  end

  @doc """
  A fake wt on the PATH, ahead of the system's git. It logs each call and
  runs the shell text `answers` holds for its first argument, which prints
  what wt would.
  """
  def fake_wt!(answers) do
    bin = Ontic.TestTmp.dir!("fake-wt")
    log = Path.join(bin, "wt.log")
    cases = for {command, sh} <- answers, do: "#{command})\n#{sh}\n;;\n"

    File.write!(Path.join(bin, "wt"), """
    #!/bin/sh
    printf '%s\\n' "$*" >> #{log}
    case "$1" in
    #{cases}
    esac
    """)

    File.chmod!(Path.join(bin, "wt"), 0o755)
    Ontic.TestEnv.put(Ontic.Worktrees, env: [{"PATH", "#{bin}:/usr/bin:/bin"}])
    log
  end

  @doc "The calls the fake git or wt logged."
  def git_calls(log) do
    case File.read(log) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, _} -> []
    end
  end

  # The path with each symlink in it resolved (/var is /private/var on macOS).
  defp real(path) do
    path
    |> Path.split()
    |> Enum.reduce("/", fn part, acc ->
      next = Path.join(acc, part)

      case File.read_link(next) do
        {:ok, target} -> Path.expand(target, acc)
        {:error, _} -> next
      end
    end)
  end
end
