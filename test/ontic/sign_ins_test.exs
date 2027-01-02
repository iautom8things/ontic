defmodule Ontic.SignInsTest do
  # The sign-in that the owner runs from a page, with made-up programs in the place of gh.
  use ExUnit.Case, async: true

  @moduletag :ops
  @moduletag :tmp_dir
  @moduletag spec: "ontic.platform.sign_ins"

  alias Ontic.{SignIns, SignInsHelpers}

  @link "https://github.com/login/device"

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

  test "the log of a crash has nothing of the call it broke on", %{tmp_dir: dir} do
    SignInsHelpers.put!(dir)
    server = Ontic.Env.get(SignIns, [])[:server]
    held = Ecto.UUID.generate()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {{:function_clause, _stack}, _call} =
                 catch_exit(GenServer.call(server, {:no_such_call, held}))
      end)

    assert log =~ "handle_call/3"
    refute log =~ held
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
      program = SignInsHelpers.put!(dir, url)
      {:ok, _started} = SignIns.start(:github)

      assert %{url: nil, why: "Ontic could not read the link."} = SignInsHelpers.wait_for(:failed)
      SignInsHelpers.until(fn -> not program.runs?.() end)
    end

    refute SignIns.link?(:github, "https://github.com:8443/login")
    refute SignIns.link?(:github, "javascript:alert(1)")
  end

  test "a program that writes no link is ended", %{tmp_dir: dir} do
    program = SignInsHelpers.put!(dir, nil, link_ms: 50)
    {:ok, _started} = SignIns.start(:github)
    assert %{why: "Ontic could not read the link."} = SignInsHelpers.wait_for(:failed)
    SignInsHelpers.until(fn -> not program.runs?.() end)
  end

  test "agents that run gh keep the account they used before", %{tmp_dir: dir} do
    program = SignInsHelpers.put!(dir)
    {:ok, _started} = SignIns.start(:github)
    program.finish.(0)
    assert %{why: nil} = SignInsHelpers.wait_for(:done)
    assert program.active.() == "octocat"

    # The first account of a machine stays the one in use.
    program = SignInsHelpers.put!(dir, @link, active: nil)
    {:ok, _started} = SignIns.start(:github)
    program.finish.(0)
    assert %{why: nil} = SignInsHelpers.wait_for(:done)
    assert program.active.() == "hubber"

    program = SignInsHelpers.put!(dir, @link, switches?: false)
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
