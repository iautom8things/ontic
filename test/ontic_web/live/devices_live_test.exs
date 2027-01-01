defmodule OnticWeb.DevicesLiveTest do
  use OnticWeb.ConnCase, async: true

  import Ecto.Query
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Ontic.{Accounts, Repo}
  alias Ontic.Accounts.{Device, Devices, UserToken}

  @moduletag :access
  @moduletag :web_platform
  @moduletag :tmp_dir
  @moduletag spec: ["ontic.access.req.device_list", "ontic.web.shell.req.devices_page"]

  @webkit "AppleWebKit/605.1.15 (KHTML, like Gecko)"
  @mac "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
  @safari @mac <> @webkit <> " Version/26.1 Safari/605.1.15"
  @phone "Mozilla/5.0 (iPhone; CPU iPhone OS 26_1 like Mac OS X) " <>
           @webkit <> " Version/26.1 Mobile/15E148 Safari/604.1"

  setup %{tmp_dir: dir} do
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.get(Ontic.Paths), :state, dir))

    %{
      owner: Ontic.AccountsFixtures.owner_fixture(),
      removed_file: Path.join(dir, "removed-sign-ins.json")
    }
  end

  # As a browser: with its own cookie, which the answers can change.
  defp browser(owner, agent) do
    token = Accounts.generate_user_session_token(owner)

    build_conn()
    |> init_test_session(%{user_token: token})
    |> put_req_header("user-agent", agent)
    |> get("/settings/devices")
  end

  defp again(conn, path \\ "/settings/devices"),
    do: conn |> recycle(["user-agent"]) |> get(path)

  defp token(conn), do: get_session(conn, :user_token)
  defp row(conn), do: Repo.get_by(UserToken, token: UserToken.hash(token(conn)))
  defp device(conn), do: row(conn).device_id
  defp named(name), do: Repo.get_by!(Device, name: name).id

  test "a name comes from what the browser says" do
    for {agent, name} <- [
          {@safari, "Safari on Mac"},
          {@phone, "Safari on iPhone"},
          {@mac <> @webkit, "Ontic app on Mac"},
          {@mac <> "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0 Safari/537.36",
           "Chrome on Mac"},
          {"Mozilla/5.0 (Windows NT 10.0) AppleWebKit/537.36 Chrome/143.0 Safari/537.36 Edg/143.0",
           "Edge on Windows"},
          {"Mozilla/5.0 (X11; Linux x86_64; rv:145.0) Gecko/20100101 Firefox/145.0",
           "Firefox on Linux"},
          {"curl/8.7", "Browser"},
          {nil, "Browser"}
        ],
        do: assert({agent, Device.name(agent)} == {agent, name})
  end

  test "each browser is one row, and the one they sit at stands apart", %{owner: owner} do
    phone = browser(owner, @phone)
    mac = browser(owner, @safari)
    again(mac, "/settings")
    app = browser(owner, @mac <> @webkit)
    assert Repo.aggregate(Device, :count) == 3

    {:ok, view, _html} = live(again(mac))
    assert has_element?(view, "section[aria-labelledby=devices-mine]", "Safari on Mac")
    others = "section[aria-labelledby=devices-others]"

    for name <- ["Safari on iPhone", "Ontic app on Mac"],
        do: assert(has_element?(view, others, name))

    refute has_element?(view, others, "Safari on Mac")
    assert has_element?(view, "#device-" <> device(phone), "Last seen just now")
    assert has_element?(view, "#device-" <> device(mac), "Open now")

    view |> element("#device-rename-" <> device(app)) |> render_click()
    view |> element("#device-form-" <> device(app)) |> render_submit(%{"name" => " Desk "})
    assert has_element?(view, "#device-" <> device(app), "Desk")
    view |> element("#device-rename-" <> device(app)) |> render_click()
    view |> element("#device-form-" <> device(app)) |> render_submit(%{"name" => ""})
    assert has_element?(view, "#device-" <> device(app), "Ontic app on Mac")
  end

  test "Remove signs that one out at once, with its open page, and no other", c do
    phone = browser(c.owner, @phone)
    mac = browser(c.owner, @safari)
    {:ok, there, _html} = live(again(phone))
    {:ok, here, _html} = live(again(mac))
    ref = Process.monitor(there.pid)
    # The browser of a test does not know the message that closes its connection.
    Process.flag(:trap_exit, true)
    id = device(phone)
    hash = row(phone).token
    OnticWeb.Endpoint.subscribe(Devices.topic(id))

    capture_log(fn ->
      here |> element("#device-remove-" <> id) |> render_click()
      assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :draining}}
      assert_receive {:EXIT, _browser, {:function_clause, _}}
    end)

    # A frame of a linked machine hears this.
    assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"}
    refute has_element?(here, "#device-" <> id)
    assert redirected_to(again(phone)) == "/login"
    assert html_response(again(mac), 200)

    assert File.stat!(c.removed_file).mode |> Bitwise.band(0o777) == 0o600
    text = File.read!(c.removed_file)
    assert text =~ Base.encode64(hash)
    refute text =~ Base.encode64(token(phone))
  end

  test "the one they sit at asks first", %{owner: owner} do
    mac = browser(owner, @safari)
    {:ok, view, _html} = live(again(mac))
    assert has_element?(view, "#devices-none", "No other device")
    view |> element("#device-remove-" <> device(mac)) |> render_click()
    view |> element("#device-keep") |> render_click()
    assert row(mac)
    view |> element("#device-remove-" <> device(mac)) |> render_click()
    ref = Process.monitor(view.pid)
    Process.flag(:trap_exit, true)

    capture_log(fn ->
      view |> element("#device-leave") |> render_click()
      assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, :draining}}
      assert_receive {:EXIT, _browser, {:function_clause, _}}
    end)

    refute row(mac)
    assert redirected_to(again(mac)) == "/login"
  end

  test "a browser keeps its row when it swaps its token, and all of its tokens go", c do
    mac = browser(c.owner, @safari)
    id = device(mac)
    Ontic.AccountsFixtures.offset_user_token(token(mac), -8, :day)
    swapped = again(mac)
    refute token(swapped) == token(mac)
    assert device(swapped) == id

    signed_out = swapped |> recycle(["user-agent"]) |> delete("/logout")
    assert redirected_to(signed_out) == "/login"
    refute row(mac) || row(swapped)
    refute Repo.get(Device, id)
  end

  test "signing out says so when the sign-in could not be ended", %{owner: owner} do
    mac = browser(owner, @safari)
    # Over the table lies a view of this connection alone, which reads and refuses each delete.
    sqlite? = Application.fetch_env!(:ontic, :db) == :sqlite
    schema = if sqlite?, do: "main", else: "public"
    view = "CREATE TEMP VIEW users_tokens AS SELECT DISTINCT * FROM #{schema}.users_tokens"
    Repo.query!(view, [], write: true)
    if not sqlite?, do: Repo.query!("DISCARD PLANS")

    log = capture_log(fn -> assert catch_error(Devices.sign_out(token(mac))) end)
    assert log =~ "The list of devices could not be read or written"
    assert row(mac)
  end

  test "when it was seen is written once an hour", %{owner: owner} do
    mac = browser(owner, @safari)
    first = row(mac).last_seen_at
    again(mac)
    assert row(mac).last_seen_at == first
    old = DateTime.add(first, -2, :hour)
    Repo.update_all(from(t in UserToken, where: t.id == ^row(mac).id), set: [last_seen_at: old])
    again(mac)
    assert DateTime.after?(row(mac).last_seen_at, old)
  end

  test "sign-ins from before the list are one row, until their browser comes", %{owner: owner} do
    tokens = for _ <- 1..2, do: Accounts.generate_user_session_token(owner)
    for token <- tokens, do: Ontic.AccountsFixtures.offset_user_token(token, -2, :day)
    mac = browser(owner, @safari)
    {:ok, view, _html} = live(again(mac))
    assert has_element?(view, "#devices-unused", "2 sign-ins")

    conn = build_conn() |> init_test_session(%{user_token: hd(tokens)})
    conn |> put_req_header("user-agent", @phone) |> get("/settings")
    assert has_element?(view, "#device-" <> named("Safari on iPhone"))
    assert has_element?(view, "#devices-unused", "1 sign-in")

    view |> element("#devices-unused-remove") |> render_click()
    refute has_element?(view, "#devices-unused")
    assert Repo.aggregate(UserToken, :count) == 2
  end

  test "a start hashes what an older release wrote, and a restored backup brings no removed one back",
       c do
    raw = :crypto.strong_rand_bytes(32)
    Repo.insert!(%UserToken{token: raw, user_id: c.owner.id})
    phone = browser(c.owner, @phone)
    kept = row(phone)
    gone = Repo.get!(Device, kept.device_id)
    :ok = Devices.remove(gone.id)
    # The backup has both.
    Repo.insert!(gone |> Map.take([:id, :name, :user_id]) |> then(&struct(Device, &1)))
    fields = Map.take(kept, [:token, :hashed, :user_id, :device_id])
    Repo.insert!(struct(UserToken, fields))
    assert html_response(again(phone), 200)

    Devices.settle()
    assert redirected_to(again(phone)) == "/login"
    refute Repo.get(Device, gone.id)
    assert {%{}, %{hashed: true}} = Accounts.get_user_by_session_token(raw)
    Devices.settle()
    assert Accounts.get_user_by_session_token(raw)
  end

  test "without the file of removed ones, or with a broken one, Ontic starts", c do
    mac = browser(c.owner, @safari)
    Logger.put_module_level(Devices, :info)
    on_exit(fn -> Logger.delete_module_level(Devices) end)

    for write <- [
          fn -> :ok end,
          fn -> File.write!(c.removed_file, "{") end,
          fn -> File.mkdir_p!(c.removed_file) end
        ] do
      File.rm(c.removed_file)
      write.()
      assert capture_log(fn -> assert Devices.settle() == :ok end) =~ "no list of removed devices"
      assert row(mac)
    end

    # Remove works all the same.
    capture_log(fn -> assert Devices.remove(device(mac)) == :ok end)
    refute row(mac)
  end

  test "60 days after its last token a device is gone", %{owner: owner} do
    mac = browser(owner, @safari)
    Ontic.AccountsFixtures.offset_user_token(token(mac), -61, :day)
    assert {:ok, [], 0} = Devices.list()
    Devices.settle()
    assert Repo.aggregate(Device, :count) == 0
  end

  test "a capture of a page is no device", %{owner: owner} do
    token = Accounts.generate_user_session_token(owner)
    conn = build_conn() |> init_test_session(%{}) |> OnticWeb.UserAuth.enter(token)
    session = get_session(conn)
    build_conn() |> init_test_session(session) |> get("/settings") |> html_response(200)
    assert Repo.aggregate(Device, :count) == 0
  end
end
