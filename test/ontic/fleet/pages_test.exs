defmodule Ontic.Fleet.PagesTest do
  # Reading the newest pages of a linked machine's threads ahead of the owner.
  use Ontic.DataCase, async: true

  @moduletag :projects

  alias Ontic.Fleet.{Pages, Store}
  alias Ontic.FleetStub

  setup do: FleetStub.use_stub!()

  defp agent(slug, fields \\ %{}) do
    Map.merge(
      %{
        "slug" => slug,
        "name" => slug,
        "open" => true,
        "presence" => "idle",
        "last_active_at" => "2026-12-09T09:00:00Z"
      },
      fields
    )
  end

  defp annex!(agents) do
    test = self()

    FleetStub.online!("annex", %{"agents" => agents}, fn conn ->
      "/peer/v1/operator/threads/" <> slug = conn.request_path
      send(test, {:read, slug})

      if slug == "broken",
        do: Plug.Conn.send_resp(conn, 500, ""),
        else: Req.Test.json(conn, %{"entries" => [%{"id" => "msg-" <> slug}], "cursor" => nil})
    end)
  end

  defp now_listed(agents),
    do: Store.update("annex", &put_in(&1.snapshot["agents"], agents))

  defp reads(acc \\ []) do
    receive do
      {:read, slug} -> reads([slug | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @tag spec: "ontic.web.threads.req.remote_first_page"
  test "a page is read when a turn ended, and a failed read waits for the next one" do
    later = "2026-12-09T10:00:00Z"
    minutes = &to_timeout(minute: &1)

    annex!([
      agent("quiet"),
      agent("busy", %{"presence" => "working"}),
      agent("broken"),
      agent("closed", %{"open" => false})
    ])

    {read, nil} = Pages.read(%{}, 0)
    assert Enum.sort(reads()) == ["broken", "busy", "quiet"]
    assert %{"entries" => [%{"id" => "msg-quiet"}]} = Store.page("annex", "quiet")
    assert Store.page("annex", "broken") == nil

    assert Pages.read(read, minutes.(3)) == {read, nil}
    assert reads() == []

    now_listed([
      agent("quiet", %{"last_active_at" => later}),
      agent("busy", %{"presence" => "working", "last_active_at" => later})
    ])

    {read, nil} = Pages.read(read, minutes.(3))
    assert reads() == ["quiet"]

    now_listed([agent("busy", %{"last_active_at" => later})])
    Pages.read(read, minutes.(6))
    assert reads() == ["busy"]
    assert Store.page("annex", "quiet") == nil
  end

  @tag spec: "ontic.web.threads.req.remote_first_page"
  test "a thread with an open card is read when its turn ends, at most once in 2 minutes" do
    thread = fn active, finished ->
      agent("lead", %{
        "presence" => "waiting",
        "last_active_at" => "2026-12-09T09:#{active}:00Z",
        "finished_at" => "2026-12-09T09:#{finished}:00Z"
      })
    end

    annex!([thread.("00", "00")])
    {read, nil} = Pages.read(%{}, 0)
    assert reads() == ["lead"]

    # Its next turn starts, and then two end within the 2 minutes.
    now_listed([thread.("10", "00")])
    assert {^read, nil} = Pages.read(read, 200_000)

    now_listed([thread.("11", "11")])
    {read, nil} = Pages.read(read, 200_000)
    assert reads() == ["lead"]

    for minute <- ["12", "13"] do
      now_listed([thread.(minute, minute)])
      assert {^read, 90_000} = Pages.read(read, 230_000)
    end

    assert reads() == []
    {read, nil} = Pages.read(read, 320_000)
    assert reads() == ["lead"]
    assert {^read, nil} = Pages.read(read, 999_000)
    assert reads() == []
  end

  @tag spec: "ontic.web.threads.req.remote_first_page"
  test "it reads the 12 most recent threads of a machine, and none of one out of reach" do
    agents =
      for n <- 10..30,
          do: agent("t#{n}", %{"last_active_at" => "2026-12-09T09:#{n}:00Z"})

    annex!(agents)
    Pages.read(%{})
    assert reads() == for(n <- 30..19//-1, do: "t#{n}")

    Store.update("annex", &%{&1 | status: :offline})
    assert Pages.read(%{}) == {%{}, nil}
    assert reads() == []
  end
end
