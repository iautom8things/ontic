defmodule OnticWeb.LinkedGithubTest do
  # The GitHub accounts of a linked machine: the owner names and signs in one from here. The two
  # machines share this test's own config folder, and the sign-in is a made-up program.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag :tmp_dir
  @moduletag spec: "ontic.platform.github_accounts"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, GithubAccounts, SignIns, SignInsHelpers, TestEnv}
  alias OnticWeb.{LinkedGithub, LinkedSettings}

  setup :register_and_log_in_owner

  setup %{tmp_dir: dir} do
    FleetStub.use_stub!()
    TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :config, dir))
    TestEnv.put(:github_accounts, %{})
    :ok
  end

  defp annex!(answer \\ &LinkedSettings.answer/0) do
    test = self()

    FleetStub.online!("annex", %{"capabilities" => %{"settings" => true}}, fn
      %{method: "GET", request_path: "/peer/v1/operator/settings"} = conn ->
        Req.Test.json(conn, answer.())

      %{method: "POST", request_path: "/peer/v1/operator/settings/github"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        params = Jason.decode!(body)
        send(test, {:sent, params["set"]})

        case LinkedGithub.run(params, nil) do
          {:ok, answer} -> Req.Test.json(conn, answer)
          {:error, errors} -> Req.Test.json(conn, %{errors: errors})
        end

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  test "an account is named and signed in from here", %{conn: conn, tmp_dir: dir} do
    program = SignInsHelpers.put!(dir)
    annex!()
    {:ok, view, _html} = live(conn, ~p"/instances/annex/settings")
    render_async(view)
    assert has_element?(view, "#linked-github-work", "No account")
    view |> element("#linked-github-change") |> render_click()
    render_async(view)

    view |> form("#github-form", github: %{work: "no-token"}) |> render_submit()
    render_async(view)
    render_async(view)
    assert has_element?(view, "#toast-info-text", "The GitHub accounts are saved on annex.")
    assert GithubAccounts.saved(:work) == "no-token"
    assert has_element?(view, "#github-work-state", "no-token is not signed in")

    view |> element("#github-sign-in-start") |> render_click()
    assert_receive {:sent, "sign_in"}
    SignInsHelpers.wait_for(:open)
    # The page looks again every two seconds.
    html = render_async(view, 5_000)
    assert has_element?(view, "#github-code", "AB12-CD34")
    refute html =~ program.wrote

    program.finish.(0)
    SignInsHelpers.wait_for(:done)

    SignInsHelpers.until(fn ->
      has_element?(view, "#github-sign-in", "GitHub took the sign-in")
    end)

    refute has_element?(view, "#github-code")
  end

  test "a name that changed since is not written over", _context do
    :ok = GithubAccounts.save(%{work: "octocat"})
    save = %{"set" => "save", "accounts" => %{"work" => "hubber"}, "was" => %{"work" => nil}}
    assert {:error, %{base: "That changed since." <> _}} = LinkedGithub.run(save, nil)
    assert GithubAccounts.saved(:work) == "octocat"

    assert {:ok, _} = LinkedGithub.run(%{save | "was" => %{"work" => "octocat"}}, nil)
    assert GithubAccounts.saved(:work) == "hubber"
  end

  test "a link for one domain hears of and names only its own account" do
    :ok = GithubAccounts.save(%{work: "octocat", personal: "hubber"})

    assert {:ok, %{"accounts" => [%{"login" => "octocat"}]}} =
             LinkedGithub.run(%{"set" => "look"}, :work)

    assert {:ok, %{"signed_in" => signed_in}} = LinkedGithub.run(%{"set" => "check"}, :work)
    assert Map.keys(signed_in) == ["octocat"]

    save = %{
      "set" => "save",
      "accounts" => %{"personal" => ""},
      "was" => %{"personal" => "hubber"}
    }

    assert {:ok, _} = LinkedGithub.run(save, :work)
    assert GithubAccounts.saved(:personal) == "hubber"
  end

  test "a link that another machine made up is not shown" do
    answer = fn url ->
      %{
        "accounts" => [],
        "sign_in" => %{
          "id" => "1",
          "program" => "github",
          "state" => "open",
          "url" => url,
          "code" => "AB12-CD34"
        }
      }
    end

    assert %{sign_in: %{state: :open}} =
             LinkedGithub.parsed(answer.("https://github.com/login/device"))

    assert %{sign_in: %{state: :failed, url: nil, code: nil}} =
             LinkedGithub.parsed(answer.("https://example.org/login/device"))
  end

  test "a machine on an older Ontic says what it needs, and nothing starts here", %{conn: conn} do
    annex!(fn -> Map.delete(LinkedSettings.answer(), "github") end)
    {:ok, view, _html} = live(conn, ~p"/instances/annex/settings")
    render_async(view)
    assert has_element?(view, "#linked-github-older", "Update Ontic on annex")
    assert SignIns.current() == nil
  end
end
