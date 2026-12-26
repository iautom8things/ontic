defmodule Ontic.Bw.AutoSyncTest do
  # async: false -- the waits of all boards live in one :persistent_term
  use Ontic.DataCase, async: false

  @moduletag :bw

  alias Ontic.Bw.AutoSync

  setup do
    shared = board("shared")
    git!(shared, ["update-ref", "refs/remotes/origin/beadwork", commit!(shared)])
    private = board("private")

    Ontic.TestEnv.put(Ontic.Bw, boards: [{shared, :personal}, {private, :personal}])
    on_exit(fn -> :persistent_term.erase(AutoSync) end)
    %{shared: shared}
  end

  test "syncs only the boards that were shared before", %{shared: shared} do
    assert :ok = AutoSync.run(0, answer({:ok, ""}))
    assert synced() == [shared]
  end

  test "waits longer after each failure and starts over after a success", %{shared: shared} do
    offline = answer({:error, "offline"})

    AutoSync.run(0, offline)
    assert synced() == [shared]

    for {early, due} <- [{599, 600}, {1799, 1800}, {4199, 4200}, {7799, 7800}, {11_399, 11_400}] do
      AutoSync.run(early, offline)
      assert synced() == []
      AutoSync.run(due, offline)
      assert synced() == [shared]
    end

    AutoSync.run(15_000, answer({:ok, ""}))
    AutoSync.run(15_001, answer({:ok, ""}))
    assert synced() == [shared, shared]
  end

  test "the live Ontic runs it every five minutes" do
    home = Ontic.TestTmp.dir!("sync-home")
    File.mkdir_p!(Path.join(home, ".config/ontic"))
    File.write!(Path.join(home, ".config/ontic/secret_key_base"), String.duplicate("k", 64))
    File.write!(Path.join(home, ".config/ontic/ontic_app.password"), "app-password-for-tests")
    Ontic.InstanceFixture.write!(home)

    plugins = Ontic.InstanceFixture.runtime(home)[:ontic][Oban][:plugins]
    {_, cron} = List.keyfind(plugins, Oban.Plugins.Cron, 0)
    assert {"*/5 * * * *", Ontic.Jobs.SharedSync} in cron[:crontab]
  end

  defp answer(result) do
    test = self()

    fn path ->
      send(test, {:synced, path})
      result
    end
  end

  defp synced do
    receive do
      {:synced, path} -> [path | synced()]
    after
      0 -> []
    end
  end

  defp board(name) do
    dir = Ontic.TestTmp.dir!(name)
    git!(dir, ["init", "-q"])
    dir
  end

  defp commit!(dir) do
    tree = git!(dir, ["write-tree"])
    who = ["-c", "user.name=Test", "-c", "user.email=test@example.com"]
    git!(dir, who ++ ["commit-tree", tree, "-m", "board"])
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(out)
  end
end
