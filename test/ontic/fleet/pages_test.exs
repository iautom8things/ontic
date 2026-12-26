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
  test "a page is read once per activity, at rest, and a failed read waits for the next one" do
    later = "2026-12-09T10:00:00Z"

    annex!([
      agent("quiet"),
      agent("busy", %{"presence" => "working"}),
      agent("broken"),
      agent("closed", %{"open" => false})
    ])

    read = Pages.read(%{})
    assert Enum.sort(reads()) == ["broken", "busy", "quiet"]
    assert %{"entries" => [%{"id" => "msg-quiet"}]} = Store.page("annex", "quiet")
    assert Store.page("annex", "broken") == nil

    assert Pages.read(read) == read
    assert reads() == []

    now_listed([
      agent("quiet", %{"last_active_at" => later}),
      agent("busy", %{"presence" => "working", "last_active_at" => later})
    ])

    read = Pages.read(read)
    assert reads() == ["quiet"]

    now_listed([agent("busy", %{"last_active_at" => later})])
    Pages.read(read)
    assert reads() == ["busy"]
    assert Store.page("annex", "quiet") == nil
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
    assert Pages.read(%{}) == %{}
    assert reads() == []
  end
end
