defmodule OnticWeb.LinkedSettingsTest do
  # The settings of a linked machine, opened from /settings, and the taps that go there. The
  # linked machine answers with the real settings of this one.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_settings"

  import Phoenix.LiveViewTest

  alias Ontic.{Domains, FleetStub, HostCatalog, Settings}
  alias Ontic.Ops.Capacity.Weight
  alias OnticWeb.LinkedSettings

  @page "/instances/annex/settings"
  @asker "walnut"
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
        Req.Test.json(conn, LinkedSettings.answer(nil, @asker))

      %{method: "POST", request_path: "/peer/v1/operator/settings"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        params = Jason.decode!(body)
        send(test, {:tapped, params})

        case LinkedSettings.run(params) do
          :ok -> Req.Test.json(conn, LinkedSettings.answer(nil, @asker))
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

    {:ok, _row} = Domains.set_profile_disabled(:owner, {:claude, "home"}, false)
    press(view, "#job-small-work-change")
    press(view, "#house-runs-on-claude-acme-input")
    press(view, "#house-save")
    assert_receive {:tapped, %{"set" => "models", "picks" => [pick]}}
    assert %{"domain" => "work", "profile" => "acme", "model" => "haiku"} = pick
    assert has_element?(view, "#job-small-work [data-profile=acme]")
    assert has_element?(view, "#job-small-personal", "Automatic")

    press(view, "#job-small-work-change")
    press(view, "#house-save-both")
    assert_receive {:tapped, %{"picks" => [_, %{"domain" => "personal", "profile" => "home"}]}}
    assert has_element?(view, "#job-small-personal [data-profile=home]")

    press(view, "#job-start-work-change")
    press(view, "#house-runs-on-claude-acme-input")
    press(view, "#house-effort-high-input")
    press(view, "#house-save")
    assert_receive {:tapped, %{"job" => "start", "picks" => [%{"effort" => "high"}]}}
    assert has_element?(view, "#job-start-work [data-profile=acme]")
    assert %{profile: "acme", effort: :high} = Ontic.StartModels.setting(:work).now

    press(view, "#job-ask-personal-change")
    press(view, "#house-runs-on-claude-home-input")
    press(view, "#house-save")
    assert_receive {:tapped, %{"job" => "ask", "picks" => [%{"profile" => "home"}]}}
    assert %{profile: "home"} = Ontic.Cards.Model.setting(:personal).now

    press(view, "#linked-images-change")
    press(view, "#linked-images-off-input")
    press(view, "#linked-images-save")
    assert_receive {:tapped, %{"set" => "images", "mode" => "off"}}
    assert has_element?(view, "#linked-images", "Off")

    press(view, "#linked-weight-beefy")
    assert_receive {:tapped, %{"set" => "weight", "weight" => "beefy"}}
    refute_receive {:tapped, _params}, 20
  end

  test "a login is marked for work or personal after one question", %{conn: conn} do
    annex!()

    Ontic.ToolsHelpers.session!(Ontic.Agents.get("plain"), %{
      harness: :claude,
      profile: "home",
      status: :idle
    })

    view = open(conn)
    row = "#linked-login-#{@home}"
    assert has_element?(view, row <> "-domain [aria-checked=true]", "Personal")

    press(view, row <> "-domain button[aria-checked=false]")
    assert has_element?(view, row <> "-ask", "1 session is open on it and goes on.")
    assert has_element?(view, row <> "-ask", "read work alone")
    view |> element(row <> "-ask button", "Cancel") |> render_click()
    refute has_element?(view, row <> "-ask")
    refute_receive {:tapped, _params}, 20

    press(view, row <> "-domain button[aria-checked=false]")
    press(view, row <> "-mark")
    assert_receive {:tapped, %{"set" => "mark", "profile" => "home", "domain" => "work"}}
    refute_receive {:tapped, _params}, 20
    assert has_element?(view, "#toast-info-text", "Saved on annex.")
    assert has_element?(view, row <> "-domain [aria-checked=true]", "Work")
    refute has_element?(view, row <> "-ask")
    assert Domains.domain_of({:claude, "home"}) == :work
  end

  test "a machine there is unlinked after one question, and Undo takes it back", %{conn: conn} do
    annex!()
    FleetStub.peer!("pine", %{enabled: false})
    # The name of this machine in the list of annex, which is not the one it gives itself.
    refute @asker == Ontic.Instances.name()
    FleetStub.peer!(@asker, %{enabled: false})

    entries =
      for name <- ["pine", @asker],
          do: %{name: name, ssh_target: "x", allowed_domains: ["work"], enabled: false}

    path = Ontic.Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(entries))
    view = open(conn)

    press(view, "#linked-link-#{@asker}-unlink")
    assert has_element?(view, "#linked-link-#{@asker}-ask", "This is the machine you use now.")
    press(view, "#linked-link-pine-unlink")
    refute has_element?(view, "#linked-link-#{@asker}-ask")
    assert has_element?(view, "#linked-link-pine-ask", "pine keeps its own link")
    refute_receive {:tapped, _params}, 20

    press(view, "#linked-link-pine-yes")
    assert_receive {:tapped, %{"set" => "unlink", "name" => "pine", "seen" => "" <> _}}
    assert has_element?(view, "#toast-info-text", "Unlinked pine on annex.")
    refute File.read!(path) =~ "pine"

    render_click(view, "undo-unlink", %{"name" => "pine"})
    render_async(view)
    assert_receive {:tapped, %{"set" => "relink", "name" => "pine"}}
    assert File.read!(path) =~ "pine"

    press(view, "#linked-link-#{@asker}-unlink")
    press(view, "#linked-link-#{@asker}-yes")

    assert has_element?(
             view,
             "#toast-info-text",
             "Unlinked #{@asker} on annex. Link it again there."
           )

    refute has_element?(view, "#toast-info", "Undo")
  end

  test "the messages that wait there have Retry and Cancel here", %{conn: conn} do
    annex!()
    now = DateTime.utc_now()

    message =
      Ontic.Repo.insert!(%Ontic.Fleet.Outbox{
        message_id: Ecto.UUID.generate(),
        sender_session_id: Ontic.ToolsHelpers.session!(Ontic.Agents.get("plain")).id,
        sender_name: "Cedar PM",
        sender_domain: :work,
        target_instance: "pine",
        target_ref: "cedar-pm",
        via: "messages.send",
        body: "Hello",
        last_error: "Pine did not answer.",
        next_attempt_at: DateTime.add(now, 300, :second),
        expires_at: DateTime.add(now, 3600, :second)
      })

    view = open(conn)
    assert has_element?(view, "#outbox-row-#{message.id}", "Cedar PM to cedar-pm")
    press(view, "#outbox-retry-#{message.id}")
    assert_receive {:tapped, %{"set" => "retry"}}
    assert has_element?(view, "#toast-info-text", "Trying again on annex.")
    press(view, "#outbox-cancel-#{message.id}")
    assert_receive {:tapped, %{"set" => "cancel"}}
    assert has_element?(view, "#outbox-row-#{message.id}[data-outbox-status=failed]")
  end

  test "a machine on an older Ontic tells the mark, and says what it needs", %{conn: conn} do
    FleetStub.online!("annex", %{"capabilities" => %{"settings" => true}}, fn conn ->
      Req.Test.json(conn, Map.drop(LinkedSettings.answer(), ["marks", "reach"]))
    end)

    view = open(conn)
    assert has_element?(view, "#linked-login-#{@acme}", "Work")
    refute has_element?(view, "#linked-login-#{@acme}-domain")
    assert has_element?(view, "#linked-marks-older", "Update Ontic on annex")
    assert has_element?(view, "#linked-reach-older", "Update Ontic on annex")
    refute has_element?(view, "#fleet-queue")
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
    press(view, "#job-small-work-change")
    press(view, "#house-runs-on-claude-acme-input")
    press(view, "#linked-images-change")
    press(view, "#linked-images-off-input")

    kept? = fn ->
      for {key, text} <- typed,
          do: assert(has_element?(view, "#limits_#{key}[value='#{text}']"))

      assert has_element?(view, "#linked-login-#{@home}-text[value='Weekend']")
      assert has_element?(view, "#house-runs-on-claude-acme[data-state=checked]")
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
    FleetStub.older!("annex")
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
