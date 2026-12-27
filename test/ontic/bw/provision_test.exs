defmodule Ontic.Bw.ProvisionTest do
  # A clone brings along the board it already fetched, with real Git folders.
  use ExUnit.Case, async: true

  @moduletag :bw

  alias Ontic.Bw.Provision

  setup do
    root = Ontic.TestTmp.physical_dir!("attach-board")
    source = Path.join(root, "source")
    git(root, ~w(init -q -b main source))
    git(source, ~w(commit -q --allow-empty -m first))
    %{root: root, source: source}
  end

  defp git(dir, args) do
    cleared = for {"GIT_" <> _ = key, _} <- System.get_env(), do: {key, nil}

    identity =
      for who <- ~w(AUTHOR COMMITTER),
          {key, value} <- [{"NAME", "Ontic test"}, {"EMAIL", "test@ontic.invalid"}],
          do: {"GIT_#{who}_#{key}", value}

    assert {output, 0} =
             System.cmd("git", args, cd: dir, env: cleared ++ identity, stderr_to_stdout: true)

    String.trim(output)
  end

  # A branch of its own history that holds what bw marks a board with.
  defp board!(repo) do
    git(repo, ~w(checkout -q --orphan beadwork))
    File.write!(Path.join(repo, ".bwconfig"), "prefix = demo\n")
    git(repo, ~w(add .bwconfig))
    git(repo, ~w(commit -q -m board))
    git(repo, ~w(checkout -q main))
    git(repo, ~w(rev-parse beadwork))
  end

  defp clone!(root, args \\ []) do
    git(root, ["clone", "-q"] ++ args ++ ["file://#{root}/source", "clone"])
    Path.join(root, "clone")
  end

  defp state(repo) do
    {git(repo, ~w(symbolic-ref HEAD)), git(repo, ~w(rev-parse HEAD)),
     git(repo, ~w(status --porcelain)), git(repo, ~w(show-ref)),
     File.read!(Path.join(repo, ".git/config"))}
  end

  @tag spec: "ontic.workers.req.local_board"
  test "a clone tracks the board it fetched, offline, and a second run changes nothing", %{
    root: root,
    source: source
  } do
    tip = board!(source)
    clone = clone!(root)
    {head, commit, clean, _refs, _config} = state(clone)
    File.rename!(source, source <> "-gone")

    assert {:ok, ^clone} = Provision.attach(clone)
    assert git(clone, ~w(rev-parse beadwork)) == tip
    assert git(clone, ["rev-parse", "--abbrev-ref", "beadwork@{upstream}"]) == "origin/beadwork"
    assert {^head, ^commit, ^clean, _refs, _config} = after_first = state(clone)

    assert {:ok, ^clone} = Provision.attach(clone)
    assert state(clone) == after_first
  end

  @tag spec: "ontic.workers.req.local_board"
  test "a local board stays where it is, also ahead of the remote one", %{
    root: root,
    source: source
  } do
    board!(source)
    clone = clone!(root)
    git(clone, ~w(checkout -q beadwork))
    git(clone, ~w(commit -q --allow-empty -m ticket))
    git(clone, ~w(checkout -q main))
    before = state(clone)

    assert {:ok, ^clone} = Provision.attach(clone)
    assert state(clone) == before
  end

  @tag spec: "ontic.workers.req.local_board"
  test "a repo with no board gets none, nor does one that only looks like it", %{
    root: root,
    source: source
  } do
    clone = clone!(root)
    before = state(clone)
    assert {:error, :no_board} = Provision.attach(clone)
    assert {:error, :no_board} = Provision.attach(source)
    assert state(clone) == before

    git(clone, ~w(update-ref refs/remotes/origin/beadwork HEAD))
    before = state(clone)
    assert {:error, :invalid_board} = Provision.attach(clone)
    assert state(clone) == before

    assert {:error, :invalid_repo} = Provision.attach(Path.join(root, "missing"))
  end

  @tag spec: "ontic.workers.req.local_board"
  test "what a deleted branch left in the config is not taken over", %{
    root: root,
    source: source
  } do
    board!(source)
    clone = clone!(root)
    git(clone, ~w(config branch.beadwork.remote elsewhere))
    git(clone, ~w(config branch.beadwork.merge refs/heads/other))
    before = state(clone)
    assert {:error, :tracking_failed} = Provision.attach(clone)
    assert state(clone) == before
  end
end
