defmodule Ontic.Memory.OtherDomainEntryTest do
  # A person or a repository can be known in one domain only. What the other domain
  # says about it, without a project, stays in the domain that said it, wherever an
  # agent reads: here, and over a link that serves work alone.
  use Ontic.DataCase, async: true

  @moduletag :ontology
  @moduletag spec: [
               "ontic.ontology.req.work_sessions_never_read_personal",
               "ontic.ontology.req.personal_fact_own_entry"
             ]

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, session!: 2, ctx: 1]

  alias Ontic.{Context, FleetStub, Instances, Memory, Ontology, Projects, Repo}
  alias Ontic.Context.LinkedBrief
  alias Ontic.Memory.Linked
  alias Ontic.Ontology.Node
  alias Ontic.Tools.Ontology, as: Tool

  @places ~w(recall recall_in_project search get facts neighbors start_list start_without_project linked_recall linked_start)a

  setup :clean_secrets

  setup do
    FleetStub.use_stub!()
    %{chief: chief, pm: pm} = seed!()
    u = System.unique_integer([:positive])
    key = "northwind/birch-#{u}"
    {:ok, birch} = Projects.create(:owner, %{name: "Birch #{u}", domain: :work, repo_key: key})

    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    link = %{name: "annex", ssh_target: "me@annex", allowed_domains: [:work]}
    File.write!(Instances.peers_path(), Jason.encode!([link]))
    File.chmod!(Instances.peers_path(), 0o600)
    peer = FleetStub.peer!("annex", %{status: :online, allowed_domains: [:work]})

    {:ok,
     u: u,
     birch: birch,
     key: key,
     peer: peer,
     work: ctx(session!(pm, %{domain: :work, profile: "work", project_id: nil})),
     personal: ctx(session!(chief, %{domain: :personal, profile: "personal", project_id: nil}))}
  end

  defp entry!(kind, name, domain) do
    {:ok, node} = Ontology.create_node(:owner, %{kind: kind, name: name, domain: domain})
    assert node.domain == domain
    node
  end

  defp say(ctx, subject, text) do
    args = %{"predicate" => "note", "value" => text, "qualifiers" => %{"role" => "rule"}}
    Tool.call("ontology.assert", Map.merge(args, subject), ctx)
  end

  defp link(ctx, from, to) do
    args = %{
      "subject_kind" => from.kind_key,
      "subject_name" => from.name,
      "predicate" => "works_on",
      "object_kind" => to.kind_key,
      "object_name" => to.name
    }

    {:ok, %{fact: fact}} = Tool.call("ontology.assert", args, ctx)
    fact
  end

  # The places where a work agent reads the sentence of the fact `ref`.
  defp seen(s, ref, word) do
    fact = Repo.get_by!(Ontology.Fact, ref: ref)
    question = "Where is the #{word}?"
    now = DateTime.add(DateTime.utc_now(), 60)

    list = fn project ->
      {lines, _} = Context.claims(project, :work, now, %{}, start_list: :in_order)
      lines
    end

    linked = Linked.answer("annex", :work, %{"question" => question, "repo" => s.key})

    tool = fn name, args -> Tool.call("ontology." <> name, args, s.work) end

    answers = %{
      recall: Memory.recall(question, as: {:agent, :work}),
      recall_in_project: Memory.recall(question, as: {:agent, :work}, project: s.birch),
      search: tool.("search", %{"q" => word}),
      get: tool.("get", %{"id" => ref}),
      facts: tool.("facts", %{"node_id" => fact.subject_id}),
      start_list: list.(s.birch),
      start_without_project: list.(nil),
      linked_recall: linked,
      linked_start: LinkedBrief.add("Look.", %{"repo" => s.key}, s.peer, :work)
    }

    for place <- @places,
        answer = answers[place],
        inspect(answer, limit: :infinity, printable_limit: :infinity) =~ word,
        do: place
  end

  defp linked?(s, node, ref) do
    case Tool.call("ontology.neighbors", %{"node_id" => node.id}, s.work) do
      {:ok, %{links: links}} -> Enum.any?(links, &(&1[:ref] == ref))
      {:error, _} -> false
    end
  end

  test "a work fact is read in every place, a personal one on a personal entry in none", s do
    mira = entry!("person", "Mira #{s.u}", :work)
    ticket = entry!("ticket", "crate-#{s.u}", :work)
    {:ok, %{fact: said}} = say(s.work, %{"subject_id" => mira.id}, "The zeppelin is in hall two.")
    assert seen(s, said.ref, "zeppelin") == @places -- [:neighbors]
    assert linked?(s, mira, link(s.work, mira, ticket).ref)

    subject = %{"subject_kind" => "person", "subject_name" => "Known nowhere #{s.u}"}
    {:ok, %{fact: said}} = say(s.personal, subject, "The gramophone is in hall two.")
    assert seen(s, said.ref, "gramophone") == []
  end

  for kind <- ~w(person repo) do
    test "a personal fact on a #{kind} known only at work, by name", s do
      node = entry!(unquote(kind), "Mira #{s.u}", :work)
      subject = %{"subject_kind" => unquote(kind), "subject_name" => node.name}
      {:ok, %{fact: said}} = say(s.personal, subject, "The zeppelin is in the attic.")
      assert seen(s, said.ref, "zeppelin") == []
    end
  end

  test "a personal fact on a person known only at work, by id", s do
    mira = entry!("person", "Mira #{s.u}", :work)

    {:ok, %{fact: said}} =
      say(s.personal, %{"subject_id" => mira.id}, "The zeppelin is in the attic.")

    assert seen(s, said.ref, "zeppelin") == []
  end

  test "the owner's personal fact on a person known only at work", s do
    mira = entry!("person", "Mira #{s.u}", :work)

    {:ok, node} =
      Ontology.create_node(:owner, %{kind: "person", name: mira.name, domain: :personal})

    {:ok, %{fact: said}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "The zeppelin is in the attic."
      })

    assert seen(s, said.ref, "zeppelin") == []
  end

  test "a personal link between two entries known only at work", s do
    mira = entry!("person", "Mira #{s.u}", :work)
    ticket = entry!("ticket", "crate-#{s.u}", :work)
    fact = link(s.personal, mira, ticket)
    seen? = linked?(s, mira, fact.ref)
    refute seen?
  end

  test "the other way round, work can speak of a person known only at home", s do
    home = entry!("person", "Mira #{s.u}", :personal)
    subject = %{"subject_kind" => "person", "subject_name" => home.name}
    assert {:ok, %{fact: said}} = say(s.work, subject, "The zeppelin is in hall two.")
    assert seen(s, said.ref, "zeppelin") == @places -- [:neighbors]
  end

  test "the other way round, a new work entry is a work entry", s do
    entry!("person", "Mira #{s.u}", :personal)

    {:ok, %Node{domain: domain}} =
      Ontology.create_node(:owner, %{kind: "person", name: "Mira #{s.u}", domain: :work})

    assert domain == :work
  end

  test "a personal agent still finds what stands on both entries", s do
    mira = entry!("person", "Mira #{s.u}", :work)
    {:ok, _} = say(s.work, %{"subject_id" => mira.id}, "The zeppelin is in hall two.")
    {:ok, _} = say(s.personal, %{"subject_id" => mira.id}, "The zeppelin is in the attic.")
    {:ok, _} = say(s.personal, %{"subject_id" => mira.id}, "The zeppelin is blue.")

    {_fit, lines} = Memory.recall("Where is the zeppelin?", as: {:agent, :personal})
    assert length(lines) == 3

    # The second personal fact finds the personal entry of the first.
    search = fn ctx ->
      Tool.call("ontology.search", %{"q" => mira.name, "kind" => "person"}, ctx)
    end

    {:ok, %{nodes: both}} = search.(s.personal)
    assert both |> Enum.map(&to_string(&1.domain)) |> Enum.sort() == ["personal", "work"]
    assert {:ok, %{nodes: [%{id: id}], facts: [_]}} = search.(s.work)
    assert id == mira.id
  end

  test "an artifact a personal agent links to a work entry stays personal", s do
    mira = entry!("person", "Mira #{s.u}", :work)

    args = %{
      "subject_id" => mira.id,
      "name" => "Zeppelin plan #{s.u}",
      "url" => "https://example.com/z-#{s.u}"
    }

    {:ok, %{fact: fact, artifact: artifact}} =
      Tool.call("ontology.link_artifact", args, s.personal)

    refute linked?(s, mira, fact.ref)
    assert {:error, _} = Tool.call("ontology.get", %{"id" => artifact.id}, s.work)
  end

  test "a decision without a project never lands on the other domain's of that name", s do
    text = "Zeppelins land in hall two #{s.u}"
    entry!("decision", text, :work)

    {:ok, %{fact: fact}} =
      Memory.remember(:owner, %{text: text, type: "decision", domain: :personal})

    assert Repo.get!(Node, fact.subject_id).domain == :personal
    assert {:error, _} = Tool.call("ontology.get", %{"id" => fact.ref}, s.work)
  end
end
