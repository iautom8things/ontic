Code.require_file("../backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.People.AccountsTest do
  # Accounts reach the reads that name people: a Jira backfill chunk
  # observes its authors, a brief names each person's accounts once, the
  # ontology search and facts reads carry them, and ontology.accounts lists
  # a project's accounts with only the people the session may see.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, ctx: 1, put_env: 2]

  alias Ontic.{Backfill, Context, Ledger, Ontology, People, Tools}
  alias Ontic.Backfill.Work
  alias Ontic.BackfillHelper.{FakeExtractor, FakeMcpd}
  alias Ontic.Ontology.Source
  alias Ontic.People.Account

  # An account seen as the author of one source of `project`, linked to
  # `person` when one is given. The link is set directly, as an older link
  # may stand across domains.
  defp account!(project, raw, person) do
    {:ok, {_change, account}} =
      Ledger.transact({:system, :test}, "Observed #{raw}", fn _ ->
        account = People.observe_slack!(raw, ~U[2026-12-01 09:00:00Z])
        locator = %{"channel" => "C0ACCOUNTS", "ts" => "#{System.unique_integer([:positive])}.1"}

        Source.insert_or_get!(%Source{
          kind: :slack_message,
          locator: locator,
          locator_key: Source.locator_key(locator),
          project_id: project.id,
          author_account_id: account.id
        })

        if person,
          do: {:ok, account |> Ecto.Changeset.change(node_id: person.id) |> Repo.update!()},
          else: {:ok, account}
      end)

    account
  end

  defp person!(name, attrs) do
    {:ok, node} = Ontology.create_node(:owner, Map.merge(%{kind: :person, name: name}, attrs))
    node
  end

  @tag spec: "ontic.people.req.author_key_shared"
  @tag spec: "ontic.people.req.jira_and_github_accounts"
  test "a Jira backfill chunk observes each issue's reporter" do
    %{triage: project} = fresh_project!()
    u = System.unique_integer([:positive])
    reporter = "Ana Diaz #{u}"
    put_env(Ontic.Mcpd.Client, impl: FakeMcpd)
    put_env(Backfill, extractor: FakeExtractor)
    put_env(FakeExtractor, test: self(), script: fn _chunk, _ctx -> :ok end)

    put_env(FakeMcpd,
      answer: fn
        "jira_search", _ ->
          {:ok,
           "TRI-#{u} [Open] Task - Move the poller (Zuri Yale, updated 2026-12-01T09:00:00.000+0000)"}

        "jira_get_issue", _ ->
          {:ok, "TRI-#{u}: Move the poller\nReporter: #{reporter}\n"}
      end
    )

    chunk = chunk!(run!(project), :jira, 0, [], target: "project = TRI", status: :pending)
    assert :ok = Work.perform(chunk.id)

    assert %Account{system: :jira_user, id: id} = Repo.get_by!(Account, external_id: reporter)
    assert [%{"id" => "TRI-" <> _, "author_account_id" => ^id}] = Repo.reload!(chunk).items
    assert People.author_key(:jira, reporter) == {:jira_user, reporter}
    assert People.author_key("slack", "zuri") == nil
  end

  describe "the ontology tools" do
    setup do
      s = seed!()
      u = System.unique_integer([:positive])
      zoe = person!("Zoe Quill #{u}", %{project_id: s.triage.id})
      account = account!(s.triage, "U0ZOE#{u}00000000", zoe)
      %{s: s, u: u, zoe: zoe, account: account}
    end

    @tag skip: awaits(:search)
    @tag spec: "ontic.tools.ontology_accounts"
    @tag spec: "ontic.people.req.accounts_read_in_batch"
    test "ontology.accounts, search and facts batch-read accounts with domain visibility",
         %{s: s, u: u, zoe: zoe, account: account} do
      kim = person!("Kim #{u}", %{domain: :personal})
      k = account!(s.triage, "U0KIM#{u}00000000", kim)

      assert People.accounts_by_node([]) == %{}
      assert Enum.map(People.accounts_by_node([zoe.id])[zoe.id], & &1.id) == [account.id]

      as_work =
        Map.new(People.accounts_for_project(s.triage.id, {:agent, :work}), &{&1.account.id, &1})

      assert as_work[account.id].person.id == zoe.id
      assert as_work[k.id].person == nil

      as_owner = Map.new(People.accounts_for_project(s.triage.id, :owner), &{&1.account.id, &1})
      assert as_owner[k.id].person.id == kim.id

      ctx = ctx(session!(s.pm, %{}))
      assert {:ok, %{accounts: accounts}} = Tools.call(ctx, "ontology.accounts", %{})
      listed = Enum.find(accounts, &(&1.external_id == account.external_id))

      assert %{system: "slack_user", is_bot: false, linked_person: linked} = listed
      assert linked == %{id: zoe.id, name: zoe.name}

      lone = ctx(session!(s.pm, %{project_id: nil}))

      assert {:error, "This session has no project, so there are no project accounts to list."} =
               Tools.call(lone, "ontology.accounts", %{})

      handle = %{system: "Slack", id: account.external_id}
      {:ok, %{nodes: nodes}} = Tools.call(ctx, "ontology.search", %{"q" => zoe.name})
      assert %{accounts: [^handle]} = Enum.find(nodes, &(&1.id == zoe.id))

      {:ok, %{node: node}} = Tools.call(ctx, "ontology.facts", %{"node_id" => zoe.id})
      assert node.accounts == [handle]
    end

    @tag spec: "ontic.people.req.brief_names_accounts_once"
    test "a brief names a person's accounts once, on their newest line",
         %{s: s, zoe: zoe, account: account} do
      for value <- ["runs the poller", "reviews the poller"] do
        {:ok, _} =
          Ontology.assert(:owner, %{
            subject_id: zoe.id,
            predicate: "note",
            value: value,
            project_id: s.triage.id
          })
      end

      block = Context.block(s.pm, s.triage, DateTime.utc_now(), domain: :work)
      handles = "(accounts: Slack #{account.external_id})"
      [line] = for l <- String.split(block, "\n"), l =~ handles, do: l

      assert line =~ "reviews the poller"
      assert length(String.split(block, account.external_id)) == 2
    end
  end
end
