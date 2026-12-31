defmodule OnticWeb.InstancesGithubTest do
  # The owner says on /instances which GitHub account reads each domain's
  # repos, against this test's own config folder: what lands in the files, what
  # the PR watcher then uses, and the way to sign in.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag :tmp_dir

  import Phoenix.LiveViewTest

  alias Ontic.{GithubAccounts, PrWatcher, TestEnv}

  setup :register_and_log_in_owner

  alias Ontic.SignInsHelpers

  setup %{tmp_dir: dir} do
    TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :config, dir))
    TestEnv.put(:github_accounts, %{work: "set-up-work"})
    :ok
  end

  @tag spec: "ontic.platform.github_accounts"
  test "a saved account wins at once, and a cleared one goes back", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/instances")
    render_async(view)
    assert view |> element("#instance-github-work") |> render() =~ "set-up-work"
    assert view |> element("#instance-github-personal") |> render() =~ "No account"

    view |> element("#instance-github-change") |> render_click()
    view |> form("#github-form", github: %{work: "-x", personal: "octocat"}) |> render_submit()
    assert render_async(view) =~ "such as octocat"
    refute File.exists?(GithubAccounts.path(:personal))

    view
    |> form("#github-form", github: %{work: "no-token", personal: "octocat"})
    |> render_submit()

    # The save, then what gh says of the accounts.
    render_async(view)
    render_async(view)

    assert File.read!(GithubAccounts.path(:work)) == "no-token\n"
    assert {PrWatcher.account(:work), PrWatcher.account(:personal)} == {"no-token", "octocat"}
    assert view |> element("#instance-github-work") |> render() =~ "no-token"
    assert view |> element("#github-personal-state") |> render() =~ "octocat is signed in"
    assert view |> element("#github-work-state") |> render() =~ "no-token is not signed in"
    assert has_element?(view, "#github-sign-in-start", "Sign in")

    view |> form("#github-form", github: %{work: ""}) |> render_submit()
    render_async(view)
    assert PrWatcher.account(:work) == "set-up-work"
    assert File.read!(GithubAccounts.path(:work) <> ".bak") == "no-token\n"
  end

  @tag spec: "ontic.platform.sign_ins"
  test "the sign-in shows its link and code, and a sheet that opens again shows them too", c do
    program = SignInsHelpers.put!(c.tmp_dir)
    :ok = GithubAccounts.save(%{work: "no-token"})
    {:ok, view, _html} = live(c.conn, ~p"/instances")
    render_async(view)
    view |> element("#instance-github-change") |> render_click()
    render_async(view)
    view |> element("#github-sign-in-start") |> render_click()
    SignInsHelpers.wait_for(:open)
    render_async(view, 5_000)

    view |> element("#github-close") |> render_click()
    refute has_element?(view, "#github-sheet")
    assert program.runs?.()

    html = view |> element("#instance-github-change") |> render_click()
    assert has_element?(view, "#github-code", "AB12-CD34")
    assert has_element?(view, "#github-open[href='https://github.com/login/device']")
    refute html =~ program.wrote

    view |> element("#github-sign-in-cancel") |> render_click()
    SignInsHelpers.until(fn -> not program.runs?.() end)
    render_async(view, 5_000)
    refute has_element?(view, "#github-code")
  end

  @tag spec: "ontic.platform.github_accounts"
  test "an account of a domain this machine does not serve is not used" do
    :ok = GithubAccounts.save(%{personal: "octocat"})
    TestEnv.put(Ontic.Instances.Config, domains: [:work])
    assert GithubAccounts.get(:personal) == nil
  end
end
