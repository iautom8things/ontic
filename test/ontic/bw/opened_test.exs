defmodule Ontic.Bw.OpenedTest do
  # Which tickets a completed call opened.
  use Ontic.DataCase, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.web.threads.req.thread_info"

  alias Ontic.Bw.Opened

  defp ids(command, output), do: Opened.ids("Bash", %{"command" => command}, output)

  test "what bw create prints names the ticket, in words, as JSON or alone" do
    assert ids(~s(bw create "One"), "created quay-4f: One\n") == ["quay-4f"]

    assert ids("cd /tmp/quay && bw create Two --json", ~s({\n  "id": "quay-7c.2",\n})) == [
             "quay-7c.2"
           ]

    assert ids("id=$(bw create Three --silent); echo $id", "quay-9d\n") == ["quay-9d"]

    assert ids("bw create A\nbw create B", "created quay-1: A\ncreated quay-2: B\n") ==
             ~w(quay-1 quay-2)
  end

  test "it names none when it is not sure" do
    assert ids("bw list --json", ~s({\n  "id": "quay-7c",\n})) == []
    assert ids("bw create One --help", "Usage:\n  bw create") == []
    assert ids("bw create One; bw list --json", ~s("id": "quay-1"\n"id": "quay-2"\n)) == []
    assert ids("cat <<E\nbw create One\nE", "created quay-4f: One\n") == []
  end

  test "Ontic's own tool counts too" do
    output = ~s({"ticket":{"id":"quay-4f","title":"One"}})
    assert Opened.ids("mcp__ontic__bw_create", %{"title" => "One"}, output) == ["quay-4f"]
    assert Opened.ids("mcp__ontic__bw_show", %{"id" => "quay-4f"}, output) == []
  end
end
