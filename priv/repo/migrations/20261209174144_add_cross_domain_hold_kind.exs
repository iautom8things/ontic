defmodule Ontic.Repo.Migrations.AddCrossDomainHoldKind do
  # Stage DF1a (ontic.domains.req.cross_domain_notice). An agent message from
  # one domain to the other waits as a cross_domain hold until the owner allows
  # it once, for the sender's session, or denies it.
  use Ecto.Migration

  @old "kind IN ('draft', 'tool', 'ask', 'field_change')"
  @new "kind IN ('draft', 'tool', 'ask', 'field_change', 'cross_domain')"

  def up do
    drop constraint(:holds, :holds_kind)
    create constraint(:holds, :holds_kind, check: @new)
  end

  def down do
    drop constraint(:holds, :holds_kind)
    create constraint(:holds, :holds_kind, check: @old)
  end
end
