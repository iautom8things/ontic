defmodule Ontic.Ops.DiskWatchTest do
  # When a disk counts as low, and that the owner hears of each fall once.
  use Ontic.DataCase, async: true

  @moduletag :ops

  alias Ontic.Ops.Capacity.Readings
  alias Ontic.Ops.DiskWatch
  alias Ontic.Pending
  alias Ontic.Pending.Item

  @gb 1_000_000_000

  defp disk(free, size \\ 38),
    do: %{mount: "/data", device: "/dev/a", size: size * @gb, free: round(free * @gb)}

  defp notices do
    Repo.all(
      from i in Item, where: i.refs["about"] == "low_disk", order_by: i.id, select: i.summary
    )
  end

  @tag spec: "ontic.platform.low_disk"
  test "a small disk is low under a tenth, a large one under 5 GB" do
    assert DiskWatch.limit(38 * @gb) == 3.8 * @gb
    assert DiskWatch.limit(2_000 * @gb) == 5 * @gb
    DiskWatch.check(%{}, [disk(3.9), %{disk(6, 2_000) | mount: "/big"}])
    assert notices() == []
  end

  @tag spec: "ontic.platform.low_disk"
  test "the owner hears once of each fall, also after a restart" do
    seen = DiskWatch.check(%{}, [disk(20)])
    seen = DiskWatch.check(seen, [disk(3.6)])

    assert notices() == [
             "The disk at /data is almost full: 3.6 GB of 38 GB free. " <>
               "Ontic or its database can stop when it is full."
           ]

    # It falls on, moves around the limit, gives no reading, and Ontic starts again.
    seen = Enum.reduce([1, 3.9, 3.5, 5, 0], seen, &DiskWatch.check(&2, [disk(&1)]))
    seen = DiskWatch.check(seen, [])
    DiskWatch.check(seen, [disk(0.1)])

    [item] = Repo.all(from i in Item, where: i.refs["about"] == "low_disk")
    {:ok, _} = Pending.settle(:owner, item.id)

    seen = DiskWatch.check(%{}, [disk(2)])
    assert length(notices()) == 1

    # Well again, also when Ontic was off meanwhile, and a second fall.
    DiskWatch.check(seen, [disk(6)])
    seen = DiskWatch.check(%{}, [disk(6)])
    DiskWatch.check(seen, [disk(3)])
    assert length(notices()) == 2
  end

  @tag spec: "ontic.platform.low_disk"
  test "a reading of this machine's own disks goes through" do
    assert {:noreply, %{broken?: false, seen: seen}} =
             DiskWatch.handle_info(:read, %{seen: %{}, broken?: false})

    assert Enum.all?(seen, fn {"/" <> _, said} -> said in [:low, :well] end)
  end

  @tag spec: "ontic.platform.low_disk"
  test "only a disk that the last reading named and found low is low for who asks" do
    seen = DiskWatch.check(%{"/gone" => :low}, [disk(2)])
    assert DiskWatch.low(seen, [disk(2)]) == ["/data"]
    # Above the limit it stays low until it is well again.
    assert DiskWatch.low(DiskWatch.check(seen, [disk(5)]), [disk(5)]) == ["/data"]
    assert DiskWatch.low(DiskWatch.check(seen, [disk(6)]), [disk(6)]) == []

    assert DiskWatch.low() == []
    {:ok, state} = DiskWatch.init(nil)
    assert {:noreply, state} = DiskWatch.handle_info(:read, %{state | seen: %{"/gone" => :low}})
    assert state.seen["/gone"] == :low
    refute "/gone" in DiskWatch.low()
  end

  @tag spec: "ontic.platform.low_disk"
  test "a worktree that is gone still shows the disk it was on, beside the others" do
    dir = Ontic.TestTmp.dir!("disks")
    [disk] = [dir] |> Readings.df(5_000) |> DiskWatch.parse()

    for gone <- ["gone", "gone/deeper/still", "with a space/gone"] do
      text = Readings.df([Path.join(dir, gone)], 5_000)
      assert [%{mount: mount, device: device}] = DiskWatch.parse(text)
      assert {mount, device} == {disk.mount, disk.device}
      assert Readings.parse_df(text) > 0
    end

    both = [Path.join(dir, "gone"), dir] |> Readings.df(5_000) |> DiskWatch.parse()
    assert Enum.map(both, & &1.mount) == [disk.mount]
  end

  @tag spec: "ontic.platform.low_disk"
  test "df's lines give each disk once, with one macOS container as one disk" do
    linux = """
    Filesystem     1024-blocks      Used Available Capacity Mounted on
    /dev/root         39000000  33000000   6000000      85% /
    /dev/root         39000000  33000000   6000000      85% /
    tmpfs               100000    100000         0     100% /run
    /dev/nvme1n1     157000000 105000000  52000000      67% /srv/my data
    """

    assert [%{mount: "/", free: 6_144_000_000}, %{mount: "/srv/my data"}] = DiskWatch.parse(linux)

    mac = """
    Filesystem   1024-blocks      Used Available Capacity  Mounted on
    /dev/disk3s5   971350180 600000000 300000000    67%    /System/Volumes/Data
    /dev/disk3s1s1 971350180  12000000 300000000     4%    /
    """

    assert [%{mount: "/System/Volumes/Data"}] = DiskWatch.parse(mac)
    assert DiskWatch.parse("df: nothing here") == []
  end
end
