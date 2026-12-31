defmodule Ontic.SignInsTest do
  # The sign-in that the owner runs from a page, with made-up programs in the place of the real ones.
  use ExUnit.Case, async: true

  @moduletag :ops
  @moduletag :tmp_dir
  @moduletag spec: "ontic.platform.sign_ins"

  alias Ontic.{SignIns, SignInsHelpers}

  # What a test puts in place counts for that test alone.
  setup do: Ontic.TestEnv.mark_async()

  test "the link and the code show, and it is done when the program is", %{tmp_dir: dir} do
    program = SignInsHelpers.put!(dir)
    assert SignIns.current() == nil
    assert {:ok, %{id: id, state: :starting, url: nil}} = SignIns.start(:github)

    assert %{id: ^id, code: "AB12-CD34", url: "https://github.com/login/device"} =
             SignInsHelpers.wait_for(:open)

    # A second tap starts no second one.
    assert {:ok, %{id: ^id}} = SignIns.start(:github)

    program.finish.(0)
    assert %{id: ^id, code: nil, url: nil, why: nil} = done = SignInsHelpers.wait_for(:done)
    refute inspect(done) =~ program.wrote
    :ok = SignIns.cancel(id)
    assert SignIns.current() == done
  end

  test "Cancel ends the program, and one that fails says what to do", %{tmp_dir: dir} do
    program = SignInsHelpers.put!(dir)
    {:ok, %{id: id}} = SignIns.start(:github)
    SignInsHelpers.wait_for(:open)
    assert program.runs?.()
    :ok = SignIns.cancel(id)
    assert SignIns.current() == nil
    SignInsHelpers.until(fn -> not program.runs?.() end)

    {:ok, _again} = SignIns.start(:github)
    SignInsHelpers.wait_for(:open)
    program.finish.(1)
    assert %{why: "GitHub did not sign in." <> _ = why} = SignInsHelpers.wait_for(:failed)
    assert why =~ "gh auth login"
    refute why =~ program.wrote
  end

  test "a link to another place never shows", %{tmp_dir: dir} do
    for url <- ["https://github.com.example.org/login", "http://github.com/login/device"] do
      program = SignInsHelpers.put!(dir, :github, url: url, link_ms: 200)
      {:ok, _started} = SignIns.start(:github)

      assert %{url: nil, why: "Ontic could not read the link."} = SignInsHelpers.wait_for(:failed)
      SignInsHelpers.until(fn -> not program.runs?.() end)
    end

    refute SignIns.link?(:github, "https://github.com:8443/login")
    refute SignIns.link?(:github, "javascript:alert(1)")
  end

  test "a program that writes no link is ended", %{tmp_dir: dir} do
    program = SignInsHelpers.put!(dir, :github, url: nil, link_ms: 50)
    {:ok, _started} = SignIns.start(:github)
    assert %{why: "Ontic could not read the link."} = SignInsHelpers.wait_for(:failed)
    SignInsHelpers.until(fn -> not program.runs?.() end)
  end

  test "each program that shows a code is read, and works on its own login", %{tmp_dir: dir} do
    for {program, code} <- [codex: "AB12-CD345", grok: "AB12-CD34"] do
      SignInsHelpers.login!(dir, program, "acme")
      SignInsHelpers.put!(dir, program)
      assert {:ok, %{profile: "acme", asks_code?: false}} = SignIns.start(program, "acme")
      assert %{code: ^code} = SignInsHelpers.wait_for(:open)
      :ok = SignIns.cancel(SignIns.current().id)
    end

    assert {:error, "That login is not there any more."} = SignIns.start(:codex, "other")
  end

  test "the old login of Codex stays until the new one is there", %{tmp_dir: dir} do
    home = SignInsHelpers.login!(dir, :codex, "acme")
    login = Path.join(home, "auth.json")
    File.write!(login, "old")
    File.write!(Path.join(home, "config.toml"), ~s(model = "made-up"\n))
    assert SignIns.old_login(:codex, "acme") == :stays
    program = SignInsHelpers.put!(dir, :codex)
    rooms = fn -> Path.wildcard(Path.join(home, ".sign-in-*"), match_dot: true) end

    # Cancelled and failed: nothing changed.
    for finish <- [fn -> SignIns.cancel(SignIns.current().id) end, fn -> program.finish.(1) end] do
      {:ok, _started} = SignIns.start(:codex, "acme")
      SignInsHelpers.wait_for(:open)
      assert [room] = rooms.()
      assert Bitwise.band(File.stat!(room).mode, 0o777) == 0o700
      assert File.read!(Path.join(room, "config.toml")) =~ "made-up"
      finish.()
      SignInsHelpers.until(fn -> rooms.() == [] end)
      assert File.read!(login) == "old"
    end

    program.finish.(0)
    {:ok, _started} = SignIns.start(:codex, "acme")
    SignInsHelpers.wait_for(:done)
    assert File.read!(login) == "new\n"
    assert Bitwise.band(File.stat!(login).mode, 0o777) == 0o600
    assert rooms.() == []
    assert File.read!(Path.join(home, "config.toml")) =~ "made-up"

    # In the keyring of the system Ontic can put none in place, so the page says it first.
    File.write!(Path.join(home, "config.toml"), ~s(cli_auth_credentials_store = "keyring"\n))
    assert SignIns.old_login(:codex, "acme") == :goes_first
    assert SignIns.old_login(:claude, "acme") == :may_go
  end

  test "without room for the new login nothing starts and the old one stays", %{tmp_dir: dir} do
    home = SignInsHelpers.login!(dir, :codex, "acme")
    login = Path.join(home, "auth.json")
    File.write!(login, "old")
    program = SignInsHelpers.put!(dir, :codex)
    File.chmod!(home, 0o500)
    on_exit(fn -> File.chmod!(home, 0o700) end)

    assert {:error, "Ontic could not make room" <> _} = SignIns.start(:codex, "acme")
    assert SignIns.current() == nil
    refute program.started?.()
    assert File.read!(login) == "old"
  end

  test "a code from the browser goes to the program, and a wrong one is asked again", c do
    for program <- [:claude, :antigravity] do
      if program == :claude, do: SignInsHelpers.login!(c.tmp_dir, :claude, "default")
      made_up = SignInsHelpers.put!(c.tmp_dir, program, code_ms: 50)
      assert {:ok, %{id: id, asks_code?: true}} = SignIns.start(program, "default")
      assert %{code: nil, url: "https://" <> _} = SignInsHelpers.wait_for(:open)

      :ok = SignIns.send_code(id, fn -> "wrong" end)
      SignInsHelpers.until(fn -> match?(%{state: :open, why: "" <> _}, SignIns.current()) end)

      :ok = SignIns.send_code(id, fn -> made_up.right end)
      done = SignInsHelpers.wait_for(:done)
      refute inspect(done) =~ made_up.right
      assert {:error, "That sign-in is over." <> _} = SignIns.send_code(id, fn -> "late" end)
    end
  end

  test "what the program writes and the code stay out of a crash report", %{tmp_dir: dir} do
    program = SignInsHelpers.put!(dir)
    {:ok, %{id: id}} = SignIns.start(:github)
    SignInsHelpers.wait_for(:open)
    server = Ontic.Env.get(SignIns)[:server]
    refute inspect(:sys.get_status(server), limit: :infinity) =~ program.wrote
    :ok = SignIns.cancel(id)
  end

  test "a new login is made with a plain name by the profile manager", %{tmp_dir: dir} do
    SignInsHelpers.login!(dir, :claude, "acme")
    SignInsHelpers.put!(dir, :claude)
    assert SignIns.makes() == []
    assert {:error, "No profile manager" <> _} = SignIns.make(:claude, "work2")
    SignInsHelpers.manager!(dir, :claude)
    assert SignIns.makes() == [:claude]
    assert {:error, "Use small letters" <> _} = SignIns.make(:claude, "work2; echo")
    assert {:error, "Use small letters" <> _} = SignIns.make(:claude, "--help")
    assert {:error, "A login with that name" <> _} = SignIns.make(:claude, "acme")
    assert :ok = SignIns.make(:claude, "work2")
    assert Ontic.Runtime.Profiles.list(:claude) == ["work2"]
  end

  test "agents that run gh keep the account they used before", %{tmp_dir: dir} do
    program = SignInsHelpers.put!(dir)
    {:ok, _started} = SignIns.start(:github)
    program.finish.(0)
    assert %{why: nil} = SignInsHelpers.wait_for(:done)
    assert program.active.() == "octocat"

    # The first account of a machine stays the one in use.
    program = SignInsHelpers.put!(dir, :github, active: nil)
    {:ok, _started} = SignIns.start(:github)
    program.finish.(0)
    assert %{why: nil} = SignInsHelpers.wait_for(:done)
    assert program.active.() == "hubber"

    program = SignInsHelpers.put!(dir, :github, switches?: false)
    {:ok, _started} = SignIns.start(:github)
    program.finish.(0)
    assert %{why: why} = SignInsHelpers.wait_for(:done)
    assert why =~ "gh now uses hubber"
    assert why =~ "could not switch it back to octocat"
  end

  test "without the program nothing starts" do
    assert {:error, "gh is not installed" <> _} = SignIns.start(:github)
  end
end
