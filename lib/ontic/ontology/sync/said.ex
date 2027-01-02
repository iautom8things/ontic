defmodule Ontic.Ontology.Sync.Said do
  @moduledoc """
  What a linked machine said of a fact that does not count here, because the owner has "Linked
  facts count as confirmed" off (`Ontic.Safety.Switches`): that they confirmed it there, or that
  it ended there while they confirmed it here. It waits for their review.

  The fact itself reads as it counts here, and `Ontic.Ontology.Sync.Merge.here/2` says how. The
  mark that two machines compare is made from what was said, so both show the same one and nobody
  sends the fact again.

  `review` counts while the fact's `review_rev` is the one written here, and `life` while its
  `life_rev` is. So each change of the fact on this machine answers what was said, and travels.
  """
  use Ecto.Schema

  import Ecto.Query

  alias Ontic.Ontology.Fact
  alias Ontic.Repo
  alias Ontic.Repo.Dialect

  @type t :: %__MODULE__{}

  @primary_key {:fact_id, Ecto.UUID, autogenerate: false}
  schema "fact_sync_said" do
    field :machine, :string
    field :review_rev, :integer
    field :review, :map
    field :life_rev, :integer
    field :life, :map
  end

  @life ~w(rev ended retired_at end_reason valid_from valid_to replaced_by qualifiers)a
  @review ~w(rev state agent_changed)a

  @doc "`state` as it travels: what was said stands over what counts here."
  @spec over(map(), t() | nil) :: map()
  def over(state, nil), do: state

  def over(%{life: life, review: review} = state, said) do
    %{
      state
      | life: if(said.life && said.life_rev == life.rev, do: atoms(said.life, @life), else: life),
        review:
          if(said.review && said.review_rev == review.rev,
            do: atoms(said.review, @review),
            else: review
          )
    }
  end

  defp atoms(map, keys), do: Map.new(keys, &{&1, map[to_string(&1)]})

  @doc "Keeps what `machine` said of each row that counts as something else here."
  @spec note!([map()], String.t() | nil) :: :ok
  def note!(rows, machine) do
    ids = for row <- rows, do: row.state.id
    Repo.delete_all(from s in __MODULE__, where: s.fact_id in ^ids)

    entries =
      for %{state: state, here: here} <- rows,
          here != Map.take(state, [:life, :review]) do
        life = if here.life != state.life, do: state.life
        review = if here.review != state.review, do: state.review

        %{
          fact_id: state.id,
          machine: machine,
          review_rev: review && review.rev,
          review: review,
          life_rev: life && life.rev,
          life: life
        }
      end

    Repo.insert_all(__MODULE__, entries)
    :ok
  end

  @doc "The facts that stand here and ended on a linked machine, each with its name."
  @spec ends() :: Ecto.Query.t()
  def ends do
    from s in __MODULE__,
      join: f in Fact,
      on: f.id == s.fact_id and f.life_rev == s.life_rev,
      where: not is_nil(s.life) and is_nil(f.retired_at) and f.status != :replaced,
      select: %{fact_id: s.fact_id, machine: s.machine}
  end

  @doc "Of the facts `ids`, those that ended on a linked machine and stand here, with its name."
  @spec ended([String.t()]) :: %{String.t() => String.t()}
  def ended([]), do: %{}

  def ended(ids) do
    from(s in ends(), where: s.fact_id in ^ids)
    |> Repo.all()
    |> Map.new(&{&1.fact_id, &1.machine})
  end

  @doc """
  The owner keeps those of the facts `ids` that ended on a linked machine. Their count goes up, so
  they stand there again too.
  """
  @spec keep!([String.t()]) :: :ok
  def keep!(ids) do
    case ids |> ended() |> Map.keys() do
      [] ->
        :ok

      ids ->
        Dialect.fact_sync(Repo, "change")
        Repo.update_all(from(f in Fact, where: f.id in ^ids), inc: [life_rev: 1])
        Dialect.fact_sync(Repo, "")
        :ok
    end
  end
end
