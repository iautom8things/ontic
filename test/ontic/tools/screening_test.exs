defmodule Ontic.Tools.ScreeningTest do
  # Agent text written through B2's tools passes secret-scan before the
  # ledger opens its transaction (A2's screen). A finding stores [redacted]
  # and the answer names the field; a screen with no verdict writes as given,
  # flags the change and says the field was not screened, and a scan cut
  # short twice saves nothing. The fake secret-scan in test/support/bin stands
  # in for the real one.
  use OnticWeb.ConnCase, async: true

  @moduletag :tools

  import Ecto.Query
  import Ontic.ToolsHelpers

  alias Ontic.{Agents, Projects, Repo}
  alias Ontic.Ledger.Change
  alias Ontic.Pending.Item

  @fake_bin Path.expand("../../support/bin", __DIR__)

  @moduletag :capture_log

  setup do
    s = seed!()
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Screen #{u}", slug: "scr-#{u}", domain: :work})

    {:ok, %{agent: target}} =
      Agents.create(:owner, %{
        slug: "scr-pm-#{u}",
        name: "Screen PM #{u}",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "claude-opus-4-6",
        profile: "work",
        permission: :ask
      })

    Map.merge(s, %{target: target, target_project: project})
  end

  defp fake_scan(mode, extra \\ []) do
    use_secrets([impl: Ontic.Secrets.CLI],
      env: [{"PATH", @fake_bin <> ":/usr/bin:/bin"}, {"FAKE_SECRET_SCAN", mode} | extra],
      timeout: 300
    )
  end

  defp last_change(session_id) do
    Repo.one(
      from c in Change, where: c.session_id == ^session_id, order_by: [desc: c.at], limit: 1
    )
  end

  @tag spec: "ontic.visibility.agent_text_screened"
  @tag spec: "ontic.tools.propose_project"
  test "tokens in agents.update instructions and thread.propose_project reason are stored redacted and named",
       ctx do
    token = "ghp_" <> String.duplicate("abcdefghij", 3) <> "abcdef"
    fake_scan("finding", [{"FAKE_SECRET_SCAN_MARKER", token}])
    chief_session = session!(ctx.chief)

    assert {:ok, result} =
             chief_session
             |> bearer!()
             |> call_tool("agents.update", %{
               "agent" => ctx.target.slug,
               "instructions" => "Read the board first, then use " <> token
             })

    assert result["screening"]["redacted"] == ["instructions"]
    refute inspect(result) =~ token
    version = Agents.current_version(Agents.get(ctx.target.slug))
    assert String.ends_with?(version.instructions, "use [redacted]")
    assert "agent_versions.instructions" in last_change(chief_session.id).redacted_fields

    {:ok, thread} = Ontic.Threads.create_standalone(%{}, by: :owner)
    plain_session = session!(Agents.get("plain"), %{thread_id: thread.id})

    assert {:ok, %{"proposal_id" => id}} =
             plain_session
             |> bearer!()
             |> call_tool("thread.propose_project", %{
               "project" => ctx.target_project.slug,
               "reason" => "It needs " <> token
             })

    assert %Item{refs: %{"reason" => "It needs [redacted]", "thread_id" => thread_id}} =
             Repo.get!(Item, id)

    assert thread_id == thread.id
    assert "pending_items.refs" in last_change(plain_session.id).redacted_fields
  end

  @tag spec: "ontic.visibility.agent_text_screened"
  test "a screen that prints a traceback writes the assert and flags the excerpt as unscreened",
       ctx do
    fake_scan("traceback")
    session = session!(ctx.pm)

    assert {:ok, result} =
             session
             |> bearer!()
             |> call_tool("ontology.assert", %{
               "subject_kind" => "person",
               "subject_name" => "Zuri Yale",
               "predicate" => "note",
               "value" => "role: Salesforce poller owner",
               "sources" => [
                 %{
                   "kind" => "manual",
                   "locator" => %{"note" => "standup"},
                   "excerpt" => "Zuri owns the poller"
                 }
               ]
             })

    assert "excerpt" in result["screening"]["unscreened"]
    refute inspect(result) =~ "Zuri owns the poller"
    assert Repo.get_by(Ontic.Ontology.FactSource, excerpt: "Zuri owns the poller")
    assert "fact_sources.excerpt" in last_change(session.id).unscreened_fields
  end

  @tag spec: "ontic.visibility.agent_text_screened"
  test "a screen that never answers, twice, saves nothing and says so", ctx do
    fake_scan("hang")
    session = session!(ctx.chief)

    assert {:tool_error, message} =
             session
             |> bearer!()
             |> call_tool("projects.update", %{
               "project" => ctx.target_project.slug,
               "name" => "Triage ops"
             })

    assert message =~ "Nothing was saved"
    refute message =~ "Triage ops"

    assert Projects.get_by_slug(ctx.target_project.slug, as: :owner).name ==
             ctx.target_project.name

    assert last_change(session.id) == nil
  end
end
