defmodule OnticWeb.CommitAndBuildLinksTest do
  use Ontic.DataCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.{Projects, TestTmp}
  alias Ontic.Repos.Catalog
  alias Ontic.Updates.Nightlies
  alias OnticWeb.{BuildLinks, CommitLinks, Entities, Markdown}
  alias OnticWeb.ThreadLive.RemoteNames

  @moduletag :web_threads

  # A checkout with one commit that origin has and one that nobody pushed.
  setup do
    key = "larkspur/pier-#{System.unique_integer([:positive])}"

    dir =
      TestTmp.board!(TestTmp.dir!("commit-links"),
        beadwork: false,
        root_message: "feat: lay <the> planks"
      )

    pushed = git(dir, ["rev-parse", "HEAD"])
    git(dir, ["update-ref", "refs/remotes/origin/main", pushed])
    TestTmp.board!(dir, beadwork: false, root_message: "wip: not told to anybody")
    {:ok, project} = Projects.create(:owner, %{name: "Pier", domain: :work, repo_key: key})
    Catalog.put_for_test(%{repo_key: key, path: dir})
    %{repo: key, pushed: pushed, own: git(dir, ["rev-parse", "HEAD"]), dir: dir, project: project}
  end

  defp git(dir, args) do
    {out, 0} =
      System.cmd("git", ["-C", dir | args], env: [{"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}])

    String.trim(out)
  end

  defp links(text, repo),
    do: Entities.none() |> Entities.in_repo(repo) |> Entities.resolve_text(text)

  defp prose(text, links) do
    render_component(&OnticWeb.ThreadComponents.message_text/1, id: "m", text: text, links: links)
  end

  @tag spec: "ontic.web.threads.req.commit_links"
  test "only words that can be a commit are asked for" do
    for {text, want} <- [
          {"Merged as 1b91bf14.", ["1b91bf14"]},
          {"See larkspur/pier@1b91bf14 there", ["larkspur/pier@1b91bf14"]},
          {"(0a1b2c3)", ["0a1b2c3"]},
          # A number, a word, a short or a long one, a color and parts of something longer.
          {"1234567 defaced a1b2c3 #1b91bf1 x/1b91bf14 1b91bf14.txt 1b91bf14-2", []},
          {String.duplicate("a1", 21), []},
          {"9f1c2d3e-709b-4f83-aa7f-74ab55f29c21", []}
        ],
        do: assert(CommitLinks.keys(text) == want, text)
  end

  @tag spec: "ontic.web.threads.req.commit_links"
  test "a hash links when the project's checkout has it and origin does too", c do
    short = binary_part(c.pushed, 0, 9)
    keys = [short, c.pushed, c.own, "0a1b2c3d"]
    found = CommitLinks.find(keys, c.repo)
    assert %{name: "feat: lay <the> planks", href: href} = found[short]
    assert href == "https://github.com/#{c.repo}/commit/#{c.pushed}"
    assert found[c.pushed].sha == c.pushed
    assert {found[c.own], found["0a1b2c3d"]} == {nil, nil}

    # The repo is never guessed: none, one with no checkout here, and one not on GitHub.
    for repo <- [nil, "larkspur/elsewhere", "git.example.test/larkspur/pier"],
        do: assert(CommitLinks.find([short], repo) == %{short => nil})
  end

  @tag spec: "ontic.web.threads.req.commit_links"
  test "in a reply it opens GitHub, and what is no known commit reads as it was written", c do
    sha = c.pushed
    text = "It is #{sha}, not `0a1b2c3d` or 0a1b2c3d4e5f6a7b."
    html = prose(text, links(text, c.repo))
    assert html =~ ~s(href="https://github.com/#{c.repo}/commit/#{sha}")
    assert html =~ ~s(title="feat: lay &lt;the&gt; planks">#{binary_part(sha, 0, 8)}<)
    assert html =~ "<code>0a1b2c3d</code>"
    assert html =~ ~s(data-copy="0a1b2c3d4e5f6a7b")

    # One that names its repo needs no checkout. A fence and a heading have no links.
    assert Markdown.to_html("larkspur/pier@0a1b2c3d", entities: %{}) =~
             ~s(href="https://github.com/larkspur/pier/commit/0a1b2c3d")

    for text <- ["## 0a1b2c3d", "```\n0a1b2c3d 0.2.52\n```"],
        do:
          assert(
            for({:commit_ref, _, _, _, _} = p <- Markdown.parts(text, entities: %{}), do: p) == []
          )
  end

  describe "a build" do
    setup do
      file = Path.join(TestTmp.dir!("nightlies"), "nightlies.json")
      Ontic.TestEnv.put(:nightlies_file, file)
      Ontic.NightliesStub.github!()
      {:ok, _builds} = Nightlies.know(["0.2.52"])
      :ok
    end

    @tag spec: "ontic.web.threads.req.build_links"
    test "opens the update page, and any other version is text" do
      text = "Runs 0.2.52, `v0.2.51`, Postgres 16.4.2, 10.0.0.1 and /0.2.52/x."
      assert BuildLinks.keys(text) == ["0.2.52", "0.2.51", "16.4.2"]
      html = prose(text, links(text, nil))
      assert html =~ ~r{href="/updates\?build=0\.2\.52"[^>]*>0\.2\.52<}
      assert html =~ ~r{href="/updates\?build=0\.2\.51"[^>]*>v0\.2\.51<}
      assert html =~ "Postgres 16.4.2, 10.0.0.1"
      assert length(String.split(html, "/updates?build=")) == 3
    end
  end

  @tag spec: "ontic.web.threads.req.linked_refs"
  test "a linked thread gets its commits by name, and builds each address itself", c do
    key = binary_part(c.pushed, 0, 9)

    json = %{
      "kind" => "commit",
      "key" => key,
      "name" => "feat: lay",
      "sha" => c.pushed,
      "repo" => c.repo,
      "domain" => "work"
    }

    read = fn json ->
      [names] = RemoteNames.read([%{"names" => [json]}], "annex")
      names.known
    end

    assert %{{:commit, ^key} => %{href: href, scope: :work}} = read.(json)
    assert href == "https://github.com/#{c.repo}/commit/#{c.pushed}"
    assert read.(%{json | "repo" => "evil.test/x/y"}) == %{}
    assert read.(%{json | "sha" => "0a1b2c3d"}) == %{}
    # A build that this machine has not read about has no page here.
    assert read.(%{"kind" => "build", "key" => "0.2.9999"}) == %{}

    page = %{"type" => "agent", "text" => "Merged as #{c.pushed}", "done" => true}

    told = fn focus ->
      {[entry], _known} = RemoteNames.put([page], focus, %{repo: c.repo})
      entry["names"]
    end

    assert [%{"kind" => :commit, "sha" => sha, "domain" => :work}] = told.(:work)
    assert sha == c.pushed
    assert told.(:personal) == []
  end
end
