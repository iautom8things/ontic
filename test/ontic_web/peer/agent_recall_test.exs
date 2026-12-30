defmodule OnticWeb.Peer.AgentRecallTest do
  # GET /peer/v1/agent/recall: which project a linked machine's question reads, in
  # which domain, and how little it answers.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Phoenix.ConnTest, except: [get: 3]

  alias Ontic.{FleetStub, Instances, Memory, Projects}
  alias Ontic.Memory.Linked

  setup do
    FleetStub.use_stub!()

    for scope <- [:agent_work, :agent_personal, :operator],
        do: FleetStub.write_key!("annex", "#{scope}", scope)

    link!([:work, :personal])
    u = System.unique_integer([:positive])

    birch = project!(%{name: "Birch #{u}", domain: :work, repo_key: "northwind/birch-#{u}"})
    keep!(birch, "Tarballs go to the north bucket.")
    {:ok, u: u, birch: birch, key: "northwind/birch-#{u}"}
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      Jason.encode!([%{name: "annex", ssh_target: "me@annex", allowed_domains: domains}])
    )

    File.chmod!(path, 0o600)
  end

  defp project!(attrs) do
    {:ok, project} = Projects.create(:owner, attrs)
    project
  end

  defp keep!(project, text, actor \\ :owner) do
    {:ok, %{fact: fact}} = Memory.remember(actor, %{text: text, type: "rule", project: project})
    fact.ref
  end

  defp ask(params, key \\ :agent_work, status \\ 200) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/agent/recall", params)
    |> json_response(status)
  end

  @none %{"answered" => true, "match" => false, "sentences" => [], "ids" => []}
  @question "Where do tarballs go?"

  @tag spec: ["ontic.platform.peer_recall", "ontic.ontology.req.linked_recall"]
  test "a repository finds the project, whatever it is called there", s do
    other = project!(%{name: "Cedar #{s.u}", domain: :work, repo_key: "northwind/cedar-#{s.u}"})
    keep!(other, "Tarballs go to the south bucket.")

    assert %{"answered" => true, "match" => true, "sentences" => [sentence]} =
             ask(%{question: @question, repo: s.key})

    assert sentence =~ "Tarballs go to the north bucket."
    refute sentence =~ "[["
    refute sentence =~ "Not confirmed"

    assert ask(%{question: @question, repo: "northwind/none-#{s.u}"}) == @none
    assert ask(%{question: @question, repo: "/a/folder"}) == @none
    assert ask(%{question: @question}) == @none
    assert ask(%{repo: s.key}) == @none
  end

  @tag spec: "ontic.ontology.req.linked_recall"
  test "a slug counts only when the project here has no repository, and is open", s do
    assert ask(%{question: @question, slug: s.birch.slug}) == @none

    plain = project!(%{name: "Plain #{s.u}", domain: :work})
    keep!(plain, "Tarballs go to the east bucket.")
    assert %{"sentences" => [sentence]} = ask(%{question: @question, slug: plain.slug})
    assert sentence =~ "east bucket"

    {:ok, _} = Projects.archive(:owner, plain)
    assert ask(%{question: @question, slug: plain.slug}) == @none
  end

  @tag spec: ["ontic.platform.peer_recall", "ontic.ontology.req.linked_recall"]
  test "only a project of the key's domain is read, and only a domain the link has", s do
    home = project!(%{name: "Home #{s.u}", domain: :personal, repo_key: "robin/home-#{s.u}"})
    keep!(home, "Tarballs go to the attic.")
    question = %{question: @question, repo: home.repo_key}

    assert ask(question) == @none
    assert %{"sentences" => [_]} = ask(question, :agent_personal)
    assert ask(%{question: @question, repo: s.key}, :agent_personal) == @none

    link!([:work])
    assert %{"error" => _} = ask(question, :agent_personal, 422)
    params = %{"question" => @question, "repo" => home.repo_key}
    assert Linked.answer("annex", :personal, params) == @none
    assert %{"error" => _} = ask(%{question: @question, repo: s.key}, :operator, 403)
  end

  @tag spec: "ontic.ontology.req.linked_recall"
  test "at most three sentences come, only when they fit, and say what is not confirmed", s do
    for n <- 1..5, do: keep!(s.birch, "Lamp #{n} is checked in spring.", {:system, :test})

    assert %{"match" => true, "sentences" => lamps, "ids" => ids} =
             ask(%{question: "Which lamp?", repo: s.key})

    assert length(lamps) == 3

    for {lamp, id} <- Enum.zip_with(lamps, ids, &{&1, &2}),
        do: assert(lamp =~ Ontic.Repo.get!(Ontic.Ontology.Fact, id).ref)

    assert Enum.all?(lamps, &(&1 =~ "Not confirmed."))

    assert ask(%{question: "Who repairs roofs, gutters and tarballs?", repo: s.key}) ==
             %{"answered" => true, "match" => true, "sentences" => [], "ids" => []}
  end

  @tag spec: "ontic.ontology.req.linked_recall"
  test "a search over its time, or one that fails, ends with no answer", s do
    late = %{"answered" => false, "match" => false, "sentences" => [], "ids" => []}
    params = %{"question" => @question, "repo" => s.key}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert Linked.answer("annex", :work, params, budget_ms: 0) == late
      end)

    assert log =~ "it took too long"
    refute log =~ "tarballs"
  end
end
