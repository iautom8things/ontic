defmodule OnticWeb.Peer.MoveControllerTest do
  # A thread that moves between two machines, as the other one asks for it
  # (ontic.runtime.session.req.thread_away): the conversation out, and the thread in.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  alias Ontic.{ClaudeTranscript, FakeHarness, FleetStub, Projects, Repo, Threads}
  alias Ontic.Jobs.ThreadAway
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Place

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    FleetStub.use_stub!()
    FleetStub.write_key!("homebox", "operator-key")
    FleetStub.write_key!("homebox", "work-key", :agent_work)
    grant!(["work", "personal"])
  end

  defp grant!(domains) do
    Ontic.TestEnv.put(Ontic.Instances.Config, name: "receiver")
    path = Ontic.Instances.peers_path()
    peers = [%{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}]
    File.write!(path, Jason.encode!(peers))
    File.chmod!(path, 0o600)
  end

  defp call(method, path, body, type \\ "application/json", key \\ "operator-key") do
    build_conn()
    |> put_req_header("x-ontic-peer", "homebox")
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", type)
    |> dispatch(OnticWeb.AgentEndpoint, method, "/peer/v1/operator" <> path, body)
  end

  defp keep(move, bytes),
    do: call(:post, "/moves/#{move}/conversation", bytes, "application/octet-stream")

  defp arrive(move, body), do: call(:post, "/moves/" <> move, Jason.encode!(body))

  defp pack(id),
    do: %{
      "title" => "Fix the invoice",
      "harness" => "claude",
      "session" => %{
        "harness" => "claude",
        "id" => id,
        "cwd" => "/there",
        "file" => id <> ".jsonl"
      }
    }

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "a conversation goes out whole and comes in as a thread, once" do
    {:ok, thread} =
      Threads.create_standalone(
        %{harness: :claude, profile: "personal", title: "Fix the invoice"},
        by: :owner
      )

    path = "/threads/#{thread.id}/conversation"
    assert call(:get, path, nil).status == 204

    {id, pointer} =
      ClaudeTranscript.write!([
        ClaudeTranscript.prompt("The word is zebra", "2026-12-09T09:00:00Z")
      ])

    agent = Ontic.Agents.get(thread.agent_id)

    Repo.insert!(%Session{
      id: Ecto.UUID.generate(version: 7),
      agent_id: agent.id,
      agent_version_id: Ontic.Agents.current_version(agent).id,
      kind: :chat,
      harness: :claude,
      profile: "personal",
      domain: :personal,
      thread_id: thread.id,
      harness_session_id: id,
      pointer: pointer,
      status: :ended,
      end_reason: :idle,
      started_at: DateTime.utc_now()
    })

    out = call(:get, path, nil)
    assert out.status == 200
    assert out.resp_body == File.read!(pointer["store"])
    assert get_resp_header(out, "x-ontic-size") == [to_string(byte_size(out.resp_body))]
    assert call(:get, path, nil, "application/json", "work-key").status == 403

    move = ThreadAway.id()
    body = %{"pack" => pack(id), "project" => nil, "file" => true, "from" => "studio"}

    assert %{"error" => "The conversation did not arrive." <> _} =
             json_response(arrive(move, body), 422)

    assert %{"kept" => true} = move |> keep(out.resp_body) |> json_response(200)
    assert %{"slug" => ^move} = move |> arrive(body) |> json_response(200)

    # The answer got lost, so the other machine sends it all again.
    assert %{"kept" => true} = move |> keep(out.resp_body) |> json_response(200)
    assert %{"slug" => ^move} = move |> arrive(body) |> json_response(200)

    was = Place.last(Threads.get(move))
    assert File.read!(was.pointer["store"]) == out.resp_body
    assert was.pointer["from"] == "studio"
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "a conversation sent many times at once is kept once and whole" do
    move = ThreadAway.id()
    path = Ontic.Threads.Away.arriving(move)
    words = String.duplicate("zebra", 500_000)

    sent =
      1..40
      |> Task.async_stream(fn _ -> keep(move, words).status end, max_concurrency: 40)
      |> Enum.uniq()

    assert sent == [ok: 200]
    assert File.read!(path) == words
    assert Path.wildcard(path <> "*") == [path]
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "the steps the other machine asks for link the old thread to the new one" do
    {:ok, thread} =
      Threads.create_standalone(
        %{harness: :claude, profile: "personal", title: "Fix the invoice"},
        by: :owner
      )

    move = ThreadAway.id()

    step = fn name, body ->
      :post
      |> call("/threads/#{thread.id}/act/#{name}", Jason.encode!(body))
      |> json_response(200)
    end

    step.("place_leave", %{"move" => move, "machine" => "homebox", "name" => nil})
    step.("place_pack", %{"move" => move})
    step.("place_gone", %{"move" => move, "as" => move})

    assert %{"state" => "gone", "slug" => ^move, "instance" => "homebox"} =
             Threads.get(thread.id).away
  end

  @tag spec: "ontic.runtime.session.req.thread_away"
  test "a project it may not see, and one that is gone, take no thread" do
    {:ok, work} = Projects.create(:owner, %{name: "Payroll", domain: :work})
    grant!(["personal"])
    move = ThreadAway.id()
    body = %{"pack" => %{"title" => "x", "harness" => "claude"}, "file" => false}

    assert arrive(move, Map.put(body, "project", work.slug)).status == 403

    assert %{"error" => "There is no project gone here any more."} =
             move |> arrive(Map.put(body, "project", "gone")) |> json_response(422)

    # A refused move leaves no conversation behind, and an old one goes with the next.
    [refused, old] = for id <- [move, ThreadAway.id()], do: Ontic.Threads.Away.arriving(id)
    keep(move, "words")
    assert File.exists?(refused)
    assert arrive(move, Map.merge(body, %{"project" => "gone", "file" => true})).status == 422
    refute File.exists?(refused)
    File.write!(old, "words")
    File.touch!(old, System.os_time(:second) - 25 * 60 * 60)
    keep(move, "words")
    assert File.exists?(refused)
    refute File.exists?(old)

    assert arrive("no-id", Map.put(body, "project", nil)).status == 422
    assert Threads.get(move) == nil
  end
end
