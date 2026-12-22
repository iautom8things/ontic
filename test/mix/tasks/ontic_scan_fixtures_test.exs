defmodule Mix.Tasks.Ontic.Scan.FixturesTest do
  use ExUnit.Case, async: true

  @moduletag :lint
  @moduletag :tmp_dir
  alias Mix.Tasks.Ontic.Scan.Fixtures

  @tag spec: "ontic.platform.gates_host_secret_scan"
  test "clean protocol fixtures pass and symlinked roots are refused", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "example"), "Bearer {bearer}")
    assert :ok = Fixtures.run([dir])

    link = Path.join(dir, "linked")
    File.ln_s!(dir, link)
    assert_raise Mix.Error, fn -> Fixtures.run([link]) end
  end

  @tag spec: "ontic.platform.gates_host_secret_scan"
  test "reports hidden and sorted secret findings without leaking raw values", %{tmp_dir: dir} do
    hidden_dir = Path.join(dir, "hidden")
    File.mkdir_p!(hidden_dir)
    token = "ghp_" <> String.duplicate("x", 36)
    File.write!(Path.join(hidden_dir, ".example"), "🔐 Bearer {bearer}\n#{token}")

    hidden_err = assert_raise Mix.Error, fn -> Fixtures.run([hidden_dir]) end
    assert hidden_err.message =~ ".example:2  provider token [redacted]"
    refute hidden_err.message =~ token

    sorted_dir = Path.join(dir, "sorted")
    File.mkdir_p!(sorted_dir)
    File.write!(Path.join(sorted_dir, "0"), ~s({"ONTIC_MCP_TOKEN":"set"}))

    for name <- ["z", "a"],
        do: File.write!(Path.join(sorted_dir, name), ~s({"OTHER_TOKEN":"set"}))

    sorted_err = assert_raise Mix.Error, fn -> Fixtures.run([sorted_dir]) end
    assert sorted_err.message =~ "/a:1  credential"
  end
end
