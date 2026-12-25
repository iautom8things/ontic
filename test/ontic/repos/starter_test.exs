defmodule Ontic.Repos.StarterTest do
  use Ontic.DataCase, async: true
  @moduletag :repos

  alias Ontic.{Projects, Repo, Repos, SecretsProbe}
  alias Ontic.Ontology.{Fact, Node}

  @tag spec: "ontic.ontology.req.starter_confirmation"
  test "a kept decision is scanned as stored before its transaction, and a finding writes nothing" do
    {:ok, project} =
      Projects.create(:owner, %{
        name: "Keep #{System.unique_integer([:positive])}",
        domain: :work
      })

    item = %{commit: "abc", file: "README.md", line: 1, text: "We use PostgreSQL."}
    before = {Repo.aggregate(Node, :count), Repo.aggregate(Fact, :count)}

    SecretsProbe.use!(fn _ -> {:found, [%{kind: "token", start: 0, length: 3}]} end)
    assert {:error, :invalid_decision} = Repos.Starter.keep(project, item, "Use a token.")
    assert {Repo.aggregate(Node, :count), Repo.aggregate(Fact, :count)} == before
    assert_received {:scanned, "Use a token.", false}

    SecretsProbe.use!()
    assert {:ok, fact} = Repos.Starter.keep(project, item, " Use PostgreSQL. ")
    assert_received {:scanned, text, false}
    assert fact.value == text
  end
end
