defmodule OnticWeb.Peer.StudioControllerTest do
  # The experiments here for a linked machine: which ones each link reads.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.studio.linked"

  alias Ontic.Evals.{Experiment, Side, Suite, Task}
  alias Ontic.{Agents, FleetStub, Instances, Projects, Repo}

  @path "/peer/v1/operator/experiments"

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    suite = Repo.insert!(%Suite{name: "Harbor", folder: "harbor", digest: "s"})
    task = Repo.insert!(%Task{suite_id: suite.id, name: "Tide", path: "tide.md", digest: "t"})
    {home, agent} = agent!("Quillfeather", :personal)
    {_work, ours} = agent!("Oakfield", :work)

    {:ok,
     home: home,
     ours: experiment!(task, ours, "Oak first"),
     theirs: experiment!(task, agent, "Feather first"),
     nobodys: experiment!(task, nil, "Loose first")}
  end

  # No two tests give a project the same name, since two that run at once would wait for each other.
  defp agent!(name, domain) do
    name = "#{name} #{System.unique_integer([:positive])}"
    slug = name |> String.downcase() |> String.replace(" ", "-")
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name <> " PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    {project, agent}
  end

  defp experiment!(task, agent, title) do
    experiment =
      Repo.insert!(%Experiment{
        title: title,
        task_id: task.id,
        agent_id: agent && agent.id,
        main_check: "asks first",
        harness: :claude,
        profile: "work",
        status: :done
      })

    for name <- [:today, :changed] do
      Repo.insert!(%Side{
        experiment_id: experiment.id,
        name: name,
        text_path: "#{name}.md",
        text_digest: "#{name}"
      })
    end

    experiment
  end

  defp link!(domains, more \\ %{}) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = Map.merge(%{name: "annex", ssh_target: "me@annex", allowed_domains: domains}, more)
    File.write!(path, Jason.encode!(if(domains, do: [entry], else: [])))
    File.chmod!(path, 0o600)
  end

  defp ask(params, key \\ "operator", method \\ :get, path \\ @path) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, method, path, params)
  end

  defp listed do
    %{"page" => page} = %{page: "index"} |> ask() |> json_response(200)
    page |> Base.decode64!() |> :erlang.binary_to_term([:safe])
  end

  defp ids, do: Enum.sort(Enum.map(listed().experiments, & &1.id))
  defp show(experiment), do: ask(%{page: "show", id: experiment.id}).status

  test "a link with both domains reads every experiment", c do
    link!(["work", "personal"])
    assert ids() == Enum.sort([c.ours.id, c.theirs.id, c.nobodys.id])
    for experiment <- [c.ours, c.theirs, c.nobodys], do: assert(show(experiment) == 200)
    assert ask(%{page: "show", id: "none-such"}).status == 404
    assert ask(%{page: "start", id: c.ours.id}).status == 404
  end

  test "a link for one domain reads those of its agents alone, also with a project opened", c do
    link!(["work"])
    assert ids() == [c.ours.id]
    refute inspect(listed()) =~ ~r/feather|loose/i
    for hidden <- [c.theirs, c.nobodys], do: assert(show(hidden) == 404)
    pair = %{page: "pair", id: c.theirs.id, task: "first", n: 1}
    assert ask(pair).status == 404

    {:ok, _} = Projects.update_autonomy(:owner, c.home, %{"linked_messages" => true})
    assert ids() == [c.ours.id]
    for asked <- [%{pair | page: "show"}, pair], do: assert(ask(asked).status == 404)

    # One of this domain's agent for a project of the other one stays home as well.
    c.ours |> Ecto.Changeset.change(project_id: c.home.id) |> Repo.update!()
    assert ids() == []
  end

  test "a link with no domain and an agent's key read none", c do
    link!(["work", "personal"])
    assert ask(%{page: "index"}, "agent_work").status in [401, 403]
    link!(nil)
    assert ask(%{page: "index"}).status == 403
    assert show(c.ours) == 403
  end

  @tag spec: "ontic.studio.linked_runs"
  test "a run is for the owner's key alone, over a link that sees the whole machine", c do
    page = %{page: "show", id: c.ours.id}
    place = %{id: c.ours.id, ask: "place", name: Instances.name()}
    step = %{id: c.ours.id, ask: "step", step: "stop"}
    link!(["work", "personal"])

    for tap <- [place, step], do: assert(ask(tap, "agent_work", :post).status in [401, 403])

    for domains <- [["work"], ["personal"], nil] do
      link!(domains)
      for tap <- [place, step], do: assert(ask(tap, "operator", :post).status in [403, 404])
    end

    # Such a link does not hear of a login either.
    link!(["work"])
    refute page |> ask() |> json_response(200) |> Map.has_key?("acts")

    link!(["work", "personal"])
    assert %{"acts" => %{"login" => "Claude" <> _}} = page |> ask() |> json_response(200)
    assert Repo.reload!(c.ours).status == :done

    moved = Map.merge(step, %{step: "start", on: "cedar"})
    said = &(&1 |> ask("operator", :post) |> json_response(422) |> Map.fetch!("error"))
    assert said.(moved) == "Its runs go to another machine now. Look at it again."
    assert said.(%{step | step: "drop"}) =~ "Name an experiment"
    assert said.(%{step | id: "none-such"}) == "That is not there any more."
    assert said.(%{}) =~ "Name an experiment"
  end

  @tag spec: "ontic.studio.linked_judges"
  test "judges are for the owner's key alone, over such a link", c do
    page = %{page: "judges", id: c.ours.id, task: "first", n: 1}
    tap = %{id: c.ours.id, ask: "judges", task: "first", n: "1", who: "all", logins: []}
    link!(["work", "personal"])
    assert ask(tap, "agent_work", :post).status in [401, 403]

    for domains <- [["work"], ["personal"], nil] do
      link!(domains)
      assert ask(page).status in [403, 404]
      assert ask(tap, "operator", :post).status in [403, 404]
    end

    # One that sees both domains and does not manage this machine.
    link!(["work", "personal"], %{whole_machine: false})
    assert ask(page).status == 404
    assert ask(tap, "operator", :post).status == 403

    # No run stands there yet, so there is nothing to judge.
    link!(["work", "personal"])
    assert tap |> ask("operator", :post) |> json_response(422)
  end

  @tag spec: "ontic.studio.linked_change"
  test "a change to an agent's text is for the owner's key alone, over such a link", c do
    slug = Repo.get!(Agents.Agent, c.ours.agent_id).slug
    new = %{page: "new", agent: slug}
    folder = Ontic.TestTmp.dir!("studio-link")
    plan = %{agent: slug, ask: "plan", today: "a", text: "b", task: Ecto.UUID.generate()}
    asks = [plan, %{agent: slug, ask: "add_folder", path: folder}]

    link!(["work", "personal"])
    assert ask(new, "agent_work").status in [401, 403]
    for tap <- asks, do: assert(ask(tap, "agent_work", :post).status in [401, 403])

    for domains <- [["work"], ["personal"], nil] do
      link!(domains)
      assert ask(new).status in [403, 404]
      for tap <- asks, do: assert(ask(tap, "operator", :post).status in [403, 404])
    end

    link!(["work", "personal"])
    assert %{"page" => _from} = new |> ask() |> json_response(200)
    said = &(&1 |> ask("operator", :post) |> json_response(422) |> Map.fetch!("error"))
    assert said.(plan) =~ "not on the list any more"
    assert said.(%{plan | agent: "none-such"}) == "That is not there any more."
    assert said.(%{agent: slug, ask: "drop"}) =~ "Name a change"
  end

  @tag spec: "ontic.evals_sweeps.linked"
  test "a sweep is for the owner's key alone, over such a link", c do
    slug = Repo.get!(Agents.Agent, c.ours.agent_id).slug
    save = %{agent: slug, parts: ["x"], folder: "", cron: "0 3 * * *", seen: "v0"}

    both =
      &[ask(%{agent: slug}, &1, :get, @path <> "/sweep"), ask(save, &1, :post, @path <> "/sweep")]

    link!(["work", "personal"])
    for answer <- both.("agent_work"), do: assert(answer.status in [401, 403])

    for domains <- [["work"], ["personal"], nil] do
      link!(domains)
      for answer <- both.("operator"), do: assert(answer.status in [403, 404])
    end

    link!(["work", "personal"])
    [setup, saved] = both.("operator")
    assert %{"slug" => ^slug, "seen" => "v1"} = json_response(setup, 200)
    assert json_response(saved, 422)["error"] =~ "changed since"
    gone = ask(%{agent: "none-such"}, "operator", :get, @path <> "/sweep")
    assert json_response(gone, 422) == %{"error" => "That is not there any more."}
  end
end
