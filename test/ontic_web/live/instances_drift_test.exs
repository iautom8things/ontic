defmodule OnticWeb.InstancesDriftTest do
  # Skills and MCP against peers in this test's own fleet store: a reporting
  # peer's Missing on lines, the All or Drift choice and its count, and the
  # head lines for an older release and an offline peer, which never mark a
  # row missing.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.HostCatalog

  setup :register_and_log_in_owner

  @skills [
    %{name: "implement", description: "Build one ticket.", manual?: false, link: nil},
    %{name: "wizard", description: "Walk a person through.", manual?: false, link: nil}
  ]

  @mounts [
    %{name: "jira", profiles: ["claude-work"]},
    %{name: "slack", profiles: nil},
    %{name: "notes", profiles: ["claude-personal"]}
  ]

  setup do
    u = System.unique_integer([:positive])
    HostCatalog.put_for_test(%{skills: @skills, mounts: @mounts})
    %{u: u, annex: "annex-#{u}", old: "old-#{u}", attic: "attic-#{u}", off: "off-#{u}"}
  end

  defp peer(name, fields) do
    Map.merge(
      %{
        name: name,
        ssh_target: "me@" <> name,
        remote_port: 4849,
        ssh_key_path: "/keys/" <> name,
        allowed_domains: [:work],
        enabled: true,
        status: :offline,
        last_seen_at: nil
      },
      fields
    )
  end

  defp fleet!(names) do
    now = DateTime.utc_now()
    seen = DateTime.add(now, -2 * 86_400, :second)

    peers = [
      peer(names.annex, %{
        status: :online,
        last_seen_at: now,
        snapshot: %{"capabilities" => %{"skills" => ["implement"], "mounts" => ["jira"]}}
      }),
      peer(names.old, %{status: :online, last_seen_at: now, snapshot: %{"capabilities" => %{}}}),
      peer(names.attic, %{
        last_seen_at: seen,
        snapshot: %{"capabilities" => %{"skills" => [], "mounts" => []}}
      }),
      peer(names.off, %{enabled: false})
    ]

    :ok = Store.replace(peers)
    peers
  end

  @tag spec: "ontic.web.shell.req.instances_drift"
  test "a reporting peer's gaps read Missing on it; an older or offline peer adds a head line",
       names do
    %{conn: conn, annex: annex, old: old, attic: attic, off: off} = names
    fleet!(names)
    {:ok, view, _html} = live(conn, ~p"/instances?tab=skills")
    render_async(view)

    assert has_element?(view, "#skill-wizard-missing", "Missing on")
    assert has_element?(view, "#skill-wizard-missing [data-instance=#{annex}]")
    refute has_element?(view, "#skill-implement-missing")

    assert has_element?(view, "#skills-drift-note-#{old} [data-instance=#{old}]")
    assert has_element?(view, "#skills-drift-note-#{old}", "does not report skills yet")
    assert has_element?(view, "#skills-drift-note-#{attic}", "last reported")
    refute has_element?(view, "#skills-drift-note-#{off}")
    refute has_element?(view, "[data-instance=#{old}]", "Missing on")
    refute has_element?(view, "[id$=-missing] [data-instance=#{attic}]")

    assert has_element?(view, "#skills-drift-show-all[aria-checked=true]")
    assert has_element?(view, "#skills-drift-count", "1")

    view |> element("#skills-drift-show-drift") |> render_click()
    assert has_element?(view, "#skills-drift-show-drift[aria-checked=true]")
    assert has_element?(view, "#skill-wizard")
    refute has_element?(view, "#skill-implement")

    # The filter holds across tabs; a personal-only mount never drifts on a
    # work-only peer.
    view |> element("#settings-nav-mcp") |> render_click()
    render_async(view)
    assert has_element?(view, "#mount-slack-missing [data-instance=#{annex}]")
    refute has_element?(view, "#mount-jira")
    refute has_element?(view, "#mount-notes")
    assert has_element?(view, "#mcp-drift-count", "1")
    assert has_element?(view, "#mcp-drift-note-#{old}", "does not report its MCP servers")

    view |> element("#mcp-drift-show-all") |> render_click()
    assert has_element?(view, "#mount-jira")
    assert has_element?(view, "#mount-notes")
    refute has_element?(view, "#mount-notes-missing")

    # Going offline clears the Drift filter and shows all rows with an offline note.
    view |> element("#mcp-drift-show-drift") |> render_click()
    :ok = Store.update(annex, &%{&1 | status: :offline})
    send(view.pid, {:fleet_changed, annex, :status})
    refute has_element?(view, "#mcp-drift-show")
    assert has_element?(view, "#mount-jira")
    assert has_element?(view, "#mcp-drift-note-#{annex}", "last reported")
  end

  @tag spec: "ontic.web.shell.req.instances_drift"
  test "a peer's catalog reads reporting, older, offline or off, and only reporting counts",
       names do
    peers = fleet!(names)
    [annex, old, attic, off] = peers

    assert Remote.catalog(annex, :skills) == {:reporting, ["implement"]}
    assert Remote.catalog(old, :mounts) == :older
    assert {:offline, %DateTime{}} = Remote.catalog(attic, :skills)
    assert Remote.catalog(off, :skills) == :off

    domains = Ontic.Domains.snapshot(nil)
    assert Remote.missing(peers, :skills, @skills, domains) == %{"wizard" => [names.annex]}
    assert Remote.missing(peers, :mounts, @mounts, domains) == %{"slack" => [names.annex]}

    assert Ontic.HostCatalog.Mcp.serves?(nil, :personal, domains)
    assert Ontic.HostCatalog.Mcp.serves?(["claude-personal"], :personal, domains)
    refute Ontic.HostCatalog.Mcp.serves?(["claude-personal"], :work, domains)
    # Ontic's own sessions read the domain of the profile they share.
    assert Ontic.HostCatalog.Mcp.serves?(["ontic-work"], :work, domains)
    # An unmapped profile counts as work.
    assert Ontic.HostCatalog.Mcp.serves?(["claude-nobody-#{names.u}"], :work, domains)
    assert Ontic.HostCatalog.Mcp.serves?(["claude-personal"], nil, domains)
  end
end
