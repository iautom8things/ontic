defmodule Ontic.Spaces do
  @moduledoc """
  Spaces inside Work and Personal (ontic.domains.req.spaces). A space
  gathers projects under a name, a mark and a tint so the focus strip can
  narrow to them, and it is never a domain: a project in a space keeps
  its own domain, and the composite foreign key `projects_space_wall`
  holds it equal to the space's, so `Ontic.Domains.default_runtime/1` answers
  for a project in a space exactly as it does for the space's domain.

  Every write goes through `Ontic.Ledger.transact/4`. The live spaces sit
  in `persistent_term`, so the strip and the focus read them with no
  query: `Ontic.Ledger.Listener` refreshes them when a change touches
  `spaces`, and each write here refreshes them once it commits. In tests
  each async owner keeps its own entry.

  There is no most: past four, spaces share the four tints, and the strip
  scrolls. A space with projects deletes only with `move: true`,
  which moves them back to the space's domain in the same change;
  `restore/2` takes a delete back.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Repo}
  alias Ontic.Projects.Project
  alias Ontic.Spaces.Space

  @type error ::
          :not_found
          | {:holds_projects, pos_integer()}
          | {:wrong_wall, :work | :personal}
          | Ecto.Changeset.t()

  ## Reads

  @doc "The live spaces: Work's first, then Personal's, each in its order."
  @spec list() :: [Space.t()]
  def list do
    case :persistent_term.get(key(), nil) do
      nil -> :persistent_term.get(key(nil), [])
      spaces -> spaces
    end
  end

  @doc "The live space with `slug`, from the cache, or nil."
  @spec by_slug(String.t()) :: Space.t() | nil
  def by_slug(slug), do: Enum.find(list(), &(&1.slug == slug))

  @doc "The live space with `id`, from the cache, or nil."
  @spec get(String.t() | nil) :: Space.t() | nil
  def get(nil), do: nil
  def get(id), do: Enum.find(list(), &(&1.id == id))

  @doc "The live spaces of `domain`."
  @spec in_domain(:work | :personal) :: [Space.t()]
  def in_domain(domain), do: Enum.filter(list(), &(&1.domain == domain))

  @doc "The tint the fewest live spaces wear, the first of them on a tie."
  @spec next_tint([Space.t()]) :: String.t()
  def next_tint(spaces \\ list()) do
    worn = Enum.frequencies_by(spaces, & &1.tint)
    Enum.min_by(Space.tints(), &Map.get(worn, &1, 0))
  end

  @doc "How many projects each live space holds, by space id."
  @spec project_counts() :: %{String.t() => pos_integer()}
  def project_counts do
    Repo.all(
      from p in Project,
        where: not is_nil(p.space_id),
        group_by: p.space_id,
        select: {p.space_id, count(p.id)}
    )
    |> Map.new()
  end

  @doc """
  A space's mark from its name: the first letters of its first two words,
  or the first letter of a one-word name, upper case, so a mark never
  spells a word of its own.
  """
  @spec monogram(String.t()) :: String.t()
  def monogram(name) do
    words = name |> String.split(~r/[^[:alnum:]]+/u, trim: true)

    letters =
      case words do
        [one, two | _] -> String.first(one) <> String.first(two)
        [one] -> String.first(one)
        [] -> "S"
      end

    String.upcase(letters)
  end

  @doc "A slug from a space's name, as a project's is made."
  @spec slugify(String.t()) :: String.t()
  def slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> String.slice(0, 40)
    |> String.trim("-")
  end

  ## Writes

  @doc """
  Makes a space in `domain` named `label`, with `opts`' `:mark` (else its
  monogram) and `:tint` (else `next_tint/1`), as `opts[:actor]` (default
  `:owner`).
  """
  @spec create(:work | :personal, String.t(), keyword()) :: {:ok, Space.t()} | {:error, error()}
  def create(domain, label, opts \\ []) when domain in [:work, :personal] do
    label = String.trim(label || "")
    mark = blank(opts[:mark]) || monogram(label)
    actor = Keyword.get(opts, :actor, :owner)

    write(actor, "Made the space #{label}", fn _change ->
      live = Repo.all(from s in Space, where: is_nil(s.deleted_at))
      position = live |> Enum.filter(&(&1.domain == domain)) |> length()

      %Space{}
      |> Space.changeset(%{
        slug: slugify(label),
        label: label,
        mark: mark,
        domain: domain,
        tint: blank(opts[:tint]) || next_tint(live),
        position: position
      })
      |> Repo.insert()
    end)
  end

  @doc "Renames a space and sets its mark, keeping its slug, so a focus on it holds."
  @spec rename(String.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, Space.t()} | {:error, error()}
  def rename(id, label, mark \\ nil, opts \\ []) do
    write(Keyword.get(opts, :actor, :owner), "Renamed a space", fn _change ->
      with {:ok, space} <- fetch(id) do
        space
        |> Space.changeset(%{label: label, mark: blank(mark) || space.mark})
        |> Repo.update()
      end
    end)
  end

  @doc """
  Deletes a space. One that holds projects refuses with
  `{:holds_projects, n}` unless `move: true`, which moves them back to the
  space's domain in the same change. Returns the space and the ids of the
  projects it moved, which `restore/2` takes.
  """
  @spec delete(String.t(), keyword()) ::
          {:ok, %{space: Space.t(), moved: [String.t()]}} | {:error, error()}
  def delete(id, opts \\ []) do
    write(Keyword.get(opts, :actor, :owner), "Deleted a space", fn _change ->
      with {:ok, space} <- fetch(id) do
        moved = Repo.all(from p in Project, where: p.space_id == ^space.id, select: p.id)

        cond do
          moved != [] and not Keyword.get(opts, :move, false) ->
            {:error, {:holds_projects, length(moved)}}

          true ->
            Repo.update_all(from(p in Project, where: p.id in ^moved), set: [space_id: nil])

            {:ok, space} =
              space
              |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
              |> Repo.update()

            {:ok, %{space: space, moved: moved}}
        end
      end
    end)
  end

  @doc """
  Takes a delete back: the space lives again and the projects it held
  return to it. When another space took its name since, it comes back under
  the next free slug.
  """
  @spec restore(String.t(), [String.t()], keyword()) :: {:ok, Space.t()} | {:error, error()}
  def restore(id, project_ids, opts \\ []) do
    write(Keyword.get(opts, :actor, :owner), "Restored a space", fn _change ->
      case Repo.get(Space, id) do
        nil ->
          {:error, :not_found}

        space ->
          with {:ok, space} <-
                 space
                 |> Space.changeset(%{slug: free_slug(space.slug)})
                 |> Ecto.Changeset.put_change(:deleted_at, nil)
                 |> Repo.update() do
            Repo.update_all(
              from(p in Project, where: p.id in ^project_ids and p.domain == ^space.domain),
              set: [space_id: space.id]
            )

            {:ok, space}
          end
      end
    end)
  end

  defp free_slug(slug) do
    taken = Repo.all(from s in Space, where: is_nil(s.deleted_at), select: s.slug)

    [slug]
    |> Stream.concat(
      Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{String.slice(slug, 0, 36)}-#{&1}")
    )
    |> Enum.find(&(&1 not in taken))
  end

  @doc """
  Puts a project in a space, or back in its domain with nil. Refuses a
  space on the other side of the wall with `{:wrong_wall, domain}`, which
  the database would refuse too.
  """
  @spec move_project(String.t(), String.t() | nil, keyword()) ::
          {:ok, Project.t()} | {:error, error()}
  def move_project(project_id, space_id, opts \\ []) do
    write(Keyword.get(opts, :actor, :owner), "Moved a project to a space", fn _change ->
      with %Project{} = project <- Repo.get(Project, project_id) || {:error, :not_found},
           :ok <- same_wall(project, space_id) do
        project |> Ecto.Changeset.change(space_id: space_id) |> Repo.update()
      end
    end)
  end

  defp same_wall(_project, nil), do: :ok

  defp same_wall(project, space_id) do
    case Repo.one(from s in Space, where: s.id == ^space_id and is_nil(s.deleted_at)) do
      nil -> {:error, :not_found}
      %Space{domain: domain} when domain == project.domain -> :ok
      %Space{domain: domain} -> {:error, {:wrong_wall, domain}}
    end
  end

  defp fetch(id) do
    case Repo.one(from s in Space, where: s.id == ^id and is_nil(s.deleted_at)) do
      nil -> {:error, :not_found}
      space -> {:ok, space}
    end
  end

  # One ledger change, then the cache, so the strip shows the write at once
  # on this node; the listener refreshes it for commits from anywhere else.
  defp write(actor, reason, fun) do
    case Ledger.transact(actor, reason, fun) do
      {:ok, {_change, result}} ->
        refresh()
        {:ok, result}

      {:error, _reason} = error ->
        error
    end
  end

  defp blank(nil), do: nil

  defp blank(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  ## The cache

  @doc """
  Reads the live spaces and stores them. `Ontic.Ledger.Listener` calls it
  at boot and on every change that touches `spaces`.
  """
  @spec refresh() :: [Space.t()]
  def refresh do
    spaces =
      Repo.all(
        from s in Space,
          where: is_nil(s.deleted_at),
          order_by: [asc: s.domain != :work, asc: s.position, asc: s.inserted_at]
      )

    :persistent_term.put(key(), spaces)
    spaces
  end

  @doc "Refreshes at boot; an unreadable table, as before the migration, leaves no spaces."
  @spec warm() :: [Space.t()]
  def warm do
    refresh()
  rescue
    _error ->
      :persistent_term.put(key(), [])
      []
  end

  @doc false
  def forget_for_test, do: :persistent_term.erase(key())

  defp key, do: key(Ontic.Env.async_owner())
  defp key(owner), do: {__MODULE__, owner}
end
