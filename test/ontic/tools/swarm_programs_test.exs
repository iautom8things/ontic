Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Tools.SwarmProgramsTest do
  # A swarm from its start to its end over /mcp, coordinated from a session of each
  # program on the fake harness, with the bearer that program was launched with
  # (ontic.tools.swarm).
  # async: false -- contends on shared worker ticket_ref unique index
  use Ontic.RuntimeCase, async: false

  @moduletag :tools

  import Ontic.ToolsHelpers, only: [call_tool: 3]
  import Ontic.WorkersHelpers, only: [boards!: 1, follow_idle!: 1, worker!: 1]

  alias Ontic.{Attachments, Repo, Runtime, Threads}
  alias Ontic.Sessions.Session

  @programs ~w(claude codex antigravity grok)a
  @png <<137, "PNG\r\n", 26, 10, 13::32, "IHDR", 40::32, 30::32, 8, 6, 0, 0, 0>>

  setup do
    boards!(%{"triage" => [project: "triage", tickets: Enum.map(@programs, &"bw-#{&1}")]})
    :ok
  end

  # Two of the programs get it over their protocol, so it is read from the launch.
  defp bearer(id) do
    launch = :sys.get_state(Runtime.whereis(id)).launch
    {_name, token} = List.keyfind(launch.env, "ONTIC_MCP_TOKEN", 0)
    token
  end

  defp scope(id), do: Session |> Repo.get!(id) |> Attachments.scope()

  defp started!(agent, opts \\ []), do: agent |> start!(opts) |> bearer()

  @tag spec: "ontic.tools.swarm"
  test "each program starts a swarm, reads what a member posts and ends it", %{
    seeded: s
  } do
    outsider = started!(s.chief)

    for program <- @programs do
      {:ok, thread} = Threads.create(s.triage, %{harness: program}, by: :owner)
      lead = started!(s.pm, thread_id: thread.id)

      assert {:ok, %{"swarm" => swarm, "members" => [member]}} =
               call_tool(lead, "swarm_start", %{
                 "goal" => "Find the leak",
                 "members" => [
                   %{
                     "handle" => "@api",
                     "ticket_ref" => "bw-#{program}",
                     "harness" => "#{program}"
                   }
                 ]
               })

      assert member["handle"] == "api"

      # The answer has no session yet while the worker is being set up.
      assert eventually(fn -> worker!("bw-#{program}").session_id != nil end)
      worker = follow_idle!(worker!("bw-#{program}").session_id)
      api = bearer(worker)

      # The member finds its swarm without naming it. An @name in the text wakes nobody.
      assert {:ok, %{"post" => n, "woke" => woke}} =
               call_tool(api, "swarm_post", %{"text" => "It is in the poller, not in @api."})

      refute "api" in woke

      assert {:ok, board} = call_tool(lead, "swarm_read", %{})
      assert Jason.encode!(board) =~ "It is in the poller"
      assert {:ok, one} = call_tool(lead, "swarm_read", %{"post" => n})
      assert Jason.encode!(one) =~ "not in @api."

      {:ok, %{id: picture}} = Attachments.put(scope(worker), @png, "leak.png")

      assert {:ok, _posted} =
               call_tool(api, "swarm_post", %{"text" => "Look.", "shows" => [picture]})

      assert {:ok, %{"posts" => [%{"shows" => [%{"kind" => "image"}]}]}} =
               call_tool(lead, "swarm_read", %{})

      assert {:tool_error, foreign} =
               call_tool(api, "swarm_post", %{"text" => "Look.", "shows" => ["/etc/hosts"]})

      assert foreign =~ "/etc/hosts is no picture you have shown"

      assert {:ok, %{"woke" => ["api"]}} =
               call_tool(lead, "swarm_post", %{"text" => "Fix it.", "wake" => ["@api"]})

      assert {:tool_error, unknown} =
               call_tool(lead, "swarm_post", %{"text" => "And you?", "wake" => ["nobody"]})

      assert unknown =~ "nobody"

      # The chief of staff is outside this swarm and in the other domain. It hears so, also
      # when it knows the id.
      for args <- [%{}, %{"swarm" => swarm}] do
        assert {:tool_error, message} =
                 call_tool(outsider, "swarm_post", Map.put(args, "text", "Hello"))

        assert message =~ "swarm"
      end

      if program in [:claude, :antigravity] do
        assert {:ok, %{"status" => "finished"}} =
                 call_tool(lead, "swarm_finish", %{"summary" => "The poller leaked."})
      else
        assert {:ok, %{"status" => "stopped"}} = call_tool(lead, "swarm_stop", %{})
      end

      assert {:tool_error, over} =
               call_tool(lead, "swarm_post", %{"text" => "One more", "swarm" => swarm})

      assert over =~ "swarm"
    end
  end
end
