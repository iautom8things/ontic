defmodule Ontic.PrWatcher.TokenTest do
  use ExUnit.Case, async: true

  @moduletag :workers
  @moduletag :tmp_dir

  alias Ontic.PrWatcher.Token.Gh

  @tag spec: "ontic.platform.github_accounts"
  test "one gh at a time is asked for the token of an account", %{tmp_dir: dir} do
    gh = Path.join(dir, "gh")
    log = Path.join(dir, "log")

    File.write!(gh, """
    #!/bin/sh
    echo start >> '#{log}'
    sleep 0.05
    echo end >> '#{log}'
    echo "made-up-$4"
    """)

    File.chmod!(gh, 0o755)
    asks = for _ <- 1..3, do: Task.async(fn -> Gh.fetch("octocat", gh) end)
    assert Task.await_many(asks) == List.duplicate({:ok, "made-up-octocat"}, 3)
    assert log |> File.read!() |> String.split() == ~w(start end start end start end)
  end
end
