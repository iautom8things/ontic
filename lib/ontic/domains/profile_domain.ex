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

  alias Ontic.Runtime.Profiles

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

  A host without profiles (`Ontic.Runtime.Profiles.profileless?/0`) has none of the named
  logins of Claude and Codex, so the table has only those it finds there. Their `default` has the
  host's own domain. A host with both domains has no such one, so `default` is unmarked there
  and Settings asks.
  """
  @spec table(Ontic.Instances.Config.seed_set()) :: [{atom(), String.t(), :work | :personal}]
  def table(seed_set \\ Ontic.Instances.seed_set())
  def table(:starter), do: []

  def table(seed_set) when seed_set in [:home, :work] do
    logins = Enum.map(Ontic.Instances.Config.host().profiles(), &login/1)
    logins = if Profiles.profileless?(), do: without_profiles(logins), else: logins
    Enum.uniq_by(logins, fn {harness, name, _domain} -> {harness, name} end)
  end

  defp without_profiles(logins) do
    here = Map.new([:claude, :codex, :antigravity, :grok], &{&1, Profiles.list(&1)})
    kept = Enum.filter(logins, fn {harness, name, _domain} -> name in here[harness] end)

    case Ontic.Instances.local_domains() do
      [domain] -> kept ++ for(harness <- [:claude, :codex], do: {harness, "default", domain})
      _both -> kept
    end
  end

  defp login({:antigravity, _name, domain}),
    do: {:antigravity, "default", if(Ontic.Instances.work_default?(), do: :work, else: domain)}

  defp login(login), do: login
end
