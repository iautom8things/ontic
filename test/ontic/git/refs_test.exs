defmodule Ontic.Git.RefsTest do
  use ExUnit.Case, async: true

  @moduletag :bw
  alias Ontic.Git.Refs

  @tag spec: "ontic.workers.configured_boards_only"
  test "malformed packed refs are distinct from an absent branch" do
    git = Ontic.TestTmp.dir!("packed")
    packed = Path.join(git, "packed-refs")
    sha = String.duplicate("a", 40)
    tag = "# pack-refs with: peeled fully-peeled sorted \n#{sha} refs/tags/release\n^#{sha}\n"
    File.write!(packed, tag)
    assert :no_branch = Refs.beadwork(git)

    for size <- [40, 64] do
      id = String.duplicate("b", size)
      File.write!(packed, "#{id} refs/heads/beadwork\n")
      assert {:ok, ^id} = Refs.beadwork(git)
    end

    long = String.duplicate("b", 64)

    for bad <- [
          "#{sha} refs/tags/release\n^#{long}\n",
          "#{long} refs/tags/release\n^#{sha}\n",
          "#{sha} refs/heads/main\n#{long} refs/heads/topic\n",
          "#{long} refs/heads/beadwork\n#{sha} refs/heads/main\n",
          "abcd refs/heads/beadwork\n",
          "bad record\n",
          "^#{sha}\n",
          "#{sha} refs/heads/bad name\n",
          "#{sha} refs/heads/beadwork\nbroken\n",
          "#{sha} refs/heads/beadwork",
          "#{sha} refs/heads/other\n^invalid\n"
        ] do
      File.write!(packed, bad)
      assert {:error, {^packed, :malformed_packed_refs}} = Refs.has_beadwork?(git)
    end
  end

  @tag spec: "ontic.workers.configured_boards_only"
  test "symlinked and non-regular ref metadata return read errors rather than missing" do
    root = Ontic.TestTmp.physical_dir!("refs-unsafe")
    git = Path.join(root, "git")
    File.mkdir_p!(git)
    sha = String.duplicate("a", 40)
    packed_target = Path.join(root, "packed-target")
    File.write!(packed_target, "#{sha} refs/heads/beadwork\n")

    # Genuine absence returns :no_branch / false.
    assert :no_branch = Refs.beadwork(git)
    assert false == Refs.has_beadwork?(git)

    # Symlinked or directory packed-refs with no loose branch returns an error.
    packed = Path.join(git, "packed-refs")
    File.ln_s!(packed_target, packed)
    assert {:error, {^packed, :symlink}} = Refs.beadwork(git)
    assert {:error, {^packed, :symlink}} = Refs.has_beadwork?(git)
    File.rm!(packed)

    File.mkdir!(packed)
    assert {:error, {^packed, :eisdir}} = Refs.beadwork(git)
    File.rmdir!(packed)

    # Symlinked or directory loose refs/heads/beadwork returns an error.
    refs = Path.join(git, "refs")
    heads = Path.join(refs, "heads")
    loose = Path.join(heads, "beadwork")
    File.mkdir_p!(heads)
    loose_target = Path.join(root, "loose-target")
    File.write!(loose_target, sha <> "\n")

    File.ln_s!(loose_target, loose)
    assert {:error, {^loose, :symlink}} = Refs.beadwork(git)
    assert {:error, {^loose, :symlink}} = Refs.has_beadwork?(git)
    File.rm!(loose)

    File.mkdir!(loose)
    assert {:error, {^loose, :eisdir}} = Refs.beadwork(git)
    File.rmdir!(loose)

    # Symlinked or non-directory refs/heads returns an error.
    real_heads = Path.join(root, "real-heads")
    File.mkdir_p!(real_heads)
    File.rmdir!(heads)
    File.ln_s!(real_heads, heads)
    assert {:error, {^heads, :symlink}} = Refs.beadwork(git)
    File.rm!(heads)

    File.write!(heads, "not a dir\n")
    assert {:error, {^heads, :enotdir}} = Refs.beadwork(git)
    File.rm!(heads)

    # Symlinked or non-directory refs returns an error.
    real_refs = Path.join(root, "real-refs")
    File.mkdir_p!(real_refs)
    File.rmdir!(refs)
    File.ln_s!(real_refs, refs)
    assert {:error, {^refs, :symlink}} = Refs.beadwork(git)
    File.rm!(refs)

    File.write!(refs, "not a dir\n")
    assert {:error, {^refs, :enotdir}} = Refs.beadwork(git)
  end
end
