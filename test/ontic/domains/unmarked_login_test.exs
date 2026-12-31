defmodule Ontic.Domains.UnmarkedLoginTest do
  # An agent asks before it starts a personal project on a login that nobody marked.
  use Ontic.DataCase, async: true

  @moduletag :domains
  @moduletag spec: "ontic.domains.req.crossing_caution"

  alias Ontic.{Agents, Projects}
  alias Ontic.Domains.Crossing
  alias Ontic.Runtime.Inbox

  @unmarked {:claude, "contractor"}

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    {:ok, garden} = Projects.create(:owner, %{name: "Garden", slug: "garden", domain: :personal})
    session = Ontic.ToolsHelpers.session!(seeded.pm, %{profile: "personal", domain: :personal})
    {:ok, garden: garden, session: session, seeded: seeded}
  end

  test "a start there is a caution once, and work needs none", c do
    assert Crossing.login(c.session, c.seeded.triage, @unmarked) == nil
    assert caution = Crossing.login(c.session, c.garden, @unmarked)

    assert caution =~
             "Garden is personal and Claude contractor is marked neither work nor personal"

    assert caution =~ "so this may cross between work and personal. Nothing started. Ask"

    {:ok, _} = Inbox.put(c.session.id, %{message_id: "yes", by: :owner, text: "Yes."})
    Crossing.agree(c.session)
    assert Crossing.login(c.session, c.garden, @unmarked) == nil
  end

  test "the login of the caller and one that the project runs on need none", c do
    own = %{c.session | profile: "contractor"}
    assert Crossing.login(own, c.garden, @unmarked) == nil

    {:ok, _} =
      Agents.create(:owner, %{
        slug: "garden-pm",
        name: "Garden PM",
        kind: :chat,
        project_id: c.garden.id,
        harness: :claude,
        model: "opus",
        profile: "contractor",
        permission: :ask
      })

    assert Crossing.login(c.session, c.garden, @unmarked) == nil
  end

  test "a machine for personal alone has nothing to keep apart", c do
    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:personal])
    assert Crossing.login(c.session, c.garden, @unmarked) == nil
  end
end
