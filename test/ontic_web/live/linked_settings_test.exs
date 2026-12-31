defmodule OnticWeb.LinkedSettingsTest do
  # The settings of a linked machine, opened from /settings, and the taps that go there. The
  # linked machine answers with the real settings of this one.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_settings"

  import Phoenix.LiveViewTest

  alias Ontic.{Domains, FleetStub, HostCatalog, Settings}
  alias Ontic.Ops.Capacity.Weight
  alias OnticWeb.LinkedSettings

  @page "/instances/annex/settings"
  @acme OnticWeb.InstancesComponents.profile_key(:claude, "acme")
  @home OnticWeb.InstancesComponents.profile_key(:claude, "home")

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    root = Ontic.TestTmp.dir!("linked-settings-page")
    dir = Path.join(root, "claude-profiles")
    File.mkdir_p!(dir)
    profiles = %{"acme" => %{"config_dir" => root}, "home" => %{"config_dir" => root}}
    File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"profiles" => profiles}))
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)

    HostCatalog.put_for_test(%{
      installed: %{claude: true, codex: true, antigravity: false, grok: false},
      profiles: %{claude: ~w(acme home)}
    })

    {:ok, _row} = Domains.set_profile_domain(:owner, {:claude, "acme"}, :work)
    {:ok, _row} = Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)
    :ok
  end

  defp annex!(can \\ %{"settings" => true}) do
    test = self()

    FleetStub.online!("annex", %{"capabilities" => can}, fn
      %{method: "GET", request_path: "/peer/v1/operator/settings"} = conn ->
        Req.Test.json(conn, LinkedSettings.answer())

      %{method: "POST", request_path: "/peer/v1/operator/settings"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        params = Jason.decode!(body)
        send(test, {:tapped, params})

        case LinkedSettings.run(params) do
          :ok -> Req.Test.json(conn, LinkedSettings.answer())
          {:error, why} -> conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{error: why})
        end

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  defp open(conn, path \\ @page) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp press(view, id) do
    view |> element(id) |> render_click()
    render_async(view)
  end

  test "the machine is picked at the top of Settings, there and back", %{conn: conn} do
    annex!()
    view = open(conn, "/settings")
    view |> element("#settings-machine button", "annex") |> render_click()
    assert_redirect(view, @page)

    view = open(conn)
    assert has_element?(view, "#linked-settings-where", "takes effect on annex")
    assert has_element?(view, "#limits_worker_cap[value='#{Settings.limit(:worker_cap)}']")
    assert has_element?(view, "#settings-machine [aria-checked=true]", "annex")
    view |> element("#settings-machine button[aria-checked=false]") |> render_click()
    assert_redirect(view, "/settings")
  end

  test "each tap goes to that machine once and says so", %{conn: conn} do
    annex!()
    view = open(conn)

    view |> form("#limits", limits: %{worker_cap: "0"}) |> render_submit()
    assert has_element?(view, "#limits [role=alert]")
    view |> form("#limits", limits: %{worker_cap: "3"}) |> render_submit()
    render_async(view)
    assert_receive {:tapped, %{"set" => "limits", "values" => values}}
    assert values == %{"worker_cap" => 3}
    assert has_element?(view, "#toast-info-text", "Saved on annex.")
    assert has_element?(view, "#limits_worker_cap[value='3']")

    press(view, "#linked-program-codex button[aria-checked=false]")
    assert_receive {:tapped, %{"set" => "program", "harness" => "codex", "on" => false}}

    press(view, "#linked-login-#{@home}-switch button[aria-checked=false]")
    assert_receive {:tapped, %{"set" => "login", "profile" => "home", "on" => false}}

    press(view, "#linked-login-#{@home}-edit")
    view |> form("#linked-login-#{@home}-form", note: "Weekend") |> render_submit()
    render_async(view)
    assert_receive {:tapped, %{"set" => "note", "note" => "Weekend"}}
    assert has_element?(view, "#linked-login-#{@home}-note", "Weekend")

    press(view, "#linked-model-change")
    press(view, "#linked-model-login-#{@acme}-input")
    press(view, "#linked-model-save")
    assert_receive {:tapped, %{"set" => "model", "profile" => "acme", "model" => "haiku"}}
    assert has_element?(view, "#linked-model", "acme")

    press(view, "#linked-images-change")
    press(view, "#linked-images-off-input")
    press(view, "#linked-images-save")
    assert_receive {:tapped, %{"set" => "images", "mode" => "off"}}
    assert has_element?(view, "#linked-images", "Off")

    press(view, "#linked-weight-beefy")
    assert_receive {:tapped, %{"set" => "weight", "weight" => "beefy"}}
    refute_receive {:tapped, _params}, 20

    # The domain of a login is told here and has no control.
    assert has_element?(view, "#linked-login-#{@acme}", "Work")
    refute has_element?(view, "[id^=linked-login] [phx-click*=domain]")
  end

  test "a setting that changed there since is not written over", %{conn: conn} do
    annex!()
    view = open(conn)
    {_limits, version} = Settings.limits()
    {:ok, _saved} = Settings.put_limits(:owner, %{"worker_cap" => 5}, version)

    # What they typed stays, with the reason and what stands there now.
    typed = %{worker_cap: "3", helper_cap: "12"}
    view |> form("#limits", limits: typed) |> render_submit()
    render_async(view)
    render_async(view)
    assert has_element?(view, "#limits [role=alert]", "That changed since. Look at it again.")
    assert has_element?(view, "#now-worker_cap", "Changed there since, to 5")
    refute has_element?(view, "#now-helper_cap")
    assert Settings.limit(:worker_cap) == 5
    assert has_element?(view, "#limits_worker_cap[value='3']")
    assert has_element?(view, "#limits_helper_cap[value='12']")

    view |> form("#limits", limits: typed) |> render_submit()
    render_async(view)
    assert {3, 12} == {Settings.limit(:worker_cap), Settings.limit(:helper_cap)}
    refute has_element?(view, "#limits [role=alert]")
    refute has_element?(view, "#now-worker_cap")
  end

  test "what is typed or picked stays while another setting is saved", %{conn: conn} do
    annex!()
    view = open(conn)
    typed = %{worker_cap: "3", helper_cap: "12", council_max: "4"}
    view |> form("#limits", limits: typed) |> render_change()
    press(view, "#linked-login-#{@home}-edit")
    view |> form("#linked-login-#{@home}-form", note: "Weekend") |> render_change()
    press(view, "#linked-model-change")
    press(view, "#linked-model-login-#{@acme}-input")
    press(view, "#linked-images-change")
    press(view, "#linked-images-off-input")

    kept? = fn ->
      for {key, text} <- typed,
          do: assert(has_element?(view, "#limits_#{key}[value='#{text}']"))

      assert has_element?(view, "#linked-login-#{@home}-text[value='Weekend']")
      assert has_element?(view, "#linked-model-login-#{@acme}[data-state=checked]")
      assert has_element?(view, "#linked-images-off[data-state=checked]")
    end

    press(view, "#linked-login-#{@home}-switch button[aria-checked=false]")
    assert_receive {:tapped, %{"set" => "login", "profile" => "home", "on" => false}}
    kept?.()

    # A tap that the machine refuses reads the settings again, and keeps it all too.
    :ok = Weight.save(:light)
    press(view, "#linked-weight-beefy")
    render_async(view)
    assert has_element?(view, "#toast-error-text", "That changed since. Look at it again.")
    kept?.()

    # A note that another page changed meanwhile stands beside what they write.
    {:ok, _row} = Domains.set_profile_note(:owner, {:claude, "home"}, "Mine")
    press(view, "#linked-weight-beefy")
    assert has_element?(view, "#linked-login-#{@home}-now", "Changed there since, to Mine")
    kept?.()

    view |> form("#linked-login-#{@home}-form", note: "Weekend") |> render_submit()
    render_async(view)
    refute has_element?(view, "#linked-login-#{@home}-form")
    assert has_element?(view, "#limits_worker_cap[value='3']")
    assert has_element?(view, "#linked-images-off[data-state=checked]")
  end

  test "an older Ontic and one out of reach say why", %{conn: conn} do
    annex!(%{})
    assert conn |> open() |> has_element?("#linked-settings-away", "annex")

    FleetStub.peer!("annex", %{
      status: :offline,
      snapshot: %{"capabilities" => %{"settings" => true}}
    })

    view = open(conn)
    assert has_element?(view, "#linked-settings-away", "annex")
    assert has_element?(view, "#linked-settings-retry")
    refute has_element?(view, "#limits")
  end

  test "a machine that shows a part of itself is not offered", %{conn: conn} do
    annex!(%{"settings" => false})
    refute conn |> open("/settings") |> has_element?("#settings-machine")
    refute conn |> open("/instances?item=annex") |> has_element?("#peer-sheet-settings")
    view = open(conn)
    text = "The settings of annex are changed on annex."
    assert has_element?(view, "#linked-settings-away", text)
    refute has_element?(view, "#limits")
  end

  test "a page for this machine alone says so while one is linked", %{conn: conn} do
    pages = [{"/look", "#look-this-machine"}, {"/domains", "#domains-this-machine"}]
    for {path, id} <- pages, do: refute(conn |> open(path) |> has_element?(id))
    annex!()
    for {path, id} <- pages, do: assert(conn |> open(path) |> has_element?(id, "This machine"))
    assert conn |> open("/instances?item=annex") |> has_element?("#peer-sheet-settings")
  end
end
