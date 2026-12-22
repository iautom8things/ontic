Code.require_file("../backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.People.SlackAuthorsTest do
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers

  alias Ontic.{Backfill, Sources}
  alias Ontic.Backfill.{Candidate, Merge, Work}
  alias Ontic.BackfillHelper.{FakeExtractor, FakeMcpd}
  alias Ontic.Ontology.Source
  alias Ontic.People.Account

  @channel "C07TRIAGE"
  @user_ts "1795883400.000400"
  @bot_ts "1795883401.000500"
  @new_ts "1795883402.000600"

  setup :clean_secrets

  @tag spec: "ontic.people.req.slack_authors_captured"
  @tag spec: "ontic.backfill.chunks_keep_no_text"
  test "Slack authors travel from fetched messages through candidates, merge and refresh" do
    %{triage: project} = seed!()

    approved_sources!(project, [
      %{
        "kind" => "slack",
        "id" => @channel,
        "name" => "#triage",
        "reason" => "Project discussion"
      }
    ])

    put_env(Ontic.Mcpd.Client, impl: FakeMcpd)
    put_env(Backfill, extractor: FakeExtractor)

    messages = [
      {"U0ZURI0001", @user_ts, "Zuri moved the poller"},
      {"B0BOT00001", @bot_ts, "The poller is online"}
    ]

    slack!(messages)

    put_env(FakeExtractor,
      test: self(),
      script: fn chunk, ctx ->
        {:ok, _} =
          FakeExtractor.propose(ctx, %{
            "subject" => "Support triage",
            "subject_kind" => "project",
            "predicate" => "note",
            "value" => "Zuri moved the poller",
            "from" => hd(chunk.items)["id"]
          })

        :ok
      end
    )

    run = run!(project)
    chunk = chunk!(run, :slack, 0, [], target: @channel, status: :pending)
    assert :ok = Work.perform(chunk.id)

    assert %Account{id: user_id, system: :slack_user} =
             Repo.get_by!(Account, external_id: "U0ZURI0001")

    assert %Account{id: bot_id, system: :slack_bot} =
             Repo.get_by!(Account, external_id: "B0BOT00001")

    assert [
             %{"id" => @user_ts, "author_account_id" => ^user_id} = user_item,
             %{"id" => @bot_ts, "author_account_id" => ^bot_id} = bot_item
           ] = Repo.reload!(chunk).items

    for item <- [user_item, bot_item] do
      assert Map.keys(item) |> Enum.sort() == ~w(at author_account_id id locator)
    end

    assert %Candidate{author_account_id: ^user_id} = Repo.get_by!(Candidate, chunk_id: chunk.id)
    assert {:ok, %{created: 1}} = Merge.run(Repo.reload!(run))

    assert %Source{
             author_account_id: ^user_id,
             locator: %{"channel" => @channel, "ts" => @user_ts}
           } =
             Repo.get_by!(Source, kind: :slack_message)

    slack!([{"U0ZURI0001", @new_ts, "The poller is back"} | messages])

    assert {:ok, %{added: [%Source{author_account_id: ^user_id, locator: locator}]}} =
             Sources.refresh(Repo.reload!(project), actor: :owner)

    assert locator == %{"channel" => @channel, "ts" => @new_ts}
  end

  defp slack!(messages) do
    put_env(FakeMcpd,
      test: self(),
      answer: fn "slack_conversations_history", _ -> {:ok, FakeMcpd.slack(messages)} end
    )
  end
end
