defmodule Ontic.Domains.ProfileDomain do
  @moduledoc """
  The domain of one harness profile. A nil domain keeps settings without assigning a domain.
  `account_key` is the account the domain came from (`Ontic.Domains.AccountMarks`), nil until
  a mark made on the profile is given to its account.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [:harness, :profile, :domain, :note, :account_key],
    topics: ["agents", "profiles"]

  @type t :: %__MODULE__{}

  schema "profile_domains" do
    field :harness, Ecto.Enum, values: [:claude, :codex, :antigravity, :grok]
    field :profile, :string
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :disabled, :boolean, default: false
    field :note, :string
    field :account_key, :string
    timestamps()
  end

  @doc """
  The profile-domain table for `seed_set` (defaults to `Ontic.Instances.seed_set/0`).
  Starter installs seed and expose no private profile mappings; Home and Work-only
  installs keep the owner's table. Antigravity's one login is `default` in it, whatever the
  owner's table calls it, and Work on a host that serves work only.
  """
  @spec table(Ontic.Instances.Config.seed_set()) :: [{atom(), String.t(), :work | :personal}]
  def table(seed_set \\ Ontic.Instances.seed_set())
  def table(:starter), do: []

  def table(seed_set) when seed_set in [:home, :work],
    do:
      Ontic.Instances.Config.host().profiles()
      |> Enum.map(&login/1)
      |> Enum.uniq_by(fn {harness, name, _domain} -> {harness, name} end)

  defp login({:antigravity, _name, domain}),
    do: {:antigravity, "default", if(Ontic.Instances.work_default?(), do: :work, else: domain)}

  defp login(login), do: login
end
