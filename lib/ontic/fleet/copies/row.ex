defmodule Ontic.Fleet.Copies.Row do
  @moduledoc """
  What the kinds of record that are rows of a table have in common
  (`Ontic.Fleet.Copies.ThreadRecord`, `SessionRecord`, `HoldRecord`, `ArtifactRecord`,
  `CheckpointRecord`, `WorkerRecord`, `SwarmRecord`, `SwarmPostRecord` and `FactRecord`).

  A row goes by its id. Its version has its domain too, so one that turns personal goes again
  although nothing else of it changed.
  """
  import Ecto.Query

  alias Ontic.Fleet.Served
  alias Ontic.{Instances, Repo}
  alias Ontic.Projects.Project

  @doc """
  The rows of `query` that are of `domain`, as `Ontic.Fleet.Copies.Kind` wants them. `personal`
  says which are personal, and all others are work. So no row is of none and left out unseen.
  Options: `more`, which changes with what the row's own time does not tell, and is never nil,
  and `at`, the field with that time.
  """
  @spec rows(Ecto.Query.t(), Ecto.Query.dynamic_expr(), Served.domain(), keyword()) ::
          Ecto.Query.t()
  def rows(query, personal, domain, opts \\ []) do
    more = Keyword.get(opts, :more, dynamic(fragment("0")))
    at = Keyword.get(opts, :at, :updated_at)

    of =
      if domain == :personal,
        do: dynamic(coalesce(^personal, false)),
        else: dynamic(not coalesce(^personal, false))

    version =
      dynamic(
        [row],
        type(
          fragment(
            "CAST(? AS TEXT) || ? || CAST(? AS TEXT)",
            field(row, ^at),
            ^" #{domain} ",
            ^more
          ),
          :string
        )
      )

    key = dynamic([row], type(fragment("CAST(? AS TEXT)", row.id), :string))
    query |> where(^of) |> select(^%{key: key, version: version})
  end

  @doc "Whether a row that says nothing of its domain counts as personal: where this machine has both."
  @spec unsaid_personal?() :: boolean()
  def unsaid_personal?, do: :personal in Instances.local_domains()

  @doc "The projects `ids`, by id, so that each can be found on another machine."
  @spec projects([String.t() | nil]) :: %{String.t() => map()}
  def projects(ids) do
    from(p in Project,
      where: p.id in ^present(ids),
      select: {p.id, map(p, [:id, :slug, :name, :repo_key, :domain])}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "The agents `ids`, by id."
  @spec agents([String.t() | nil]) :: %{String.t() => map()}
  def agents(ids) do
    from(a in Ontic.Agents.Agent,
      where: a.id in ^present(ids),
      select: {a.id, map(a, [:id, :slug, :name])}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp present(ids), do: ids |> Enum.reject(&is_nil/1) |> Enum.uniq()
end
