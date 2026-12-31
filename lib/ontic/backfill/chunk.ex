defmodule Ontic.Backfill.Chunk do
  @moduledoc """
  One unit of extraction work in a run: an archive chunk, or one approved
  source (a Slack channel, a Jira filter, a bw board, an artifact location).

  An archive chunk names its records by the archive id and each record's own
  uuid (ontic.backfill.locators_by_record_uuid): `first_uuid`, `last_uuid`
  and `items`, one `%{"id" => uuid, "at" => time}` per record in order. A
  source unit's `items` are the messages, issues, tickets or files its job
  fetched, each with its locator. No row holds text from a record
  (ontic.backfill.chunks_keep_no_text). Two weeks after a run ended a done archive chunk keeps
  only the first of its `items`, which names its file (`shorten_before/1`). Its records are those
  from `first_uuid` to `last_uuid`.

  `status` is the idempotence key (ontic.backfill.chunk_status_idempotence):
  a done chunk never runs again, and a chunk's live candidates are those of
  its last attempt. `refused` counts the archive candidates the screen
  refused in that attempt, for the digest.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [:source, :target, :first_uuid, :last_uuid, :items, :status, :reason],
    topics: [:project]

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Repo}
  alias Ontic.Backfill.Run

  @type t :: %__MODULE__{}

  @sources [:archive, :slack, :jira, :bw, :artifacts]

  schema "backfill_chunks" do
    field :run_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :source, Ecto.Enum, values: @sources
    field :n, :integer
    field :target, :string
    field :archive_id, Ecto.UUID
    field :first_uuid, :string
    field :last_uuid, :string
    field :items, {:array, :map}, default: []
    field :record_count, :integer, default: 0
    field :token_count, :integer, default: 0

    field :status, Ecto.Enum,
      values: [:pending, :running, :waiting, :done, :failed],
      default: :pending

    field :attempts, :integer, default: 0
    field :session_id, Ecto.UUID
    field :reason, :string
    field :retry_at, :utc_datetime_usec
    field :refused, :integer, default: 0
    timestamps()
  end

  @doc "The source kinds a chunk can read."
  def sources, do: @sources

  @doc "Whether the chunk is finished for good this attempt: done or failed."
  @spec finished?(t()) :: boolean()
  def finished?(%__MODULE__{status: status}), do: status in [:done, :failed]

  @doc "The source kind a candidate drawn from this chunk cites."
  @spec source_kind(t()) :: atom()
  def source_kind(%__MODULE__{source: :archive}), do: :archive_turn
  def source_kind(%__MODULE__{source: :slack}), do: :slack_message
  def source_kind(%__MODULE__{source: :jira}), do: :jira_issue
  def source_kind(%__MODULE__{source: :bw}), do: :bw_ticket
  def source_kind(%__MODULE__{source: :artifacts}), do: :artifact

  # A list has an entry for each record of the chunk.
  @lists 50

  @doc """
  Shortens the lists of the done archive chunks of the runs that ended before `before`. A
  source's items stay: the next pass goes on from them.
  """
  @spec shorten_before(DateTime.t()) :: :ok
  def shorten_before(before) do
    Repo.all(
      from c in __MODULE__,
        join: r in Run,
        on: r.id == c.run_id,
        where: r.status == :done and r.finished_at < ^before,
        where: c.source == :archive and c.status == :done and c.record_count > 1,
        select: c.id
    )
    |> Enum.chunk_every(@lists)
    |> Enum.each(&shorten/1)
  end

  # A chunk from before the items named their file stays whole.
  defp shorten(ids) do
    long =
      for %{items: [%{"file_id" => "" <> _} = first, _next | _]} = chunk <-
            Repo.all(from c in __MODULE__, where: c.id in ^ids),
          do: Ecto.Changeset.change(chunk, items: [first])

    if long != [] do
      {:ok, _done} =
        Ledger.transact(
          {:system, :retention},
          "Shortened the lists of a finished backfill",
          fn _ ->
            Enum.each(long, &Repo.update!/1)
            {:ok, :shortened}
          end
        )
    end

    :ok
  end

  @doc "Whether `shorten_before/1` left the chunk only the first of its items."
  @spec short?(t()) :: boolean()
  def short?(%__MODULE__{items: [_one], record_count: count}), do: count > 1
  def short?(%__MODULE__{}), do: false

  @doc "The item of the chunk with `id`, or nil."
  @spec item(t(), String.t()) :: map() | nil
  def item(%__MODULE__{items: items}, id), do: Enum.find(items, &(&1["id"] == id))
end
