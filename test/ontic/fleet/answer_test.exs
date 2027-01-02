defmodule Ontic.Fleet.AnswerTest do
  # What an answer of a linked machine means and how it reads (ontic.platform.peer_answers).
  use Ontic.DataCase, async: true

  @moduletag :projects

  alias Ontic.{FleetStub, ToolsHelpers}
  alias Ontic.Fleet.{AgentRpc, Answer, Remote, WholeAnswer}

  # The machine's own name for itself, which nobody here knows it by.
  @host "ip-203-0-113-9"

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.put_env(Ontic.Instances.Config, name: "homebox")
    :ok
  end

  defp annex!(status, body) do
    FleetStub.online!("annex", %{"instance" => @host}, fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp send_to_annex,
    do:
      Remote.thread_action("annex", "triage-pm", :send, %{"text" => "Hi", "message_id" => "m-1"})

  @tag spec: "ontic.platform.peer_answers"
  test "a machine that restarts takes a message later, and a fault there is said and not tried again" do
    # Whatever it says beside the status, a message waits for it.
    for {status, body, reason} <- [
          {502, %{}, :offline},
          {503, %{}, :offline},
          {503, %{"error" => "Ontic runs quiet"}, :offline},
          {504, %{}, :timeout},
          {500, %{},
           {:refused, "annex had an error, so it is not known whether this arrived there."}},
          {500, %{"error" => "boom"},
           {:refused, "annex had an error, so it is not known whether this arrived there."}},
          {418, %{}, {:refused, "annex refused that and gave no reason."}}
        ] do
      stop_supervised({Ontic.Fleet.Peer, "annex"})
      annex!(status, body)
      assert {status, send_to_annex()} == {status, {:error, reason}}
    end
  end

  @tag spec: "ontic.platform.peer_answers"
  test "a read says what is wrong, and never a bare status" do
    for {status, body, reason} <- [
          {502, %{}, :offline},
          {503, %{"error" => "The board of #{@host} cannot be read."},
           {:refused, "The board of annex cannot be read."}},
          {500, %{}, {:refused, "annex had an error and could not answer."}}
        ] do
      stop_supervised({Ontic.Fleet.Peer, "annex"})
      annex!(status, body)
      assert Remote.get_thread("annex", "triage-pm") == {:error, reason}
    end
  end

  @tag spec: "ontic.platform.peer_answers"
  test "words another machine wrote name it as this one knows it" do
    annex!(422, %{"error" => "#{@host} takes no files from your machine."})
    assert send_to_annex() == {:error, {:refused, "annex takes no files from your machine."}}

    for {text, said} <- [
          {"Do that on #{@host}.", "Do that on annex."},
          {"Look at #{@host}: it is busy.", "Look at annex: it is busy."},
          {"See x-#{@host} and #{@host}-2.", "See x-#{@host} and #{@host}-2."}
        ],
        do: assert(Answer.named(text, "annex") == said)

    assert Answer.named("Do that on #{@host}.", "nobody") == "Do that on #{@host}."
  end

  @tag spec: "ontic.platform.peer_answers"
  test "an agent reads the same words, and one that must not run twice learns it is not known" do
    annex!(500, %{})
    FleetStub.write_key!("annex", "work-key", :agent_work)
    peer = Ontic.Fleet.Store.get("annex")
    from = %{agent: "triage-pm", session_id: Ecto.UUID.generate()}

    answer = fn method, status, body ->
      Req.Test.stub(Ontic.Req, &(&1 |> Plug.Conn.put_status(status) |> Req.Test.json(body)))
      AgentRpc.ask(peer, :work, method, "/workers/stop", %{}, from)
    end

    assert {:unsure, "annex had an error, so it is not known" <> _} = answer.(:post, 500, %{})
    assert {:unsure, "annex had an error and could not answer."} = answer.(:get, 500, %{})
    assert {:unsure, "annex is restarting or away."} = answer.(:post, 502, %{})
    assert {:unsure, "annex did not answer in time."} = answer.(:post, 504, %{})
    assert {:error, "annex is full."} = answer.(:post, 422, %{"error" => "#{@host} is full."})

    # Only what it refuses. What it did, or somebody wrote there, stays as it came.
    said = %{"message" => "#{@host} took it."}
    assert {:ok, ^said} = answer.(:post, 200, said)
  end

  @tag spec: "ontic.platform.peer_answers"
  test "an agent's call reads a packed answer, and one over the limit says so and not that it failed" do
    annex!(500, %{})
    FleetStub.write_key!("annex", "work-key", :agent_work)
    peer = Ontic.Fleet.Store.get("annex")
    from = %{agent: "triage-pm", session_id: Ecto.UUID.generate()}

    answer = fn body ->
      Req.Test.stub(Ontic.Req, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.put_resp_header("content-encoding", "gzip")
        |> Plug.Conn.send_resp(200, :zlib.gzip(body))
      end)

      AgentRpc.ask(peer, :work, :post, "/workers/stop", %{}, from)
    end

    assert {:ok, %{"message" => "Stopped."}} = answer.(~s({"message":"Stopped."}))
    assert {:unsure, words} = answer.(:binary.copy(" ", WholeAnswer.most() + 1))
    assert words == "annex sent more than the 64 MiB that Ontic reads in one answer."
  end

  @tag spec: "ontic.platform.peer_answers"
  test "a widget over the limit names the limit, whatever size that machine said" do
    packed = :zlib.gzip(:binary.copy(" ", WholeAnswer.most() + 1))
    hash = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    words = "annex sent more than the 64 MiB that Ontic reads in one answer."

    for size <- [byte_size(packed), WholeAnswer.most() + 1] do
      stop_supervised({Ontic.Fleet.Peer, "annex"})

      FleetStub.online!("annex", %{"instance" => @host}, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("x-ontic-size", to_string(size))
        |> Plug.Conn.send_resp(200, packed)
      end)

      assert Remote.get_shown("annex", "triage-pm", "part-1", hash, "pass") ==
               {:error, {:refused, words}}
    end
  end
end
