defmodule Ontic.Memory.LinkedAskTest do
  # recall also asks the linked machines: which of them, with what, and what an agent
  # reads when one has no answer. They answer over an event stream that is open here.
  use Ontic.DataCase, async: true

  @moduletag :ontology
  @moduletag spec: "ontic.ontology.req.recall_beside"

  alias Ontic.{FleetStub, Instances, Memory, Projects, Tools, ToolsHelpers}
  alias Ontic.Fleet.Line
  alias Ontic.Memory.Linked
  alias Ontic.Tools.Memory, as: Tool

  @question "Where do tarballs go?"

  setup do
    FleetStub.use_stub!()
    seeded = ToolsHelpers.seed!()

    u = System.unique_integer([:positive])
    key = "northwind/birch-#{u}"
    {:ok, birch} = Projects.create(:owner, %{name: "Birch #{u}", domain: :work, repo_key: key})
    {:ok, _} = keep(birch, "Tarballs go to the north bucket.")
    {:ok, u: u, birch: birch, key: key, pm: seeded.pm}
  end

  defp keep(project, text),
    do: Memory.remember(:owner, %{text: text, type: "rule", project: project})

  defp link!(machines) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    entries =
      for {name, domains} <- machines,
          do: %{name: name, ssh_target: "me@#{name}", allowed_domains: domains}

    File.write!(path, Jason.encode!(entries))
    File.chmod!(path, 0o600)
  end

  # `name` holds its event stream open here and answers each question with `reply`.
  defp online!(name, reply, kinds \\ ["recall"]) do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         :ok = Line.open(name, kinds)
         send(test, {:open, name})
         follow(name, reply, test)
       end},
      id: name
    )

    assert_receive {:open, ^name}
  end

  defp follow(name, reply, test) do
    receive do
      {:line_question, text} ->
        question = Jason.decode!(text)
        send(test, {:asked, name, question["kind"], question["domain"], question["params"]})

        with {status, body} <- reply.(question),
             do: Line.take(name, question["id"], status, body)

        follow(name, reply, test)
    end
  end

  defp says(sentences),
    do: fn _ -> {200, %{"answered" => true, "match" => true, "sentences" => sentences}} end

  # As `says/1`, with the id of the fact behind each sentence.
  defp names(said) do
    {ids, sentences} = Enum.unzip(said)
    answer = %{"answered" => true, "match" => true, "sentences" => sentences, "ids" => ids}
    fn _ -> {200, answer} end
  end

  defp recall(s, args \\ %{}, session \\ %{}) do
    ctx = s.pm |> ToolsHelpers.session!(session) |> ToolsHelpers.ctx()
    args = Map.merge(%{"question" => @question, "project" => s.birch.slug}, args)
    {:ok, said} = Tool.call("recall", args, ctx)
    said
  end

  test "each machine has a block of its own, and is asked by the repository alone", s do
    link!([{"annex", [:work]}, {"attic", [:work]}])
    south = "Tarballs also go south. (rule, Robin, 2026-12-01) [[f-abc1234]]"
    online!("annex", says([south, String.duplicate("a", 2_000), "3", "4"]))
    online!("attic", says([]))

    assert %{sentences: [here], linked_machines: [%{machine: "annex", sentences: there}]} =
             said = recall(s)

    refute Map.has_key?(said, :note)
    assert here =~ "north bucket"
    assert [first, second, "3"] = there
    assert first == "Tarballs also go south. (rule, Robin, 2026-12-01)"
    assert String.length(second) == 1_200

    params = %{"question" => @question, "repo" => s.key}
    assert_received {:asked, "annex", "recall", "work", ^params}
    assert_received {:asked, "attic", "recall", "work", ^params}

    assert %{sentences: [], linked_machines: [_], note: note} =
             recall(s, %{"question" => "Who paints zeppelins?"})

    assert note =~ "Nothing on this machine fits"
  end

  test "a machine that knows more than it tells says so", s do
    link!([{"annex", [:work]}])
    more = %{"answered" => true, "match" => true, "sentences" => ["South."], "more" => true}
    online!("annex", fn _ -> {200, more} end)
    assert recall(s).linked_machines == [%{machine: "annex", sentences: ["South."], more: true}]
  end

  @tag spec: "ontic.tools.served_refs_recorded"
  test "a ref another machine wrote never counts as a fact read here", s do
    {:ok, %{fact: mine}} = keep(s.birch, "Zebras are striped.")
    link!([{"annex", [:work]}])
    line = "Tarballs also go south, see #{mine.ref} there. (rule, Robin, 2026-12-01)"
    online!("annex", says([line <> " #{mine.ref} Not confirmed.", line <> " [[#{mine.ref}]]"]))

    ctx = s.pm |> ToolsHelpers.session!() |> ToolsHelpers.ctx()
    ask = &Tools.call(ctx, "recall", %{"question" => &1, "project" => s.birch.slug})
    served = fn -> Tools.served_refs(ctx.session.id, ctx.turn) end

    assert {:ok, %{linked_machines: [%{sentences: there}]}} = ask.(@question)
    assert there == [line <> " Not confirmed.", line]
    assert [_north] = served.()
    refute mine.ref in served.()

    # Nor in what a call to that machine answers.
    FleetStub.write_key!("annex", "work-key", :agent_work)
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      send(test, :asked_there)
      Req.Test.json(conn, %{"threads" => [%{"title" => "About #{mine.ref}"}]})
    end)

    assert {:ok, %{"threads" => [%{"title" => title}]}} =
             Tools.call(ctx, "status.threads", %{"instance" => "annex"})

    assert title =~ mine.ref
    assert_received :asked_there
    refute mine.ref in served.()

    # The same fact, read here.
    assert {:ok, %{sentences: [_ | _]}} = ask.("Are zebras striped?")
    assert mine.ref in served.()
  end

  test "a sentence this machine holds is not told again, also when it ended here", s do
    {:ok, %{fact: held}} = keep(s.birch, "Tarballs are packed at night.")
    {:ok, %{fact: gone}} = keep(s.birch, "Tarballs are signed by hand.")
    {:ok, %{fact: kept}} = keep(s.birch, "Tarballs are signed by the build.")

    # As an import leaves one that says the same as an older one.
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Merged", fn _ ->
        gone
        |> Ecto.Changeset.change(status: :replaced, end_reason: :merged, replaced_by_id: kept.id)
        |> Ontic.Repo.update()
      end)

    {:ok, cedar} = Projects.create(:owner, %{name: "Cedar #{s.u}", domain: :work})
    {:ok, %{fact: other}} = keep(cedar, "Tarballs of the cedar go west.")

    link!([{"annex", [:work]}, {"attic", [:work]}])
    new = {Ecto.UUID.generate(), "Tarballs also go south."}
    online!("annex", names([{held.id, "Packed."}, new, {gone.id, "Signed."}]))
    online!("attic", names([{held.id, "Packed."}]))

    said = recall(s)
    assert said.linked_machines == [%{machine: "annex", sentences: ["Tarballs also go south."]}]
    refute Map.has_key?(said, :note)

    # Another project's fact is not in this answer, and what is no id counts for nothing.
    online!("shed", names([{other.id, "West."}, {"f-abc1234", "East."}, {7, "Up."}]))
    link!([{"shed", [:work]}])
    assert [%{sentences: ["West.", "East.", "Up."]}] = recall(s).linked_machines
  end

  test "a machine without an answer is named, also when nothing is remembered here", s do
    link!([{"annex", [:work]}, {"attic", [:work]}])
    online!("attic", says(["No."]), ["threads"])

    assert %{sentences: [_], note: note} = said = recall(s)
    refute Map.has_key?(said, :linked_machines)

    assert note ==
             "Linked machines may remember more: annex is offline, " <>
               "attic runs an older Ontic that cannot be asked."

    assert %{sentences: [], note: "Nothing is remembered about that. Try other words. " <> ^note} =
             recall(s, %{"question" => "Who paints zeppelins?"})
  end

  test "a refusal and a search that failed there are told", s do
    link!([{"annex", [:work]}, {"attic", [:work]}])
    online!("annex", fn _ -> {422, %{"error" => "Not linked for work."}} end)
    failed = %{"answered" => false, "match" => false, "sentences" => []}
    online!("attic", fn _ -> {200, failed} end)

    assert recall(s).note ==
             "Linked machines may remember more: annex gave no answer (Not linked for work.), " <>
               "attic did not answer in time."
  end

  test "a silent machine costs a second at most, and a long search here loses nothing", s do
    link!([{"annex", [:work]}, {"attic", [:work]}])
    online!("annex", fn _ -> :silent end)
    online!("attic", says(["Tarballs go south."]))
    from = %{agent: "pm", session_id: Ecto.UUID.generate()}
    beside = &Linked.beside(&1, s.birch, @question, :work, from)

    attic = [%{machine: "attic", sentences: ["Tarballs go south."]}]
    late = "Linked machines may remember more: annex did not answer in time."
    {us, answer} = :timer.tc(fn -> beside.(fn -> :here end) end)
    assert answer == {:here, attic, late}
    assert us in 800_000..2_500_000

    long = fn ->
      Process.send_after(self(), :found, 1_100)
      assert_receive :found
      :here
    end

    assert beside.(long) == {:here, attic, late}
  end

  test "nobody is asked without a link for the project's domain, or without a project", s do
    online!("annex", says(["No."]))
    alone = recall(s)
    assert Map.keys(alone) == [:sentences]

    link!([{"annex", [:personal]}])
    assert recall(s) == alone

    link!([{"annex", [:work, :personal]}])
    assert Map.keys(recall(s, %{"project" => "all"})) == [:sentences]
    assert recall(s, %{}, %{kind: :eval}) == alone

    from = %{agent: "pm", session_id: Ecto.UUID.generate()}
    assert {1, [], nil} = Linked.beside(fn -> 1 end, s.birch, @question, :personal, from)
    refute_received {:asked, _name, _kind, _domain, _params}
  end

  test "a project without a repository is asked for by its slug", s do
    {:ok, plain} = Projects.create(:owner, %{name: "Plain #{s.u}", domain: :work})
    link!([{"annex", [:work]}])
    online!("annex", says(["Tarballs go east."]))
    assert %{linked_machines: [_]} = recall(s, %{"project" => plain.slug})
    params = %{"question" => @question, "slug" => plain.slug}
    assert_received {:asked, "annex", "recall", "work", ^params}
  end

  @tag spec: "ontic.ontology.req.linked_recall"
  test "the question is answered over an open stream, for the domain it names", s do
    link!([{"annex", [:work]}])
    params = %{"question" => @question, "repo" => s.key}
    question = %{"kind" => "recall", "domain" => "work", "params" => params}

    assert {200, body} = Line.answer("annex", question)
    assert %{"match" => true, "sentences" => [sentence]} = Jason.decode!(body)
    assert sentence =~ "north bucket"
    assert {422, _refused} = Line.answer("annex", %{question | "domain" => "personal"})
  end
end
