defmodule OnticWeb.InstancesParityTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Repo}
  alias Ontic.Flows.Run

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()

    Ontic.TestEnv.put(
      Ontic.Fleet,
      Keyword.put(Ontic.Env.fetch!(Ontic.Fleet), :local_build, %{
        sha: "99283b6b",
        version: "0.1.0"
      })
    )

    :ok
  end

  defp put_peers!(peers) do
    :ok = Ontic.Fleet.Store.replace(peers)
  end

  defp peer(name, fields) do
    Map.merge(
      %{
        name: name,
        ssh_target: "me@" <> name <> ".tailnet",
        remote_port: 4849,
        ssh_key_path: "~/keys/#{name}.ssh",
        allowed_domains: [:work],
        enabled: true,
        status: :online,
        last_seen_at: DateTime.utc_now(),
        snapshot: %{}
      },
      fields
    )
  end

  @tag spec: "ontic.web.shell.req.fleet_parity"
  test "Machines tab shows local build SHA, per-peer parity lamps, worker/flow counts, View workers links, and rail menu cues",
       %{conn: conn} do
    u = System.unique_integer([:positive])
    host = Ontic.Instances.name()

    # Insert one active local flow so local counts read > 0 flows.
    Repo.insert!(%Run{
      title: "Parity flow #{u}",
      domain: :work,
      mode: :fan_out_join,
      status: :running,
      current_stage: 0
    })

    current_peer = "annex-#{u}"
    behind_peer = "sparebox-#{u}"
    newer_peer = "newbox-#{u}"
    older_peer = "oldbox-#{u}"
    degraded_peer = "minibox-#{u}"

    put_peers!([
      peer(current_peer, %{
        snapshot: %{
          "build" => %{"sha" => "99283b6b", "version" => "0.1.0"},
          "waiting" => [],
          "agents" => [],
          "workers" => [
            %{"state" => "running"},
            %{"state" => "waiting"},
            %{"state" => "idle"},
            %{"state" => "ended"}
          ],
          "flows" => [
            %{
              "id" => "fl-1",
              "title" => "Release audit",
              "mode" => "parallel",
              "status" => "running"
            }
          ]
        }
      }),
      peer(behind_peer, %{
        snapshot: %{
          "build" => %{"sha" => "1a2b3c4d", "version" => "0.1.0"},
          "waiting" => [],
          "agents" => [],
          "workers" => [%{"state" => "running"}],
          "flows" => []
        }
      }),
      peer(newer_peer, %{
        snapshot: %{"build" => %{"sha" => "5e6f7a8b", "version" => "9.0.0"}, "waiting" => []}
      }),
      peer(older_peer, %{
        snapshot: %{
          "waiting" => [],
          "agents" => [],
          "workers" => []
        }
      }),
      peer(degraded_peer, %{
        status: :degraded,
        snapshot: %{}
      })
    ])

    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)

    # Local build SHA, counts, and View workers link.
    assert has_element?(view, "#local-instance #instance-local-build", "Build 99283b6b")
    assert has_element?(view, "#local-instance #instance-local-counts", "1 flow")

    assert has_element?(
             view,
             "#local-instance #instance-local-workers[href='/workers?instance=#{URI.encode(host)}']",
             "View workers"
           )

    # Up-to-date peer: live-ink lamp, 2 workers · 1 flow (excludes idle/ended), View workers link.
    assert has_element?(
             view,
             "#peer-instance-#{current_peer}-parity[data-lamp=live]",
             "Up to date"
           )

    assert has_element?(view, "#peer-instance-#{current_peer}-counts", "2 workers · 1 flow")
    refute has_element?(view, "#peer-instance-#{current_peer}", "workers running")

    assert has_element?(
             view,
             "#peer-instance-#{current_peer}-workers[href='/workers?instance=#{current_peer}']",
             "View workers"
           )

    # Behind peer: turn-ink lamp (never stuck/red!), Behind (<sha>), 1 worker · 0 flows (no duplicate worker running).
    assert has_element?(
             view,
             "#peer-instance-#{behind_peer}-parity[data-lamp=turn]",
             "Behind (1a2b3c4d)"
           )

    refute has_element?(view, "#peer-instance-#{behind_peer}-parity[data-lamp=stuck]")
    assert has_element?(view, "#peer-instance-#{behind_peer}-counts", "1 worker · 0 flows")
    refute has_element?(view, "#peer-instance-#{behind_peer}", "1 worker running")

    # A peer that runs a higher version is not behind. This machine is.
    for id <- [
          "#peer-instance-#{newer_peer}-parity",
          "#rail #instance-menu-peer-#{newer_peer}-parity"
        ] do
      assert has_element?(view, id, "Newer (5e6f7a8b)")
    end

    # Online peer with unknown/missing build shows muted Build unknown cue; degraded/offline peer shows none.
    assert has_element?(
             view,
             "#peer-instance-#{older_peer}-parity[data-parity=unknown]",
             "Build unknown"
           )

    assert has_element?(view, "#peer-instance-#{older_peer}-counts", "0 workers · 0 flows")
    refute has_element?(view, "#peer-instance-#{degraded_peer}-parity")

    # Rail #instance-menu shows compact parity, activity, and local build cue.
    assert has_element?(view, "#rail #instance-menu-local-build", "Build 99283b6b")
    assert has_element?(view, "#rail #instance-menu-peer-#{current_peer}-parity", "Up to date")

    assert has_element?(
             view,
             "#rail #instance-menu-peer-#{current_peer}-activity",
             "2 workers · 1 flow"
           )

    assert has_element?(
             view,
             "#rail #instance-menu-peer-#{behind_peer}-parity",
             "Behind (1a2b3c4d)"
           )

    assert has_element?(
             view,
             "#rail #instance-menu-peer-#{behind_peer}-activity",
             "1 worker · 0 flows"
           )

    assert has_element?(
             view,
             "#rail #instance-menu-peer-#{older_peer}-parity[data-parity=unknown]",
             "Build unknown"
           )

    refute has_element?(view, "#rail #instance-menu-peer-#{degraded_peer}-parity")

    # Opening a peer's sheet shows parity, build SHA, counts, and View workers link.
    view |> element("#peer-instance-#{behind_peer}") |> render_click()

    assert has_element?(
             view,
             "#peer-sheet #peer-sheet-parity[data-lamp=turn]",
             "Behind (1a2b3c4d)"
           )

    assert has_element?(view, "#peer-sheet #peer-sheet-build", "Build 1a2b3c4d")
    assert has_element?(view, "#peer-sheet #peer-sheet-counts", "1 worker · 0 flows")

    assert has_element?(
             view,
             "#peer-sheet #peer-sheet-workers[href='/workers?instance=#{behind_peer}']",
             "View workers"
           )
  end
end
