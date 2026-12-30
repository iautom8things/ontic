defmodule OnticWeb.InstancesComponentsTest do
  # The Machines card, the Profiles cards and the mounts list in the states
  # that come from the global mcpd poller and canary cache, drawn from
  # explicit assigns.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias OnticWeb.InstancesComponents

  @host %{
    checked_at: ~U[2026-12-09 12:00:00Z],
    profileless?: false,
    profiles: %{claude: ["personal"]},
    skills: [],
    skills_error: nil,
    mounts: [%{name: "jira", profiles: ["claude-work"]}, %{name: "slack", profiles: nil}],
    mounts_error: nil,
    mcpd_off?: false,
    transcripts: [],
    scanning?: false,
    stalled: nil
  }

  @instance %{name: "homebox", self: true, domains: [:work, :personal]}
  @domains %{project_domain: nil, profiles: %{{:claude, "personal"} => :personal}}

  defp machines(mcpd, host \\ @host) do
    render_component(&InstancesComponents.machines/1, instance: @instance, host: host, mcpd: mcpd)
    |> LazyHTML.from_fragment()
  end

  defp mcp(canaries) do
    render_component(&InstancesComponents.mounts/1,
      host: @host,
      mcpd: :ok,
      pins: %{},
      canaries: canaries,
      domains: @domains,
      harnesses: [:claude, :codex]
    )
    |> LazyHTML.from_fragment()
  end

  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()
  defp has?(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.any?()

  @tag spec: "ontic.web.shell.req.instances_page"
  test "mcpd reads Connected, Switched off, Checking or Unreachable with Diagnose" do
    assert text(machines(:ok), "#instance-mcpd-lamp") =~ "Connected"

    assert text(machines(:ok, %{@host | mcpd_off?: true}), "#instance-mcpd-lamp") =~
             "Switched off"

    assert text(machines(:starting), "#instance-mcpd-lamp") =~ "Checking"

    doc = machines({:failing, "mcpd did not answer."})
    assert text(doc, "#instance-mcpd-lamp-message") =~ "Unreachable. mcpd did not answer."
    assert has?(doc, "#instance-mcpd-lamp-diagnose")
  end

  @tag spec: "ontic.web.shell.req.instances_page"
  test "the canaries read Works with the version, Not checked yet, or what changed" do
    at = DateTime.utc_now()

    doc =
      mcp(%{
        claude: %{harness: :claude, status: :match, version: "2.1.340", differences: [], at: at},
        codex: nil
      })

    assert text(doc, "#canary-claude-lamp") =~ "Works"
    assert text(doc, "#canary-claude") =~ "Version 2.1.340"
    assert text(doc, "#canary-codex-lamp") =~ "Not checked yet"
    assert has?(doc, "#harnesses #harness-claude [data-harness=claude]")
    assert has?(doc, "#harness-claude #canary-claude-lamp")

    doc =
      mcp(%{
        claude: nil,
        codex: %{
          harness: :codex,
          status: :drift,
          version: nil,
          differences: ["initialize lacks models"],
          at: at
        }
      })

    assert text(doc, "#canary-codex-drift-message") =~ "Could not check Codex on this machine."
    refute text(doc, "#canary-codex-drift-message") =~ "initialize lacks models"
    assert has?(doc, "#canary-codex-drift-diagnose")

    doc =
      mcp(%{
        claude: %{
          harness: :claude,
          status: :drift,
          version: "2.1.340",
          differences: ["initialize lacks models"],
          at: at
        },
        codex: nil
      })

    assert text(doc, "#canary-claude-drift-message") =~ "Could not read Claude's reply."
  end
end
