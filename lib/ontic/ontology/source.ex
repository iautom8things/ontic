defmodule Ontic.Ontology.Source do
  @moduledoc """
  A pointer to where evidence lives, stored once per kind and locator
  however many facts cite it. `locator_key` is the locator as canonical
  JSON. `gone_at` is set only on a second definite not-found from the
  origin, at least a day after the first (`first_not_found_at`); a later
  successful read clears both.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:locator, :url, :title],
    system_only: [:kind, :locator_key],
    topics: [:project]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Repo

  @type t :: %__MODULE__{}

  @labels %{
    git_commit: "Git commit",
    git_blob: "Git file",
    github_review: "GitHub review",
    github_pull_request: "GitHub pull request",
    truth_snapshot: "Truth snapshot"
  }

  # Inline citations cannot mint Scribe evidence.
  @writable_kinds [
    :slack_message,
    :slack_thread,
    :jira_issue,
    :jira_comment,
    :bw_ticket,
    :harness_turn,
    :archive_turn,
    :upload,
    :artifact,
    :manual
  ]
  @kinds @writable_kinds ++ Map.keys(@labels)

  def scribe_kinds, do: Map.keys(@labels)
  def writable_kinds, do: @writable_kinds
  def label(kind), do: Map.fetch!(@labels, kind)

  schema "sources" do
    field :kind, Ecto.Enum, values: @kinds
    field :locator, :map
    field :locator_key, :string
    field :url, :string
    field :title, :string
    field :observed_at, :utc_datetime_usec
    field :author_account_id, Ecto.UUID
    field :gone_at, :utc_datetime_usec
    field :first_not_found_at, :utc_datetime_usec
    field :project_id, Ecto.UUID
    timestamps()
  end

  @doc "Writes a source or fills its missing author, inside the caller's ledger change."
  @spec insert_or_get!(t()) :: t()
  def insert_or_get!(%__MODULE__{kind: kind}) when kind not in @writable_kinds,
    do: Repo.rollback(:unsupported_source_kind)

  def insert_or_get!(%__MODULE__{} = source), do: upsert!(source)

  def insert_approved!(%__MODULE__{kind: kind} = source) when is_map_key(@labels, kind),
    do: upsert!(source)

  defp upsert!(source) do
    fill_author =
      from s in __MODULE__,
        where: is_nil(s.author_account_id) and fragment("EXCLUDED.author_account_id IS NOT NULL"),
        update: [
          set: [
            author_account_id: fragment("EXCLUDED.author_account_id"),
            updated_at: fragment("EXCLUDED.updated_at")
          ]
        ]

    Repo.insert!(source,
      on_conflict: fill_author,
      conflict_target: [:kind, :locator_key],
      allow_stale: true
    )

    Repo.get_by!(__MODULE__, kind: source.kind, locator_key: source.locator_key)
  end

  @doc "The source kinds."
  def kinds, do: @kinds

  @doc """
  The locator as canonical JSON: compact, with every object's keys as
  strings in sorted order, so equal locators give one key whatever their
  key order and no two different locators share one. Lists and maps nest.
  """
  @spec locator_key(map()) :: String.t()
  def locator_key(%{"instance_id" => _, "board_uuid" => _, "id" => _} = locator),
    do: canonical(Map.take(locator, ~w(instance_id board_uuid id)))

  def locator_key(locator) when is_map(locator), do: canonical(locator)

  defp canonical(map) when is_map(map) and not is_struct(map) do
    pairs =
      map
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {k, v} -> Jason.encode!(k) <> ":" <> canonical(v) end)

    "{" <> pairs <> "}"
  end

  defp canonical(list) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &canonical/1) <> "]"

  defp canonical(value), do: Jason.encode!(value)
end
