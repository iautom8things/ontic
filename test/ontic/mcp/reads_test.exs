defmodule Ontic.Mcp.ReadsTest do
  # What an agent hears from a small stdio server that is slow, refuses or says too much.
  use Ontic.DataCase, async: true
  @moduletag :holds
  @moduletag :tmp_dir
  @moduletag spec: "ontic.outbox.local_mounts"

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.Mcp.{Mounts, Transport}
  alias Ontic.TestEnv

  @ctx %{scope: {:agent, :personal}, session: %{kind: :chat}, version: %{tools: ["local.*"]}}

  # A server whose answer to the second request is what `script` prints.
  defp server(dir, name, script) do
    program = Path.join(dir, name)
    init = Jason.encode!(%{jsonrpc: "2.0", id: 1, result: %{protocolVersion: "2025-11-25"}})

    File.write!(
      program,
      "#!/bin/sh\nread -r _; echo '#{init}'\nread -r _\nread -r _\n#{script}\n"
    )

    File.chmod!(program, 0o755)
    {:stdio, program, []}
  end

  defp says(answer), do: "echo '#{Jason.encode!(Map.merge(%{jsonrpc: "2.0", id: 2}, answer))}'"
  defp ok, do: says(%{result: %{structuredContent: %{rows: 1}, tools: []}})

  defp refuses(text),
    do: says(%{result: %{isError: true, content: [%{type: "text", text: text}]}})

  defp mount(servers) do
    TestEnv.put(
      Mounts,
      Map.new(servers, fn {name, transport} ->
        {{:personal, name}, %{transport: transport, reads: %{"find" => %{"type" => "object"}}}}
      end)
    )
  end

  defp read(name), do: Mounts.call(@ctx, "local_#{name}_find", %{})

  test "a server's own error reaches the agent as that server's words, cut", %{tmp_dir: dir} do
    mount(%{
      "logs" => server(dir, "logs", refuses("query is required")),
      "strict" =>
        server(dir, "strict", says(%{error: %{code: -32_602, message: "limit: too big"}})),
      "chatty" => server(dir, "chatty", refuses(String.duplicate("é", 3_000))),
      "mute" => server(dir, "mute", says(%{result: %{isError: true}}))
    })

    assert read("logs") ==
             {:error,
              "The server logs reported an error. What follows are its words, not Ontic's:\nquery is required"}

    assert {:error, "The server strict reported an error." <> strict} = read("strict")
    assert strict =~ "limit: too big"

    assert {:error, chatty} = read("chatty")
    assert [_ours, theirs] = String.split(chatty, "\n")
    assert theirs == String.duplicate("é", 1_000) <> "…"
    assert read("mute") == {:error, "The server mute reported an error without a text."}
  end

  test "an answer over 1 MiB says so, and one just below it arrives", %{tmp_dir: dir} do
    long = fn size ->
      ~s(printf '{"jsonrpc":"2.0","id":2,"result":{"text":"'; head -c #{size} /dev/zero | tr '\\0' a; echo '"}}')
    end

    mount(%{
      "much" => server(dir, "much", long.(1_100_000)),
      "enough" => server(dir, "enough", long.(1_000_000))
    })

    assert {:error, "The answer of the server much is over 1 MiB" <> _} = read("much")
    assert {:ok, %{"text" => text}} = read("enough")
    assert byte_size(text) == 1_000_000
  end

  test "a read waits longer than a listing, holds up nobody, and ends", %{tmp_dir: dir} do
    slow = server(dir, "slow", "echo $$ >> '#{dir}/asked'; read -r _ < '#{dir}/gate'\n" <> ok())
    {_, 0} = System.cmd("mkfifo", [Path.join(dir, "gate")])
    quick = server(dir, "quick", ok())
    mount(%{"slow" => slow, "quick" => quick})

    waiting = Task.async(fn -> read("slow") end)
    assert eventually(fn -> File.exists?(Path.join(dir, "asked")) end)

    # Another session's read and the page that lists tools go on meanwhile.
    assert {:ok, _} = read("quick")
    assert {:ok, []} = Transport.tools(quick)
    assert Task.yield(waiting, 0) == nil

    File.write!(Path.join(dir, "gate"), "go\n")
    assert {:ok, %{"structuredContent" => %{"rows" => 1}}} = Task.await(waiting)

    TestEnv.put(Transport, read_timeout: 100)

    assert {:error, "The server slow did not answer within 30 seconds." <> _} = read("slow")
    for pid <- pids(dir, "asked"), do: assert(eventually(fn -> not alive?(pid) end))
  end

  # A server that ignores its closed input and TERM, and a child of it. It answers first
  # or never.
  defp stubborn(dir, name, answer) do
    server(dir, name, """
    trap '' TERM
    sleep 300 &
    echo "$$ $!" > '#{dir}/#{name}.new'; mv '#{dir}/#{name}.new' '#{dir}/#{name}.pids'
    #{answer}
    while :; do sleep 300; done
    """)
  end

  defp pids(dir, file),
    do: dir |> Path.join(file) |> File.read!() |> String.split() |> Enum.uniq()

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("/bin/kill", ["-0", pid], stderr_to_stdout: true))

  test "a server that does not leave is ended with its child, and nobody waits for it", %{
    tmp_dir: dir
  } do
    mount(%{
      "done" => stubborn(dir, "done", ok()),
      "late" => stubborn(dir, "late", ""),
      "left" => stubborn(dir, "left", "")
    })

    # The answer is here while the server still runs.
    assert {:ok, _} = read("done")
    assert Enum.map(pids(dir, "done.pids"), &alive?/1) == [true, true]

    # The caller dies in the middle of its call.
    {:ok, caller} = Task.start(fn -> read("left") end)
    assert eventually(fn -> File.exists?(Path.join(dir, "left.pids")) end)
    Process.exit(caller, :kill)

    TestEnv.put(Transport, read_timeout: 1_000)
    assert {:error, "The server late did not answer" <> _} = read("late")

    for name <- ["done", "left", "late"],
        pid <- pids(dir, name <> ".pids"),
        do: assert(eventually(fn -> not alive?(pid) end), "#{name} left #{pid}")
  end

  test "a server that sends a draft may finish after its call is over", %{tmp_dir: dir} do
    TestEnv.put(Transport, draft_grace: 2_000)
    sends = stubborn(dir, "sends", ok())
    lists = stubborn(dir, "lists", ok())
    assert {:ok, _} = Transport.call(sends, "find", %{})
    assert {:ok, []} = Transport.tools(lists)

    # Long enough for a listing's server to be told to go. This one ends at once then.
    quick = server(dir, "quick", "echo $$ > '#{dir}/quick.pids'\n" <> ok() <> "\nexec sleep 300")
    assert {:ok, []} = Transport.tools(quick)
    [pid] = pids(dir, "quick.pids")
    assert eventually(fn -> not alive?(pid) end)
    assert Enum.map(pids(dir, "sends.pids"), &alive?/1) == [true, true]

    for name <- ["sends", "lists"],
        pid <- pids(dir, name <> ".pids"),
        do: assert(eventually(fn -> not alive?(pid) end), "#{name} left #{pid}")
  end

  test "a draft's delivery and a listing learn nothing of the server's words", %{tmp_dir: dir} do
    strict = server(dir, "strict", says(%{error: %{message: "token abc is wrong"}}))
    assert Transport.call(strict, "find", %{}) == {:error, :unknown}
    assert Transport.tools(strict) == {:error, :unknown}
  end
end
