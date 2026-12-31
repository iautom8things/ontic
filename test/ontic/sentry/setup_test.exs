defmodule Ontic.Sentry.SetupTest do
  # The watch of a Sentry project from its start to its stop (ontic.sentry.setup). This machine is
  # harbor. Its login is its own, or that of annex, which then is this machine too, over a real
  # link. ridge is another machine that shares the claims board. Sentry and mcpd are made up.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools

  import Ecto.Query, only: [from: 2]
  import Ontic.SentryStub, only: [issue: 3, put!: 1]
  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.{Events, FleetStub, Instances, Projects, SharedBoards}
  alias Ontic.Events.{Outgoing, Source, Subscription, Wish}
  alias Ontic.Fleet.Line
  alias Ontic.Projects.{BoardLinks, LeadPin}
  alias Ontic.Repos.Catalog
  alias Ontic.Sentry.{Claim, Incident, Link, Setup}

  @tenant "sentry.test/northstar"
  @login %{machine: "", provider: "sentry", workspace: @tenant, login: "sentry"}
  @place %{tenant: @tenant, project_id: "1", slug: "checkout-api"}
  @named "checkout-api/production"
  @noon ~U[2026-12-30 12:00:00Z]

  setup do
    FleetStub.use_stub!()
    put_env(Instances.Config, name: "harbor")
    Ontic.TestEnv.put(Events, providers: %{"sentry" => Events.Sentry})
    sentry!([old(1)])
    [account] = Events.Sentry.accounts(:work)
    {:ok, source} = Events.connect("sentry", account, :work)

    [board, claims, ridge] = for name <- ~w(checkout claims ridge), do: board!(name)
    remote = SharedBoards.start!([board, claims, ridge])
    project = project!(board)

    {:ok,
     source: source, project: project, board: board, claims: claims, ridge: ridge, remote: remote}
  end

  # The machines have a folder each for the claims board, with one remote.
  defp board!(name) do
    dir = Ontic.TestTmp.dir!("sentry-" <> name)
    {_, 0} = System.cmd("git", ["init", "-q", dir])
    repo = if name == "ridge", do: "claims", else: name
    url = "git@github.com:acme/#{repo}.git"
    {_, 0} = System.cmd("git", ["-C", dir, "remote", "add", "origin", url])
    dir
  end

  defp project!(board, attrs \\ %{}) do
    n = System.unique_integer([:positive])
    key = "acme/checkout-#{n}"
    fields = %{name: "Checkout #{n}", slug: "checkout-#{n}", domain: :work, repo_key: key}
    {:ok, project} = Projects.create(:owner, Map.merge(fields, attrs))
    if board, do: :ok = Catalog.put_for_test(%{repo_key: key, path: board <> "-repo"})
    if board, do: {:ok, _} = BoardLinks.link(project, board)
    project
  end

  defp sentry!(issues, more \\ []) do
    projects = [%{"id" => "1", "slug" => "checkout-api", "environments" => ["production"]}]
    put!([issues: issues, projects: projects] ++ more)
  end

  defp old(id), do: issue(id, @noon, %{"count" => "9", "userCount" => 4})

  defp new(id, minutes),
    do: issue(id, DateTime.add(@noon, minutes, :minute), %{"count" => "3"})

  defp watch(c, login \\ @login), do: Setup.watch(c.project, login, @named, c.claims)
  defp ridge(c), do: Claim.take(c.ridge, @place, nil, "ridge")
  defp rows, do: Repo.all(from i in Incident, order_by: i.n, select: i.short_id)

  defp said(c) do
    for %{"comments" => comments} <- SharedBoards.tickets(c.remote), x <- comments, do: x["text"]
  end

  defp subscription(link) do
    Repo.one(
      from s in Subscription,
        where: s.target_type == :sentry_link and s.target_id == ^link.id and s.status != :ended
    )
  end

  # The linked machine holds a connection open and answers each question the same.
  defp answers!(name, answer) do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         :ok = Line.open(name, ["events"])
         send(test, :open)
         answer(name, answer |> Jason.encode!() |> Jason.decode!())
       end}
    )

    assert_receive :open
  end

  defp answer(name, body) do
    receive do
      {:line_question, text} -> Line.take(name, Jason.decode!(text)["id"], 200, body)
    end

    answer(name, body)
  end

  describe "a login of this machine" do
    @tag spec: "ontic.sentry.subscribed"
    test "what is there first is the baseline, and what comes then gets a row", c do
      assert {:ok, %{status: :seeding, home_gen: 1, wish_gen: 1} = link} = watch(c)
      assert %{sentry_project_id: "1", environment: "production"} = link
      assert link.board == c.board and link.claims_remote == "github.com/acme/claims"
      assert said(c) == ["ontic-sentry-home: gen=1 machine=harbor"]
      assert {:error, {:held, "harbor", 1}} = ridge(c)

      held = %{"1" => %{"machine" => "harbor", "home_gen" => 1}}
      assert %{places: ^held, principal_id: "7"} = Repo.reload!(c.source)

      assert :ok = Events.read(c.source.id)
      assert %{status: :shadow, baseline_ids: ["1"]} = Repo.reload!(link)
      assert %{status: :active} = subscription(link)
      assert rows() == []

      sentry!([new(2, 60), old(1)])
      assert :ok = Events.read(c.source.id)
      assert :ok = Events.read(c.source.id)
      assert rows() == ["CHECKOUT-2"]
      assert Repo.all(Outgoing) == [] and Repo.all(Wish) == []
      assert {:error, "checkout-api is watched here already."} = watch(c)
    end

    @tag spec: "ontic.sentry.subscribed"
    test "off and on in Services goes on with the baseline there is", c do
      {:ok, link} = watch(c)
      :ok = Events.read(c.source.id)
      :ok = Events.disconnect(c.source.id)
      [account] = Events.Sentry.accounts(:work)
      {:ok, _} = Events.connect("sentry", account, :work)

      sentry!([new(2, 60), old(1)], principal: "8")
      assert :ok = Events.read(c.source.id)
      assert %{principal_id: "8"} = Repo.reload!(c.source)
      assert %{baseline_ids: ["1"], gap_since: %DateTime{}} = Repo.reload!(link)
      assert rows() == ["CHECKOUT-2"]
    end

    @tag spec: "ontic.sentry.subscribed"
    test "an old copy of the database on another machine reads and writes nothing", c do
      {:ok, link} = watch(c)
      :ok = Events.read(c.source.id)
      put_env(Instances.Config, name: "ridge")
      sentry!([new(2, 60), old(1)])
      assert :ok = Events.read(c.source.id)
      assert rows() == []
      assert subscription(link) == nil

      assert %{status: :ended, end_reason: "watch_moved"} =
               Repo.get_by!(Subscription, target_id: link.id)
    end

    @tag spec: "ontic.sentry.subscribed"
    test "a project that becomes personal hears nothing more", c do
      {:ok, link} = watch(c)
      :ok = Events.read(c.source.id)

      {:ok, _} = Projects.update(:owner, c.project, %{domain: :personal})

      sentry!([new(2, 60), old(1)])
      assert :ok = Events.read(c.source.id)
      assert rows() == []
      assert %{status: :paused, end_reason: "domain_changed"} = subscription(link)
    end
  end

  describe "a login of a linked machine" do
    setup do
      File.mkdir_p!(Path.dirname(Instances.peers_path()))
      entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
      File.write!(Instances.peers_path(), Jason.encode!([entry]))
      File.chmod!(Instances.peers_path(), 0o600)
    end

    @tag spec: "ontic.sentry.subscribed"
    test "the same comes over the link, with the numbers of the watch and no text", c do
      FleetStub.loop!("annex")
      assert {:ok, link} = watch(c, %{@login | machine: "annex"})
      there = Repo.get_by!(Source, machine: "annex")
      assert link.source_id == there.id

      assert :ok = Events.read(there.id)
      assert [%{machine: "annex", home_gen: 1, wish_gen: 1, text: false}] = Repo.all(Wish)
      assert :ok = Events.read(c.source.id)
      assert :ok = Events.read(there.id)
      assert %{status: :shadow, baseline_ids: ["1"], last_obs: seen} = Repo.reload!(link)
      assert seen > 0
      assert %{status: :active} = subscription(link)

      sentry!([new(2, 60), old(1)])
      assert :ok = Events.read(c.source.id)
      assert :ok = Events.read(there.id)
      assert rows() == ["CHECKOUT-2"]

      # The next question says what is here, so nothing waits there any more.
      assert :ok = Events.read(there.id)
      assert Repo.all(Outgoing) == []
    end

    @tag spec: "ontic.sentry.setup"
    test "the first watch needs an answer from each machine, and one claims board", c do
      assert {:error, "The first watch needs an answer from every linked machine. annex: " <> _} =
               watch(c)

      answers!("annex", %{logins: [], claims: %{@tenant => "github.com/acme/other"}})

      assert {:error, "annex knows github.com/acme/other as the claims board" <> _} = watch(c)
      assert SharedBoards.tickets(c.remote) == []
    end
  end

  describe "a refusal" do
    @tag spec: "ontic.sentry.setup"
    test "names what is missing, and claims nothing", c do
      refused = fn project, named, claims ->
        assert {:error, why} = Setup.watch(project, @login, named, claims)
        why
      end

      assert refused.(c.project, "billing/production", c.claims) =~ "no project billing"
      assert refused.(c.project, "checkout-api/moon", c.claims) =~ "no environment moon"
      assert refused.(c.project, @named, c.board <> "-none") =~ "has to be a work board"

      personal = project!(nil, %{domain: :personal, repo_key: nil})
      assert refused.(personal, @named, c.claims) =~ "Only a work project"

      put_env(Instances.Config, name: "Robin's laptop")
      assert refused.(c.project, @named, c.claims) =~ "called \"Robin's laptop\""
      put_env(Instances.Config, name: "harbor")

      two = project!(c.board)
      {:ok, _} = BoardLinks.link(two, c.claims)
      assert refused.(two, @named, c.claims) =~ "more than one board"

      pin = %{"number" => 2, "machine" => "ridge"}

      {:ok, _} = LeadPin.learn(c.project, pin, "ridge")

      assert refused.(c.project, @named, c.claims) =~ "ridge leads"

      assert SharedBoards.tickets(c.remote) == []
      assert Repo.all(Link) == []
    end

    @tag spec: "ontic.sentry.setup"
    test "names the machine that keeps the login now", c do
      Repo.update!(Ecto.Changeset.change(c.source, home: "ridge"))
      assert {:error, "ridge keeps this login now" <> _} = watch(c)
      assert Repo.all(Link) == []
      Repo.update!(Ecto.Changeset.change(Repo.reload!(c.source), home: ""))
      assert {:ok, _link} = watch(c)
    end

    @tag spec: "ontic.sentry.setup"
    test "says who watches the place, whatever login and board that machine has", c do
      {:ok, _} = ridge(c)
      assert {:error, "checkout-api is watched on ridge already."} = watch(c)
      assert Repo.all(Link) == []
    end

    @tag spec: "ontic.sentry.setup"
    test "does not come from a setup here that was cut off before its save", c do
      {:ok, _} = Claim.take(c.claims, @place)
      assert {:ok, %{home_gen: 2, status: :seeding}} = watch(c)
      assert {:error, {:held, "harbor", 2}} = ridge(c)
    end

    test "of the reader gives the claim back, so another machine can have it", c do
      places = %{"1" => %{"machine" => "ridge", "home_gen" => 9}}
      Repo.update_all(from(s in Source, where: s.id == ^c.source.id), set: [places: places])
      assert {:error, "ridge watches that project already."} = watch(c)
      assert Repo.all(Link) == [] and Repo.all(Subscription) == []
      assert List.last(said(c)) == "ontic-sentry-withdrawn: gen=1 machine=harbor"
      assert {:ok, %{home_gen: 2}} = ridge(c)
    end
  end

  describe "a stop" do
    @tag spec: "ontic.sentry.setup"
    test "keeps the rows, and starting again opens nothing from the time between", c do
      {:ok, link} = watch(c)
      :ok = Events.read(c.source.id)
      sentry!([new(2, 60), old(1)])
      :ok = Events.read(c.source.id)

      assert {:ok, %{status: :ended, end_reason: "by hand"}} = Setup.stop(link, "by hand")

      assert "ontic-sentry-stopped: gen=1 machine=harbor rows=1 history=" <> _ =
               List.last(said(c))

      assert subscription(link) == nil
      assert {:error, {:moved, "harbor"}} = ridge(c)

      sentry!([new(3, 120), new(2, 60), old(1)])
      assert {:ok, again} = watch(c)
      assert %{home_gen: 2, wish_gen: 2, status: :seeding, ended_at: nil} = again
      assert again.id == link.id
      assert :ok = Events.read(c.source.id)
      assert %{baseline_ids: ["3"], gap_since: %DateTime{}} = Repo.reload!(link)
      assert rows() == ["CHECKOUT-2"]

      sentry!([new(4, 180), new(3, 120), new(2, 60), old(1)])
      assert :ok = Events.read(c.source.id)
      assert rows() == ["CHECKOUT-2", "CHECKOUT-4"]
    end

    @tag spec: "ontic.sentry.setup"
    test "that the board does not hear pauses the watch, and it can start or stop again", c do
      {:ok, link} = watch(c)
      :ok = Events.read(c.source.id)
      SharedBoards.down(c.remote, c.claims)
      assert {:error, "The claims board does not answer: " <> _} = Setup.stop(link, "by hand")
      assert %{status: :paused} = Repo.reload!(link)
      sentry!([new(2, 60), old(1)])
      assert :ok = Events.read(c.source.id)
      assert rows() == []

      SharedBoards.up(c.remote)
      assert {:ok, %{home_gen: 2}} = watch(c)
      assert {:ok, %{status: :ended}} = Setup.stop(link, "by hand")
      assert {:ok, %{status: :ended}} = Setup.stop(link, "by hand")
      assert length(said(c)) == 3
    end

    @tag spec: "ontic.sentry.setup"
    test "leaves a history that no other rows may follow", c do
      {:ok, link} = watch(c)
      :ok = Events.read(c.source.id)
      {:ok, _} = Setup.stop(link, "by hand")
      Repo.update_all(from(l in Link, where: l.id == ^link.id), set: [home_machine: "annex"])
      assert {:error, "harbor watched checkout-api before" <> _} = watch(c)
    end
  end
end
