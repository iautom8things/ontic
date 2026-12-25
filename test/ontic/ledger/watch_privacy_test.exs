defmodule Ontic.Ledger.WatchPrivacyTest do
  # The two database rules that keep a personal watch's text out of a work
  # session, whoever writes: a blocked insert is dropped, and moving a profile to
  # Work empties what still waits there.
  use Ontic.DataCase, async: true

  @moduletag :ledger
  @moduletag spec: "ontic.domains.req.grant_parity"

  alias Ontic.{Domains, ToolsHelpers}
  alias Ontic.Runtime.Inbox.Row

  @profile {:codex, "team"}

  setup do
    s = ToolsHelpers.seed!()
    {:ok, _} = Domains.set_profile_domain(:owner, @profile, :work)
    %{session: ToolsHelpers.session!(s.pm, harness: :codex, profile: "team", turn: 0)}
  end

  # Straight to the table, as an older release or a bug would write it.
  defp put(session, attrs) do
    now = DateTime.utc_now()

    row =
      Map.merge(
        %{
          id: Ecto.UUID.generate(version: 7),
          session_id: session.id,
          message_id: "m-#{System.unique_integer([:positive])}",
          by: :peer,
          text: "Private",
          attachments: %{},
          inserted_at: now,
          updated_at: now
        },
        Map.new(attrs)
      )

    {count, _} = Repo.insert_all(Row, [row])
    if count == 1, do: row.id, else: :dropped
  end

  defp stamped(domain), do: [via: "pr.watch", attachments: %{"watch_domain" => domain}]

  defp watch!(table, attrs) do
    now = DateTime.utc_now()
    id = Ecto.UUID.generate(version: 7)
    Repo.insert_all(table, [Map.merge(%{id: id, inserted_at: now, updated_at: now}, attrs)])
    id
  end

  test "a pending message a personal watch may have sent never enters a work session", %{
    session: session
  } do
    assert put(session, stamped("personal")) == :dropped
    # Without the stamp it counts as personal, unless its id names a work watch.
    assert put(session, via: "watches", message_id: "watch-1") == :dropped
    gone = Ecto.UUID.generate()
    assert put(session, via: "watches", message_id: "watch-#{gone}-1") == :dropped
    assert put(session, via: "pr.watch", message_id: "pr-watch-#{gone}-1") == :dropped

    now = DateTime.utc_now()

    for {table, via, prefix, attrs} <- [
          {Ontic.Watches.Watch, "watches", "watch",
           %{target_type: :agent, target_id: "a", kind: :timer, label: "L", next_run_at: now}},
          {Ontic.PrWatcher.Watch, "pr.watch", "pr-watch",
           %{
             target_kind: :agent,
             target_ref: "a",
             repo_slug: "o/r",
             pr_number: 1,
             expires_at: now
           }}
        ],
        {domain, kept?} <- [work: true, personal: false] do
      id = watch!(table, Map.merge(attrs, %{domain: domain, status: :paused}))
      result = put(session, via: via, message_id: "#{prefix}-#{id}-1")
      assert result != :dropped == kept?, "#{via} #{domain}"
      # The id must stand where the watch puts it.
      assert put(session, via: via, message_id: "x#{prefix}-#{id}-1") == :dropped
    end
  end

  test "other messages pass, and a personal profile takes them all", %{session: session} do
    for attrs <- [
          stamped("work"),
          [via: nil],
          [via: nil, by: :agent, attachments: %{"watch_domain" => "personal"}],
          [delivered_at: DateTime.utc_now()] ++ stamped("personal")
        ],
        do: refute(put(session, attrs) == :dropped)

    {:ok, _} = Domains.set_profile_domain(:owner, @profile, :personal)
    refute put(session, stamped("personal")) == :dropped
    refute put(session, via: "watches", message_id: "watch-1") == :dropped
  end

  test "moving a profile to Work empties the personal text that still waits", %{session: session} do
    {:ok, _} = Domains.set_profile_domain(:owner, @profile, :personal)
    pending = put(session, stamped("personal"))
    work = put(session, stamped("work"))
    seen = put(session, [delivered_at: DateTime.utc_now()] ++ stamped("personal"))
    other = ToolsHelpers.session!(ToolsHelpers.seed!().pm, turn: 0)
    {:ok, _} = Domains.set_profile_domain(:owner, {other.harness, other.profile}, :personal)
    elsewhere = put(other, stamped("personal"))

    assert grants() == ["personal", "work"]
    {:ok, _} = Domains.set_profile_domain(:owner, @profile, :work)
    assert grants() == ["work"]

    assert %{text: nil, attachments: %{"skipped" => "domain_revoked"}, delivered_at: %DateTime{}} =
             Repo.get!(Row, pending)

    for id <- [work, seen, elsewhere], do: assert(Repo.get!(Row, id).text == "Private")
  end

  defp grants do
    {harness, profile} = @profile

    Repo.all(
      from g in "profile_grants",
        join: d in "domains",
        on: d.id == g.domain_id,
        join: m in Domains.ProfileDomain,
        on: m.id == g.profile_domain_id,
        where: m.harness == ^harness and m.profile == ^profile and g.active == true,
        order_by: d.slug,
        select: d.slug
    )
  end
end
