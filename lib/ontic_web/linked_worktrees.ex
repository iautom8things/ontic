defmodule OnticWeb.LinkedWorktrees do
  @moduledoc """
  The worktrees of a project on a linked machine (ontic.web.project.req.linked_worktrees).

  `OnticWeb.Peer.ProjectController` answers with `answer/2` and `run/3`, in the domains the link
  serves. `read/2` and `act/4` ask it from the other side. No path of this machine crosses the
  link: a worktree goes by an id made from its path, and by its folder beside the main checkout.
  """
  alias Ontic.{Domains, Instances, Projects, Repo, Threads, Worktrees}
  alias Ontic.Agents.Icon
  alias Ontic.Fleet.Remote
  alias Ontic.Worktrees.{Inventory, Status}
  alias OnticWeb.{LinkedAsk, LinkedProjects}
  alias OnticWeb.Live.Shell
  alias OnticWeb.Peer.Scope

  @what "worktrees"
  @gone "That worktree is not there any more."

  ## The machine that answers

  @doc "The worktrees of project `slug` here. One the link may not see is `:none`."
  @spec answer(String.t(), LinkedProjects.domains()) :: {:ok, map()} | :none
  def answer(slug, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      case listed(project, only(domains)) do
        {:ok, %{repo: repo, rows: rows, pending: pending}} ->
          status = Status.read_all(for row <- rows, do: row.entry.path)

          {:ok,
           %{
             "repo" => true,
             "worktrees" => for(row <- rows, do: row_json(row, repo, status[row.entry.path])),
             "pending" => for(thread <- pending, do: pending_json(thread, repo))
           }}

        {:error, :no_repo} ->
          {:ok, %{"repo" => false, "worktrees" => [], "pending" => []}}
      end
    end
  end

  defp only(domains),
    do: with([_one, _other] <- Enum.uniq(domains), do: nil, else: ([one] -> one))

  # The rows of the tab here, without what a link for one domain may not see.
  defp listed(%Projects.Project{} = project, only) do
    with {:ok, %{repo: repo} = found} <- Inventory.for_project(project) do
      if Scope.folder?(only, repo),
        do: {:ok, %{found | rows: for(row <- found.rows, do: seen(row, only))}},
        else: {:error, :no_repo}
    end
  end

  defp seen(row, nil), do: Map.put(row, :removable?, not row.entry.primary?)

  # Only this machine's own page ends a session of the other domain.
  defp seen(row, only) do
    {workers, hidden} =
      Enum.split_with(row.workers, &(Scope.target_domain(:worker, &1.ticket_ref) == only))

    hidden = MapSet.new(hidden, &{:worker, &1.ticket_ref})
    sessions = if row.live?, do: Worktrees.sessions_in(row.entry.path), else: []
    its = Scope.of_domain(sessions, only)

    Map.merge(row, %{
      workers: workers,
      prs: Enum.reject(row.prs, &({&1.target_kind, &1.target_ref} in hidden)),
      live?: its != [],
      removable?: not row.entry.primary? and length(its) == length(sessions)
    })
  end

  defp row_json(%{entry: entry} = row, repo, status) do
    %{
      "id" => id(entry),
      "name" => entry.name,
      "folder" => folder(entry.path, repo),
      "branch" => entry.branch,
      "sha" => entry.sha,
      "main" => entry.primary?,
      "locked" => entry.locked?,
      "live" => row.live?,
      "removable" => row.removable?,
      "status" => with(%{} <- status, do: Map.take(status, [:dirty, :ahead, :behind])),
      "threads" => for(t <- row.threads, do: Map.take(t, [:id, :title, :harness])),
      "workers" =>
        for(w <- row.workers, do: %{"ref" => w.ticket_ref, "title" => w.title, "mark" => mark(w)}),
      "prs" =>
        for(
          pr <- row.prs,
          do: %{
            "id" => pr.id,
            "repo" => pr.repo_slug,
            "number" => pr.pr_number,
            "checks" => pr.checks_state
          }
        )
    }
  end

  defp pending_json(thread, repo) do
    %{
      "id" => thread.id,
      "branch" => thread.worktree_branch,
      "failed" => thread.worktree_state == :failed,
      "error" => thread.worktree_error && plain(thread.worktree_error, repo)
    }
  end

  defp mark(worker),
    do:
      with(
        %{shape: _, hue: _} = pick <- Icon.mark_for(worker),
        do: Map.take(pick, [:shape, :hue]),
        else: (_ -> nil)
      )

  defp id(%{path: path}),
    do: :sha256 |> :crypto.hash(path) |> binary_part(0, 12) |> Base.url_encode64()

  # A worktree can stand anywhere. One that is not beside the main checkout has its name alone.
  defp folder(path, repo) do
    case Path.relative_to(path, Path.dirname(repo)) do
      "/" <> _ -> Path.basename(path)
      folder -> folder
    end
  end

  # What git or a setup script says names folders in full, also ones outside the repo, such as a
  # home folder. Beside the main checkout a folder keeps its place, any other path its last name.
  defp plain(text, repo) do
    text = String.replace(text, ["file://", Path.dirname(repo) <> "/"], "")
    text = Regex.replace(~r{(?<=['"“])~?/[^'"”\n]+(?=['"”])}u, text, &Path.basename/1)
    Regex.replace(~r{(?<![\w./])~?(?:/[^\s/'"“”:,;]+)+/?}u, text, &Path.basename/1)
  end

  @doc """
  Does what the owner tapped on another machine. `thread` opens a thread in the worktree `id`,
  `new` makes one for the branch `id`, `remove` puts the worktree `id` away and `archive` the
  thread `id` whose worktree was not made. A new thread is named by `thread`, and git's words
  about a worktree it keeps by `refused`.
  """
  @spec run(String.t(), map(), LinkedProjects.domains()) ::
          {:ok, map()} | {:error, String.t()} | :none
  def run(slug, %{"act" => act, "id" => id} = params, domains) when is_binary(id) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      only = only(domains)

      case listed(project, only) do
        {:ok, found} -> do_it(act, id, params, project, only, found)
        {:error, :no_repo} -> {:error, "This project has no git repo in its domain."}
      end
    end
  end

  def run(_slug, _params, _domains), do: {:error, "Name what to do, and with what."}

  defp do_it("thread", id, _params, project, only, found) do
    with %{entry: entry} <- find(found.rows, id), do: open(project, entry.path, only)
  end

  defp do_it("new", branch, _params, project, only, _found),
    do: open(project, {:new, String.trim(branch)}, only)

  defp do_it("remove", id, params, _project, _only, %{repo: repo, rows: rows}) do
    case find(rows, id) do
      %{removable?: true, entry: entry} ->
        opts = [force: params["force"] == true, end_sessions: params["end"] == true]

        case Worktrees.remove(entry.path, opts) do
          :ok -> {:ok, %{"said" => "Removed the worktree #{entry.name}. Its branch stays."}}
          {:error, text} -> {:ok, %{"refused" => plain(text, repo)}}
        end

      %{} ->
        {:error, "That worktree can only be removed on its own machine."}

      gone ->
        gone
    end
  end

  defp do_it("archive", id, _params, _project, _only, %{pending: pending}) do
    with %{} = thread <-
           Enum.find(pending, {:error, "That thread is not there any more."}, &(&1.id == id)),
         {:ok, thread} <- Threads.archive(thread) do
      Shell.moved(thread)
      {:ok, %{"said" => "Archived the thread."}}
    end
  end

  defp do_it(_act, _id, _params, _project, _only, _found),
    do: {:error, "This machine does not know that action."}

  defp find(rows, id), do: Enum.find(rows, {:error, @gone}, &(id(&1.entry) == id))

  # A thread that would run on a login the link may not use is not made.
  defp open(project, worktree, only) do
    made =
      Repo.transact(fn ->
        with {:ok, thread} <- Threads.create_in_worktree(project, worktree, %{}, by: :owner),
             nil <- Domains.link_refusal(only, {thread.harness, thread.profile}) do
          {:ok, thread}
        else
          words when is_binary(words) -> {:error, login()}
          error -> error
        end
      end)

    case made do
      {:ok, %{worktree_state: :ready} = thread} ->
        Shell.moved(thread)
        {:ok, %{"thread" => thread.id}}

      {:ok, thread} ->
        Shell.moved(thread)

        {:ok,
         %{
           "said" =>
             "Setting up #{thread.worktree_branch}. Its thread opens here once the worktree is ready."
         }}

      {:error, reason} ->
        {:error, Shell.thread_error(reason)}
    end
  end

  # Nobody can pick a login here, and its name stays on this machine.
  defp login do
    "This project starts its threads with a login that this link may not use. " <>
      "Change that login, or start the thread, on #{Instances.name()}."
  end

  ## The machine that asks

  @doc """
  The worktrees of project `slug` of the machine `name`, as `OnticWeb.ProjectLive.Worktrees` draws
  them, or why they are not shown. A worktree's `path` is its id there.
  """
  @spec read(String.t(), String.t()) ::
          {:ok, map()} | {:gone, String.t()} | {:error, String.t()}
  def read(name, slug) do
    # Git reads each worktree there first.
    with {:ok, json} <- LinkedProjects.ask(name, slug, "worktrees", @what, wait: :long) do
      sent = for %{"id" => "" <> _, "name" => "" <> _} = row <- list(json["worktrees"]), do: row

      {:ok,
       %{
         state: if(json["repo"] == true, do: :ok, else: :no_repo),
         rows: Enum.map(sent, &row/1),
         status: Map.new(sent, &{&1["id"], status(&1["status"])}),
         pending: for(%{"id" => "" <> _} = thread <- list(json["pending"]), do: pending(thread))
       }}
    end
  end

  @doc "Sends the owner's tap to the machine `name`, once."
  @spec act(String.t(), String.t(), map()) ::
          {:ok, {:open | :said | :refused, String.t()}} | {:error, String.t()}
  def act(name, slug, params) do
    # Ending a session and putting a large tree away take a while.
    case LinkedAsk.post(name, LinkedProjects.path(slug, "worktrees"), params, wait: :long) do
      {:ok, %{"thread" => id}} when is_binary(id) -> {:ok, {:open, Remote.thread_path(name, id)}}
      {:ok, %{"refused" => text}} when is_binary(text) -> {:ok, {:refused, text}}
      {:ok, %{"said" => said}} when is_binary(said) -> {:ok, {:said, said}}
      {:ok, _unreadable} -> {:error, LinkedAsk.undone(name, :late)}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  defp row(json) do
    %{
      entry: %{
        path: json["id"],
        name: json["name"],
        folder: text(json["folder"]) || json["name"],
        branch: text(json["branch"]),
        sha: text(json["sha"]),
        primary?: json["main"] == true,
        locked?: json["locked"] == true
      },
      live?: json["live"] == true,
      removable?: json["removable"] == true,
      threads:
        for(
          %{"id" => "" <> _ = id} = t <- list(json["threads"]),
          do: %{id: id, title: text(t["title"]), harness: harness(t["harness"])}
        ),
      workers:
        for(
          %{"ref" => "" <> _ = ref} = w <- list(json["workers"]),
          do: %{
            ticket_ref: ref,
            title: text(w["title"]),
            mark: Remote.mark_of(w["mark"]) || :template
          }
        ),
      prs:
        for(
          %{"id" => "" <> _ = id, "repo" => "" <> _ = repo, "number" => number} = pr
          when is_integer(number) <- list(json["prs"]),
          do: %{id: id, repo_slug: repo, pr_number: number, checks_state: checks(pr["checks"])}
        )
    }
  end

  defp pending(json) do
    %{
      id: json["id"],
      worktree_branch: text(json["branch"]) || "",
      worktree_state: if(json["failed"] == true, do: :failed, else: :pending),
      worktree_error: text(json["error"])
    }
  end

  defp status(%{"dirty" => dirty, "ahead" => ahead, "behind" => behind})
       when is_integer(dirty) and is_integer(ahead) and is_integer(behind),
       do: %{dirty: dirty, ahead: ahead, behind: behind}

  defp status(_unknown), do: :unknown

  # One of a newer Ontic has no mark here.
  defp harness(name),
    do: Enum.find([:claude, :codex, :antigravity, :grok], &(to_string(&1) == name))

  defp checks("failure"), do: :failure
  defp checks("success"), do: :success
  defp checks(_other), do: nil

  defp list(value), do: if(is_list(value), do: value, else: [])
  defp text(value), do: if(is_binary(value), do: value)
end
