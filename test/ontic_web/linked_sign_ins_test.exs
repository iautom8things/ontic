defmodule OnticWeb.LinkedSignInsTest do
  # The sign-in to a login of an agent, on a linked machine and on this one, with made-up programs.
  # The two machines share this test's own folders.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag :tmp_dir
  @moduletag spec: "ontic.platform.sign_ins"

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Ontic.{Domains, FleetStub, HostCatalog, SignIns, SignInsHelpers}
  alias OnticWeb.{InstancesComponents, LinkedSettings, LinkedSignIns}

  setup :register_and_log_in_owner

  setup %{tmp_dir: dir} do
    FleetStub.use_stub!()
    name = "login#{System.unique_integer([:positive])}"
    SignInsHelpers.login!(dir, :claude, name)

    HostCatalog.put_for_test(%{
      installed: %{claude: true, codex: true, antigravity: false, grok: false},
      profiles: %{claude: [name]}
    })

    %{name: name, id: InstancesComponents.profile_key(:claude, name)}
  end

  defp annex!(answer \\ &LinkedSettings.answer/0) do
    test = self()

    FleetStub.online!("annex", %{"capabilities" => %{"settings" => true}}, fn
      %{method: "GET", request_path: "/peer/v1/operator/settings"} = conn ->
        Req.Test.json(conn, answer.())

      %{method: "POST", request_path: "/peer/v1/operator/settings/sign_ins"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        params = Jason.decode!(body)
        send(test, {:sent, params["set"]})

        case LinkedSignIns.run(params) do
          {:ok, answer} -> Req.Test.json(conn, answer)
          {:error, errors} -> Req.Test.json(conn, %{errors: errors})
        end

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp press(view, id) do
    view |> element(id) |> render_click()
    render_async(view)
  end

  defp shows(view, id, text \\ nil) do
    SignInsHelpers.until(fn -> has_element?(view, id, text) end)
  end

  test "a login there is signed in from here, and the code is sent once and gone", c do
    program = SignInsHelpers.put!(c.tmp_dir, :claude, code_ms: 50)
    annex!()
    view = open(c.conn, ~p"/instances/annex/settings")
    press(view, "#linked-login-#{c.id}-sign-in")
    assert has_element?(view, "#sign-in-who", "Profile #{c.name} on annex")
    # Nobody knows when Claude drops the old one, so the page says it before the tap.
    assert has_element?(view, "#sign-in-old-login", "may drop the login that is there at once")
    press(view, "#sign-in-start")
    shows(view, "#sign-in-open[href^='https://claude.ai/']")
    assert has_element?(view, "#sign-in-code-token-0[type=password]")

    log =
      capture_log(fn ->
        send_code(view, "wrong-" <> program.right)
        shows(view, "#sign-in-code-form", "did not take that code")
        assert has_element?(view, "#sign-in-code-token-1[value='']")
        send_code(view, program.right)
        shows(view, "#sign-in-done", "#{c.name} is signed in")
      end)

    # This machine has both domains, and nobody marked the login.
    assert has_element?(view, "#sign-in-counts", "Nothing starts on it")
    state = inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity)
    refute state =~ program.right
    refute state =~ program.wrote
    refute log =~ program.right
    refute render(view) =~ program.wrote
    assert_received {:sent, "code"}
    assert_received {:sent, "code"}
    refute_received {:sent, "code"}
  end

  defp send_code(view, code) do
    shows(view, "#sign-in-code-form")
    view |> form("#sign-in-code-form", sign_in: %{code_token: code}) |> render_submit()
  end

  test "a login is made and signed in on this machine", c do
    SignInsHelpers.put!(c.tmp_dir, :claude)
    SignInsHelpers.manager!(c.tmp_dir, :claude)
    view = open(c.conn, ~p"/instances?tab=profiles")
    view |> element("#add-profile") |> render_click()
    view |> element("#add-profile-sign-in") |> render_click()
    render_async(view)

    view |> form("#sign-in-make", name: "Work 2") |> render_submit()
    assert render_async(view) =~ "Use small letters, digits and dashes"
    view |> form("#sign-in-make", name: "work2") |> render_submit()
    render_async(view)
    assert has_element?(view, "#sign-in-who", "Profile work2")

    # It goes on without the sheet, and any sheet that opens shows it.
    view |> element("#sign-in-close") |> render_click()
    SignInsHelpers.wait_for(:open)
    press(view, "#profile-#{c.id}-sign-in")
    assert has_element?(view, "#sign-in-who", "Profile work2")
    press(view, "#sign-in-cancel")
    assert SignIns.current() == nil
  end

  test "a sign-in that just ended does not take the place of another login", c do
    other = c.name <> "b"
    SignInsHelpers.login!(c.tmp_dir, :claude, other)

    HostCatalog.put_for_test(%{
      installed: %{claude: true, codex: true, antigravity: false, grok: false},
      profiles: %{claude: [c.name, other]}
    })

    program = SignInsHelpers.put!(c.tmp_dir, :claude)
    {:ok, %{id: id}} = SignIns.start(:claude, c.name)
    SignInsHelpers.wait_for(:open)
    :ok = SignIns.send_code(id, fn -> program.right end)
    SignInsHelpers.wait_for(:done)

    annex!()
    view = open(c.conn, ~p"/instances/annex/settings")
    press(view, "#linked-login-#{InstancesComponents.profile_key(:claude, other)}-sign-in")
    assert has_element?(view, "#sign-in-who", "Profile #{other} on annex")
    press(view, "#sign-in-start")
    shows(view, "#sign-in-open")
    assert has_element?(view, "#sign-in-who", "Profile #{other} on annex")
    assert %{profile: ^other} = SignIns.current()
  end

  test "what a login counts as is said once it is signed in", c do
    program = SignInsHelpers.put!(c.tmp_dir, :claude)
    {:ok, %{id: id}} = SignIns.start(:claude, c.name)
    SignInsHelpers.wait_for(:open)
    :ok = SignIns.send_code(id, fn -> program.right end)
    SignInsHelpers.wait_for(:done)
    assert %{"sign_in" => %{"counts_as" => "nothing"}} = LinkedSignIns.answer()

    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work])
    assert %{"sign_in" => %{"counts_as" => "work"}} = LinkedSignIns.answer()
    {:ok, _row} = Domains.set_profile_domain(:owner, {:claude, c.name}, :work)
    assert %{"sign_in" => %{"counts_as" => nil}} = LinkedSignIns.answer()
  end

  test "what is no code is not sent to the program, and no page names a command", c do
    SignInsHelpers.put!(c.tmp_dir, :claude)
    {:ok, %{id: id}} = SignIns.start(:claude, c.name)
    SignInsHelpers.wait_for(:open)

    for code <- ["", "two words", "a\e[2J", String.duplicate("a", 5_000)] do
      params = %{"set" => "code", "id" => id, "code_token" => code}
      assert {:error, %{code: "Paste the code" <> _}} = LinkedSignIns.run(params)
    end

    for params <- [
          %{"set" => "start", "program" => "sh", "profile" => "-c"},
          %{"set" => "start", "program" => "github", "profile" => "x"},
          %{"set" => "start", "program" => "claude", "profile" => "../" <> c.name},
          %{"set" => "make", "program" => "claude", "profile" => "x; y"}
        ] do
      assert {:error, _errors} = LinkedSignIns.run(params)
    end
  end

  test "a machine on an older Ontic says what it needs", c do
    annex!(fn -> Map.delete(LinkedSettings.answer(), "sign_ins") end)
    view = open(c.conn, ~p"/instances/annex/settings")
    assert has_element?(view, "#linked-sign-ins-older", "Update Ontic on annex")
    refute has_element?(view, "#linked-login-#{c.id}-sign-in")
  end
end
