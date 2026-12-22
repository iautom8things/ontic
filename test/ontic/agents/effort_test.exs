Code.require_file("../backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.Agents.EffortTest do
  # A definition's effort level (ontic.agents.effort): saved on its
  # version, refused when its harness does not take it, and carried over a
  # harness move only when the new harness takes it. A project thread
  # starts at its PM's effort and keeps its own after that.
  use Ontic.DataCase, async: true

  @moduletag :agents

  alias Ontic.{Agents, BackfillHelper, Threads, ToolsHelpers}
  alias Ontic.Agents.Version

  setup do
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    :ok
  end

  defp agent!(attrs) do
    slug = "effort-#{System.unique_integer([:positive])}"

    {:ok, %{agent: agent, version: version}} =
      Agents.create(
        :owner,
        Map.merge(
          %{
            slug: slug,
            name: "Effort #{slug}",
            kind: :chat,
            harness: :claude,
            model: "opus",
            profile: "personal",
            permission: :ask
          },
          attrs
        )
      )

    {agent, version}
  end

  @tag spec: "ontic.agents.effort"
  @tag spec: "ontic.runtime.session.req.project_threads"
  test "versions and project threads persist valid effort, drop unsupported levels on harness switch, and refuse invalid effort" do
    {agent, version} = agent!(%{effort: "xhigh"})
    assert version.effort == :xhigh

    assert {:error, %Ecto.Changeset{errors: [effort: _]}} =
             Agents.update(:owner, agent, %{harness: :grok, model: "grok-4.7", effort: "max"}, 1)

    assert {:ok, %{version: %Version{harness: :antigravity, effort: :xhigh}}} =
             Agents.update(:owner, agent, %{harness: "antigravity", model: "gemini-4-neon"}, 1)

    assert {:ok, %{version: %Version{harness: :grok, effort: nil}}} =
             Agents.update(:owner, agent, %{harness: :grok, model: "grok-4.7"}, 2)

    %{pm: pm, triage: project} = BackfillHelper.fresh_project!(keep_paths: true)
    {:ok, _} = Agents.update(:owner, pm, %{effort: "high"}, pm.version)

    {:ok, thread} = Threads.create(project, %{}, by: :owner)
    assert thread.effort == :high
    assert {:ok, %{harness: :codex, effort: :high}} = Threads.update(thread, %{harness: :codex})
    {:ok, thread} = Threads.update(thread, %{effort: "max"})
    assert {:ok, %{harness: :grok, effort: nil}} = Threads.update(thread, %{harness: :grok})
  end
end
