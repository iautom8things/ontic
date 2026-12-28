defmodule Ontic.Agents.Version do
  @moduledoc """
  One immutable version of an agent's definition. Postgres refuses UPDATE
  and DELETE on `agent_versions`; a save or a restore inserts the next one.

  A tool grant is `<family>.<tool>`, or `<family>.*` for a whole family.
  `builtin_tools` false turns the harness's own tools off. `effort` is the
  effort level its sessions run at, one its harness takes
  (`Ontic.Harness.Models.efforts/1`); nil runs at the harness's default.
  """
  use Ontic, :schema

  alias Ontic.Autonomy
  alias Ontic.Harness.Models

  use Ontic.Ledger.Schema,
    agent_writable: [:instructions, :tools, :tools_off, :skills, :mcpd_mounts, :model, :profile],
    system_only: [:harness, :permission, :effort, :autonomy, :blueprint_role, :default_instance],
    topics: ["agents"]

  @type t :: %__MODULE__{}

  @definition [
    :instructions,
    :tools,
    :tools_off,
    :skills,
    :mcpd_mounts,
    :builtin_tools,
    :harness,
    :model,
    :effort,
    :profile,
    :permission,
    :autonomy,
    :blueprint_role,
    :default_instance
  ]

  schema "agent_versions" do
    belongs_to :agent, Ontic.Agents.Agent
    field :n, :integer
    field :instructions, :string, default: ""
    field :tools, {:array, :string}, default: []
    # The tools every agent has that were switched off for this one. Nil on a
    # version from before there were any: Ontic.Agents.tools_off/1 reads its history.
    field :tools_off, {:array, :string}
    field :skills, {:array, :string}, default: []
    field :mcpd_mounts, {:array, :string}, default: []
    field :builtin_tools, :boolean, default: true
    field :harness, Ecto.Enum, values: [:claude, :codex, :antigravity, :grok]
    field :model, :string
    field :effort, Ecto.Enum, values: [:low, :medium, :high, :xhigh, :max, :ultra, :persistent]
    field :profile, :string
    field :permission, Ecto.Enum, values: [:run_free, :ask]
    field :autonomy, :map, default: %{}
    field :blueprint_role, :string
    field :default_instance, :string
    field :change_id, Ecto.UUID
    timestamps(updated_at: false)
  end

  @doc "The definition fields a version holds."
  def definition, do: @definition

  @doc false
  def changeset(version, attrs) do
    version
    |> Ecto.Changeset.cast(attrs, @definition)
    |> Ontic.Domains.put_name_here()
    |> normalize_mounts_change()
    |> normalize_autonomy_change()
    |> Ecto.Changeset.update_change(:blueprint_role, &trim_optional/1)
    |> Ecto.Changeset.update_change(:default_instance, &trim_optional/1)
    |> Ecto.Changeset.validate_required([:harness, :model, :profile, :permission])
    |> validate_effort()
  end

  @doc "Normalizes one mcpd mount name: trimmed and lowercased, because mcpd routes are case-sensitive."
  @spec normalize_mount(String.t()) :: String.t()
  def normalize_mount(name) when is_binary(name), do: name |> String.trim() |> String.downcase()

  @doc "Normalizes a list of mcpd mount names: trimmed, lowercased, non-empty and deduplicated."
  @spec normalize_mounts([String.t()] | nil) :: [String.t()]
  def normalize_mounts(mounts) when is_list(mounts) do
    mounts
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&normalize_mount/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def normalize_mounts(_other), do: []

  defp normalize_mounts_change(changeset) do
    case Ecto.Changeset.fetch_change(changeset, :mcpd_mounts) do
      {:ok, mounts} ->
        Ecto.Changeset.put_change(changeset, :mcpd_mounts, normalize_mounts(mounts))

      :error ->
        changeset
    end
  end

  defp normalize_autonomy_change(changeset) do
    case Ecto.Changeset.fetch_change(changeset, :autonomy) do
      {:ok, raw} ->
        case Autonomy.validate(raw) do
          {:ok, normalized} ->
            Ecto.Changeset.put_change(changeset, :autonomy, normalized)

          {:error, reason} ->
            Ecto.Changeset.add_error(changeset, :autonomy, reason)
        end

      :error ->
        changeset
    end
  end

  defp trim_optional(nil), do: nil

  defp trim_optional(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  # The effort level must be one the harness takes.
  defp validate_effort(changeset) do
    harness = Ecto.Changeset.get_field(changeset, :harness)
    effort = Ecto.Changeset.get_field(changeset, :effort)

    if harness && effort && Atom.to_string(effort) not in Models.efforts(harness),
      do: Ecto.Changeset.add_error(changeset, :effort, "is not one #{harness} takes"),
      else: changeset
  end

  @doc "The definition fields of a version, as a map."
  @spec definition(t()) :: map()
  def definition(%__MODULE__{} = version), do: Map.take(version, @definition)
end
