defmodule Ontic.Sentry.Setup do
  @moduledoc """
  Starts and stops the watch of a Sentry project (ontic.sentry.setup). The owner names the project
  of Ontic, the login, the place as `checkout-api/production` and the claims board.

  The claim comes first (`Ontic.Sentry.Claim`), then the link with its subscription in one
  transaction. When that is refused, the claim is given back. A place that this machine watched
  before gets its old link again, so its incidents are there with their tickets.
  """
  import Ecto.Query

  alias Ontic.{Bw, Events, Instances, Projects, Repo, Repos, Sentry}
  alias Ontic.Events.Linked
  alias Ontic.Projects.{BoardLinks, LeadPin, Project}
  alias Ontic.Repos.GitMeta
  alias Ontic.Sentry.{Claim, Incident, Link}

  @kinds ~w(issue.state place.state)
  @place ~r/\A(\d+)\/(.+)\z/
  # The question which project a name means claims nothing yet, so no number of an owner is above it.
  @asking 9_007_199_254_740_991

  @type login :: %{
          machine: String.t(),
          provider: String.t(),
          workspace: String.t(),
          login: String.t()
        }

  @doc """
  Watches `named` on `login` for `project`, with its claim on `claims_board`. Every refusal is a
  sentence for the owner. It asks Sentry, the linked machines and the board's remote.
  """
  @spec watch(Project.t(), login(), String.t(), Path.t()) ::
          {:ok, Link.t()} | {:error, String.t()}
  def watch(%Project{id: id}, login, named, claims_board) do
    claims_board = Path.expand(claims_board)

    with :ok <- name(Instances.name()),
         {:ok, project} <- project(id),
         {:ok, board} <- board(project),
         {:ok, remote} <- remote(claims_board),
         {:ok, filter, place} <- place(login, named) do
      # One at a time, so a claim of this machine without a link is never one that still goes on.
      # The lock belongs to the process, so a setup that is cut off leaves none behind.
      lock = {{__MODULE__, place.tenant, place.project_id}, self()}
      where = %{board: board, claims_board: claims_board, remote: remote}
      :global.trans(lock, fn -> start(project, login, filter, place, where) end, [node()])
    end
  end

  defp start(project, login, filter, place, where) do
    %{board: board, claims_board: claims_board, remote: remote} = where

    with old = earlier(place),
         :ok <- idle(old, place),
         :ok <- one_claims_board(place, remote),
         {:ok, claim} <- claim(claims_board, place, old) do
      fields = %{
        home_machine: Instances.name(),
        home_gen: claim.home_gen,
        tenant: place.tenant,
        sentry_project_id: place.project_id,
        sentry_project_slug: place.slug,
        environment: place.environment,
        board: board,
        claims_board: claims_board,
        claims_remote: remote,
        claim_ticket_id: claim.ticket_id,
        claim_checked_at: DateTime.utc_now()
      }

      with {:ok, checked} <- Events.check_watch(login, filter, claim.home_gen),
           {:ok, link} <- save(project, login, checked, old, fields) do
        {:ok, link}
      else
        {:error, why} ->
          Claim.withdraw(claims_board, claim)
          {:error, why}
      end
    end
  end

  @doc """
  Stops the watch for good and frees its claim for this machine alone. Its rows stay. When the
  claims board does not answer the watch is paused, and stopping again goes on from there.
  """
  @spec stop(Link.t(), String.t()) :: {:ok, Link.t()} | {:error, String.t()}
  def stop(%Link{id: id}, reason) do
    link = pause(id)
    claim = %{ticket_id: link.claim_ticket_id, home_gen: link.home_gen}

    with false <- link.status == :ended,
         :ok <- Claim.stop(link.claims_board, claim, history(id)) do
      ended = %{status: :ended, ended_at: DateTime.utc_now(), end_reason: reason}
      {:ok, Repo.update!(Ecto.Changeset.change(link, ended))}
    else
      true -> {:ok, link}
      {:error, why} -> {:error, words(why, link.sentry_project_slug)}
    end
  end

  @doc "How many rows a link has, and a digest over what each one is now."
  @spec history(String.t()) :: Claim.history()
  def history(link_id) do
    rows =
      Repo.all(
        from i in Incident,
          where: i.link_id == ^link_id,
          order_by: i.n,
          select: {i.n, i.sentry_issue_id, i.episode, i.revision, i.state}
      )

    text = Enum.map(rows, fn row -> [row |> Tuple.to_list() |> Enum.join(":"), "\n"] end)
    {length(rows), Base.encode16(:crypto.hash(:sha256, text), case: :lower)}
  end

  @doc "Pauses the link `id`. Nothing is written to its rows from here on, so their digest stays true."
  @spec pause(String.t()) :: Link.t()
  def pause(id) do
    {:ok, link} =
      Repo.transaction(fn ->
        Sentry.lock!(id)
        link = Repo.get!(Link, id)

        if link.status == :ended,
          do: link,
          else: Repo.update!(Ecto.Changeset.change(link, status: :paused))
      end)

    :ok = Events.end_for_target({:sentry_link, id}, :watch_stopped)
    link
  end

  defp save(project, login, checked, old, fields) do
    link = old || %Link{wish_gen: 0}
    numbers = %{home_gen: fields.home_gen, last_obs: link.last_obs}

    # What is new is new since the first state of this watch, so nothing of the old baseline stays.
    fields =
      Map.merge(fields, %{
        project_id: project.id,
        status: :seeding,
        wish_gen: link.wish_gen + 1,
        baseline_at: nil,
        baseline_ids: [],
        baseline_obs: nil,
        ended_at: nil,
        end_reason: nil
      })

    Repo.transaction(fn ->
      Events.lock!()
      if old, do: Sentry.lock!(old.id)
      with {:error, why} <- project(project.id), do: Repo.rollback(why)

      %{target_id: id} =
        Events.watch!(login, checked, numbers, fn source ->
          fields = Map.put(fields, :source_id, source.id)
          {:sentry_link, Repo.insert_or_update!(Ecto.Changeset.change(link, fields)).id}
        end)

      Repo.get!(Link, id)
    end)
  end

  ## What has to hold first

  # This machine's own name can be anything its config says.
  defp name(machine) do
    if Claim.fits?(machine),
      do: :ok,
      else:
        {:error,
         "This machine is called \"#{machine}\". To watch Sentry its name needs letters, digits, dots and dashes alone, at most 100."}
  end

  defp project(id) do
    project = Projects.get(id, as: :owner)
    pin = project && LeadPin.read(project)

    cond do
      project == nil or project.archived_at != nil ->
        {:error, "This project is not open."}

      project.domain != :work ->
        {:error, "Only a work project can watch Sentry."}

      pin != nil and pin.tied != nil ->
        {:error, "#{project.name} has two leads now. Pick one first."}

      pin != nil and not pin.here? ->
        {:error, "#{pin.machine} leads #{project.name}. Start the watch there."}

      project.repo_key == nil or Repos.Catalog.by_key(project.repo_key) == nil ->
        {:error, "#{project.name} has no repository on this machine."}

      true ->
        {:ok, project}
    end
  end

  defp board(project) do
    case BoardLinks.for_project(project) do
      [%{path: path}] -> {:ok, path}
      [] -> {:error, "#{project.name} has no board on this machine."}
      _many -> {:error, "#{project.name} has more than one board. Leave it one for its tickets."}
    end
  end

  # The same board has another folder on each machine. Its remote is what they share.
  defp remote(board) do
    with true <- Bw.listed?(board, :work),
         {:ok, _dir, "" <> _ = remote} <- GitMeta.board_origin(board) do
      {:ok, remote}
    else
      false -> {:error, "The claims board has to be a work board of this machine."}
      _none -> {:error, words(:no_remote, nil)}
    end
  end

  # An Ontic from before the watches gives the name back as it came.
  defp place(login, named) do
    asked = %{"kinds" => @kinds, "resources" => [named]}

    with {:ok, %{filter: %{"resources" => [resource]} = filter}} <-
           Events.check_watch(login, asked, @asking),
         [_all, project_id, environment] <- Regex.run(@place, resource) do
      slug = named |> String.split("/") |> hd()

      {:ok, filter,
       %{tenant: login.workspace, project_id: project_id, slug: slug, environment: environment}}
    else
      {:error, why} ->
        {:error, why}

      _older ->
        {:error,
         "#{login.machine} runs an Ontic that cannot watch a Sentry project yet. Update it there."}
    end
  end

  defp earlier(place) do
    Repo.one(
      from l in Link,
        where: l.tenant == ^place.tenant and l.sentry_project_id == ^place.project_id,
        order_by: [desc: l.inserted_at],
        limit: 1
    )
  end

  defp idle(%Link{status: status} = link, place) when status in [:seeding, :shadow, :active] do
    if link.home_machine == Instances.name(),
      do: {:error, "#{place.slug} is watched here already."},
      else: :ok
  end

  defp idle(_none_or_stopped, _place), do: :ok

  # Two claims boards for one organization would let two machines watch the same project. A machine
  # that watches one knows the board. The first watch of a machine asks all others.
  defp one_claims_board(place, remote) do
    case Sentry.claims_boards()[place.tenant] do
      ^remote -> :ok
      nil -> place.tenant |> Linked.claims_boards() |> Enum.find_value(:ok, &refuses(&1, remote))
      other -> {:error, "The claims board of this Sentry organization is #{other}."}
    end
  end

  defp refuses({_machine, {:ok, known}}, remote) when known in [nil, remote], do: nil

  defp refuses({machine, {:ok, other}}, _remote),
    do: {:error, "#{machine} knows #{other} as the claims board of this Sentry organization."}

  defp refuses({machine, {:error, why}}, _remote) do
    {:error, "The first watch needs an answer from every linked machine. #{machine}: #{why}"}
  end

  defp claim(board, place, old) do
    mine =
      if old && old.home_machine == Instances.name(),
        do: %{home_gen: old.home_gen, history: history(old.id)}

    with {:error, why} <- Claim.take(board, Map.take(place, [:tenant, :project_id, :slug]), mine),
         do: {:error, words(why, place.slug)}
  end

  defp words({:held, machine, _gen}, slug), do: "#{slug} is watched on #{machine} already."

  defp words({:moved, machine}, slug),
    do: "#{machine} watched #{slug} before and has its history. It cannot start empty here."

  defp words(:met_another, slug),
    do: "Another machine set up #{slug} at the same moment. Try again."

  defp words(:no_remote, _slug),
    do: "The claims board has no remote that other machines can see. Pick one that has."

  defp words({:board, why}, _slug), do: "The claims board does not answer: #{said(why)}"

  defp said(why) when is_binary(why), do: why
  defp said(why), do: inspect(why)
end
