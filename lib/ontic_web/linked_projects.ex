defmodule OnticWeb.LinkedProjects do
  @moduledoc """
  What the page of a project on a linked machine shows beside its workers and threads
  (ontic.web.project.req.linked_project_work): the open commitments and proposals, and the boards
  with what the owner can do with them.

  `OnticWeb.Peer.ProjectController` answers with `answer/2` and `run/3`, in the domains the link
  serves. `read/2` and `act/4` ask it from the other side.
  """
  alias Ontic.{Bw, Projects, Repos}
  alias Ontic.Bw.Boards
  alias Ontic.Fleet.{Protocol, Remote, Shown}
  alias Ontic.Projects.{BoardLinks, Lead, Project, Shared}
  alias Ontic.Repos.Domain
  alias Ontic.Workers.{Commitment, Proposal}
  alias OnticWeb.{LinkedAsk, ThreadGuard}
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.RemoteTabs

  # As many as the Work tab of a project here shows.
  @most 25
  @proposal ~w(id ticket title outcome)a
  # What is missing when the other machine does not say it.
  @what "commitments, proposals and board buttons"

  @typedoc """
  What the link serves, or `{:opened, domain}` for a project that the owner opened to a link for
  `domain` alone and with all of it (`OnticWeb.Peer.Scope.opened_project/2`).
  """
  @type domains :: [:work | :personal] | {:opened, :work | :personal}
  @type board :: %{slug: String.t(), name: String.t(), linked?: boolean()}
  @type found :: %{
          commitments: [map()],
          proposals: [map()],
          boards: [board()],
          linkable: [%{slug: String.t(), name: String.t(), domain: :work | :personal | nil}],
          unlisted: [String.t()],
          watcher: String.t() | nil
        }

  ## The machine that answers

  @doc "The project `slug` here for a link that serves `domains`. One it may not see is `:none`."
  @spec answer(String.t(), domains()) :: {:ok, map()} | :none
  def answer(slug, domains) do
    with {:ok, project} <- shared(slug, domains) do
      boards = boards(project, domains)
      # Who leads an opened project can also be of one that stays closed.
      lead = if not match?({:opened, _only}, domains), do: Lead.lead(project)

      {:ok,
       %{
         "commitments" => project |> commitments() |> RemoteTabs.commitments_json(project.domain),
         "proposals" => for(row <- proposals(project), do: proposal_json(row)),
         "boards" => for(b <- boards, do: Map.put(named(b), "linked", b.explicit?)),
         "linkable" => for(b <- linkable(project, domains), do: named(b)),
         "unlisted" => for(b <- unlisted(project, domains), do: b.name),
         # Whom a pull request can wake, as OnticWeb.Components.WatchPrSheet names it.
         "watcher" => lead && "agent:" <> lead.id
       }}
    end
  end

  @doc "What a link for `domains` reads by: the one domain, nil for both, or an opened project."
  @spec only(domains()) :: Scope.reach()
  def only({:opened, _domain} = reach), do: reach
  def only(domains), do: with([only] <- Enum.uniq(domains), do: only, else: (_both -> nil))

  @doc "The archived threads of project `slug` here, newest first, for its page on another machine."
  @spec archived_json(String.t(), domains()) :: {:ok, map()} | :none
  def archived_json(slug, domains) do
    with {:ok, project} <- shared(slug, domains) do
      threads = Ontic.Threads.list_for_project(project, archived: true)
      # A thread that came from a closed project stays closed.
      reach = with({:opened, _domain} <- domains, do: domains, else: (_own -> nil))
      threads = Scope.known(:thread, threads, reach)
      {:ok, %{"threads" => for(t <- threads, do: Map.take(t, [:id, :title, :harness]))}}
    end
  end

  @doc "The project `slug` here when a link that serves `domains` may see it."
  @spec shared(String.t(), domains()) :: {:ok, Project.t()} | :none
  def shared(slug, {:opened, only}) do
    opened = Map.values(Shared.with_link(only).projects)
    if project = Enum.find(opened, &(&1.slug == slug)), do: {:ok, project}, else: :none
  end

  def shared(slug, domains) do
    case Projects.get_by_slug(slug, as: :owner) do
      %Project{domain: domain} = project ->
        if domain in domains, do: {:ok, project}, else: :none

      _missing ->
        :none
    end
  end

  defp commitments(project),
    do: nil |> ThreadGuard.open_commitments(project) |> Enum.take(@most)

  defp proposals(%{lead_agent_id: nil}), do: []
  defp proposals(project), do: project |> Proposal.pending() |> Enum.take(@most)

  defp proposal_json(row) do
    thread = with "/chat/" <> thread <- row.source, do: thread
    row |> Map.take(@proposal) |> Map.put(:thread, thread)
  end

  defp named(%{slug: slug, name: name, domain: domain}),
    do: %{"slug" => slug, "name" => name, "domain" => domain}

  # Which boards an opened project has is set up on this machine alone, so none has Unlink.
  defp boards(project, {:opened, only}) do
    for board <- only |> Shared.boards() |> Map.get(project.id, []),
        do: %{board | explicit?: false}
  end

  defp boards(project, domains),
    do: for(board <- BoardLinks.for_project(project), board.domain in domains, do: board)

  # A board that the link may not see is left out with no word about it.
  defp linkable(_project, {:opened, _only}), do: []

  defp linkable(project, domains) do
    for %{allowed?: true, board: board} <- BoardLinks.available_to_link(project),
        board.domain in domains,
        do: board
  end

  # Boards in the project's folder that the list there does not have, each with its domain.
  defp unlisted(_project, {:opened, _only}), do: []

  defp unlisted(project, domains) do
    only = if match?([_one], Enum.uniq(domains)), do: hd(domains)

    for %{path: path} = found <- BoardLinks.unlisted_for_project(project),
        %{has_bw_board?: true} = entry <- [Repos.by_path(path)],
        {domain, _source} = Domain.classify(path, entry[:remote_owner], Boards.entries()),
        domain in domains and Scope.folder?(only, path),
        do: Map.put(found, :domain, domain)
  end

  @doc """
  Does what the owner tapped on another machine: `act` on the commitment or the board `id` of
  project `slug`. Answers what the owner reads, or `:none` for a project the link may not see.
  """
  @spec run(String.t(), map(), domains()) :: {:ok, String.t()} | {:error, String.t()} | :none
  def run(slug, %{"act" => act, "id" => id}, domains) when is_binary(id) do
    with {:ok, project} <- shared(slug, domains), do: do_it(act, id, project, domains)
  end

  def run(_slug, _params, _domains), do: {:error, "Name what to do, and with what."}

  defp do_it("undo", id, project, _domains) do
    case Commitment.undo(project, id) do
      {:ok, row} ->
        Commitment.broadcast(row.project_id)
        {:ok, Commitment.receipt(row)}

      _changed ->
        {:error, "The instruction changed. Check the ticket before trying again."}
    end
  end

  defp do_it(act, id, project, _domains) when act in ~w(retry done) do
    if Enum.any?(ThreadGuard.open_commitments(nil, project), &(&1.id == id)),
      do: settle(act, id),
      else: {:error, "That is no longer open."}
  end

  defp do_it("sync_board", slug, project, domains) do
    with %{name: name, path: path} <- find(boards(project, domains), slug) do
      case Bw.sync(:owner, path, links: false) do
        {:ok, _done} -> {:ok, "Synced #{name}."}
        _failed -> {:error, "Could not sync #{name}."}
      end
    end
  end

  defp do_it("link_board", slug, project, domains) do
    with %{name: name, path: path} <- find(linkable(project, domains), slug) do
      case BoardLinks.link(project, path, by: :owner) do
        {:ok, _link} -> {:ok, "Linked #{name}."}
        {:error, _why} -> {:error, "Could not link #{name}. Try again."}
      end
    end
  end

  defp do_it("unlink_board", slug, project, domains) do
    with %{name: name, path: path} <-
           project |> boards(domains) |> Enum.filter(& &1.explicit?) |> find(slug) do
      BoardLinks.unlink(project, path, by: :owner)
      {:ok, "Unlinked #{name}."}
    end
  end

  defp do_it("add_board", name, project, domains) do
    with %{path: path, domain: domain} <-
           Enum.find(unlisted(project, domains), &(&1.name == name)),
         {:ok, _board} <- Bw.add_board_path(:owner, path, domain, watch_on_home: false) do
      {:ok, "Added #{name}. Its tickets stay off Home until you watch it."}
    else
      _gone ->
        {:error, "That board is no longer in this project's folder, so nothing was added."}
    end
  end

  defp do_it(_act, _id, _project, _domains),
    do: {:error, "This machine does not know that action."}

  defp find(boards, slug),
    do: Enum.find(boards, {:error, "That board is not there any more."}, &(&1.slug == slug))

  defp settle("retry", id) do
    case ThreadGuard.retry_commitment(id) do
      {:ok, _row} -> {:ok, "Retrying commitment."}
      _failed -> {:error, "That did not work. Look again."}
    end
  end

  defp settle("done", id) do
    case ThreadGuard.resolve_commitment(id, :done) do
      {:ok, _row} -> {:ok, "Marked done."}
      _failed -> {:error, "That did not work. Look again."}
    end
  end

  ## The machine that asks

  @doc """
  Whether the `project` that a machine sent has its facts, timeline and commitments here. One that
  is only shared has not, unless its machine shares it as a whole.
  """
  @spec whole?(map()) :: boolean()
  def whole?(project), do: project["shared"] != true or project["whole"] == true

  @doc """
  The domains whose facts the page of project `slug` of the machine `name` shows, or nil without
  that machine: those of its link, and both for a project that its machine shares as a whole.
  """
  @spec shown(String.t(), String.t()) :: [:work | :personal] | nil
  def shown(name, slug) do
    with %{allowed_domains: domains} <- Shown.get(name),
         do: if(Remote.shared_whole?(name, slug), do: [:work, :personal], else: domains)
  end

  @doc """
  What project `slug` of the machine `name` has, or why it is not shown. `{:gone, why}` is the
  machine's own refusal, such as for a project that the link may not see any more.
  """
  @spec read(String.t(), String.t()) ::
          {:ok, found()} | {:gone, String.t()} | {:error, String.t()}
  def read(name, slug) do
    with {:ok, json} <- ask(name, slug, "work", @what), do: {:ok, found(json, name)}
  end

  @doc "The archived threads of project `slug` of the machine `name`, as its page draws them."
  @spec archived(String.t(), String.t()) ::
          {:ok, [%{id: String.t(), title: String.t() | nil, harness: atom()}]}
          | {:gone, String.t()}
          | {:error, String.t()}
  def archived(name, slug) do
    with {:ok, json} <- ask(name, slug, "archived", "archived threads") do
      {:ok,
       for %{"id" => "" <> _ = id} = thread <- list(json["threads"]) do
         %{id: id, title: text(thread["title"]), harness: harness(thread["harness"])}
       end}
    end
  end

  @doc "A harness that another machine names. One of a newer Ontic has no mark here."
  @spec harness(term()) :: atom()
  def harness(name),
    do: Enum.find([:claude, :codex, :antigravity, :grok], &(to_string(&1) == name))

  @doc """
  Asks the machine `name` for one `part` of project `slug`, unless its Ontic is too old. `what` is missing without the answer. `params` and
  `opts` are those of `OnticWeb.LinkedAsk.get/4`.
  """
  @spec ask(String.t(), String.t(), String.t(), String.t(), keyword(), keyword()) ::
          {:ok, map()} | {:gone, String.t()} | {:error, String.t()}
  def ask(name, slug, part, what, params \\ [], opts \\ []) do
    with nil <- silent(name, part, what),
         {:ok, json} <- LinkedAsk.get(name, path(slug, part), params, opts) do
      {:ok, json}
    else
      {:error, {:refused, why}} -> {:gone, why}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, what)}
      why -> {:error, why}
    end
  end

  # A machine that is not in the list is as good as away.
  defp silent(name, part, what) do
    machines = LinkedAsk.machines(what, older(part))
    {_name, why} = List.keyfind(machines, name, 0, {name, LinkedAsk.away(name, what)})
    why
  end

  defp older("autonomy"), do: &(not Protocol.takes_acts?(&1))
  defp older(_part), do: &Protocol.too_old?/1

  @doc "Sends the owner's tap to the machine `name`, once. Answers what to say."
  @spec act(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def act(name, slug, act, id) do
    # A sync talks to the board's remote.
    case LinkedAsk.post(name, path(slug, "work"), %{"act" => act, "id" => id}, wait: :long) do
      {:ok, %{"said" => said}} when is_binary(said) -> {:ok, said}
      {:ok, _unreadable} -> {:error, LinkedAsk.undone(name, :late)}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  @doc "Where a machine answers for one `part` of project `slug`."
  @spec path(String.t(), String.t()) :: String.t()
  def path(slug, part),
    do: "/peer/v1/operator/projects/#{URI.encode(slug, &URI.char_unreserved?/1)}/#{part}"

  defp found(json, name) do
    %{
      commitments: RemoteTabs.commitments(json["commitments"]),
      proposals:
        for(%{"id" => "" <> _} = row <- list(json["proposals"]), do: proposal(row, name)),
      boards: boards_of(json["boards"]),
      linkable: boards_of(json["linkable"]),
      unlisted: Enum.filter(list(json["unlisted"]), &is_binary/1),
      watcher: with(watcher when not is_binary(watcher) <- json["watcher"], do: nil)
    }
  end

  defp proposal(row, name) do
    %{
      id: row["id"],
      ticket: text(row["ticket"]),
      title: text(row["title"]),
      outcome: text(row["outcome"]),
      source: with("" <> _ = thread <- row["thread"], do: Remote.thread_path(name, thread))
    }
  end

  defp boards_of(json) do
    for %{"slug" => "" <> _ = slug, "name" => "" <> _ = name} = board <- list(json) do
      %{
        slug: slug,
        name: name,
        domain: Enum.find([:work, :personal], &(to_string(&1) == board["domain"])),
        linked?: board["linked"] == true
      }
    end
  end

  defp list(value), do: if(is_list(value), do: value, else: [])
  defp text(value), do: if(is_binary(value), do: value)
end
