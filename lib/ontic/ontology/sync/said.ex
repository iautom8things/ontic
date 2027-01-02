defmodule Ontic.Ontology.Sync.Said do
  @moduledoc """
  What a linked machine said of a fact that does not count here, because the owner has "Linked
  facts count as confirmed" off (`Ontic.Safety.Switches`): that they confirmed it there, or that
  it ended or got other dates or qualifiers there while they confirmed it here. It waits for their
  review.

  The fact itself reads as it counts here, and `Ontic.Ontology.Sync.Merge.here/2` says how. The
  mark that two machines compare is made from what was said, so both show the same one and nobody
  sends the fact again.

  `review` counts while the fact's `review_rev` is the one written here, and `life` while its
  `life_rev` is. So each change of the fact on this machine answers what was said, and travels.
  """
  use Ecto.Schema

  import Ecto.Query

  alias Ontic.Ontology.Fact
  alias Ontic.Ontology.Sync.Merge
  alias Ontic.Repo
  alias Ontic.Repo.Dialect
  alias Ontic.Safety.Switches

  @type t :: %__MODULE__{}

  @typedoc """
  What waits on a fact that stands here. It `ended` or `changed` on `machine`, or it came from a
  linked machine and `replaces` a decision that the owner confirmed here.
  """
  @type there :: %{what: String.t(), machine: String.t() | nil}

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
        # `stands` tells a query whether it ended there.
        life =
          if here.life != state.life,
            do: Map.put(state.life, :stands, Merge.standing?(state))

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

  @doc "The facts that stand here and wait for the owner, each with what waits (`t:there/0`)."
  @spec waiting() :: Ecto.Query.t()
  def waiting do
    if Switches.on?(:linked_facts), do: held(), else: union(held(), ^replacements())
  end

  defp held do
    from s in __MODULE__,
      join: f in Fact,
      on: f.id == s.fact_id and f.life_rev == s.life_rev,
      where: not is_nil(s.life) and is_nil(f.retired_at) and f.status != :replaced,
      select: %{
        fact_id: s.fact_id,
        what: fragment("CASE WHEN ? THEN 'changed' ELSE 'ended' END", s.life["stands"] == true),
        machine: s.machine
      }
  end

  # `written_by` is set on a fact that came from a linked machine.
  defp replacements do
    from f in Fact,
      as: :fact,
      where: f.predicate == "supersedes" and f.review == :unreviewed,
      where: not is_nil(f.written_by) and is_nil(f.retired_at) and f.status != :replaced,
      where: f.id not in subquery(from h in subquery(held()), select: h.fact_id),
      where:
        exists(
          from c in Fact,
            where: c.subject_id == parent_as(:fact).object_node_id,
            where: c.predicate != "belongs_to" and c.review in [:confirmed, :corrected],
            where: is_nil(c.retired_at) and c.status != :replaced
        ),
      select: %{fact_id: f.id, what: "replaces", machine: type(^nil, :string)}
  end

  @doc "What waits on those of the facts `ids` that wait for the owner."
  @spec there([String.t()]) :: %{String.t() => there()}
  def there([]), do: %{}

  def there(ids) do
    from(w in subquery(waiting()), where: w.fact_id in ^ids)
    |> Repo.all()
    |> Map.new(&{&1.fact_id, Map.take(&1, [:what, :machine])})
  end

  @doc """
  The owner keeps those of the facts `ids` that ended or changed on a linked machine. Their count
  goes up, so they stand there again too, as they are here.
  """
  @spec keep!([String.t()]) :: :ok
  def keep!(ids) do
    case for {id, %{what: what}} <- there(ids), what != "replaces", do: id do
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
