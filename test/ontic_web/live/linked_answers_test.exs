defmodule OnticWeb.LinkedAnswersTest do
  # What a worker on another machine asks is answered where the owner meets it: over the message
  # field of the thread that started it, and on the worker's card.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_answers"

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}

  setup :register_and_log_in_owner

  @path "/instances/annex/chat/triage-pm"
  @object "#act-object-peer-annex--ask-h-20"

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.seed!()
    :ok
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # annex, whose Triage PM started bw-ev4, which hit a limit. `change` makes it an older one.
  defp annex!(change \\ & &1) do
    test = self()

    detail = %{
      "hold" => %{
        "ref" => "h-20",
        "kind" => "ask",
        "tool" => "helpers.council",
        "target" => "The limit is 1.",
        "payload" => %{
          "soft_limit" => %{"running" => 0, "needed" => 2, "limit" => 1, "label" => "helpers"},
          "offers" => ~w(deny allow_once allow_session raise_limit)
        },
        "inserted_at" => "2026-12-09T09:00:00Z"
      }
    }

    ask = %{
      "id" => "ask-h-20",
      "group" => "allow",
      "kind" => "ask",
      "title" => "Wants two helpers",
      "thread" => "bw-ev4",
      "at" => "2026-12-09T09:00:00Z",
      "detail" => detail,
      "digest" => Ontic.Fleet.Remote.digest(detail)
    }

    started =
      &if(&1["slug"] == "bw-ev4", do: Map.put(&1, "parent_thread_slug", "triage-pm"), else: &1)

    snapshot =
      FleetStub.snapshot()
      |> Map.put("waiting", [ask])
      |> Map.update!("agents", &Enum.map(&1, started))
      |> Map.update!(
        "capabilities",
        &Map.merge(&1, %{"thread_tree" => true, "raise_limit" => true})
      )
      |> change.()

    thread =
      "triage-pm"
      |> OnticWeb.ThreadLive.Thread.load()
      |> OnticWeb.ThreadLive.Remote.thread_json(nil)

    page = %{"thread" => thread, "entries" => [], "cursor" => nil, "status" => "idle"}

    FleetStub.online!("annex", snapshot, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/peer/v1/operator/threads/triage-pm/stream"} ->
          {owner, ref} = conn.private.req_private.ontic_thread
          send(owner, {:remote_thread, ref, {:data, sse("page", page)}})

          receive do
            :close_stream -> Plug.Conn.send_resp(conn, 200, "")
          end

        {"GET", _read} ->
          Req.Test.json(conn, %{})

        {"POST", path} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:posted, path, Jason.decode!(body)})
          Req.Test.json(conn, %{"outcome" => "decided"})
      end
    end)
  end

  test "the thread that started the worker names it over the message field, and Review answers",
       %{conn: conn} do
    annex!()
    {:ok, view, _html} = live(conn, @path)
    assert has_element?(view, "#delegations-bar-summary", "Fix the tunnel Wants two helpers")

    view |> element("#delegations-bar-toggle") |> render_click()
    assert has_element?(view, @object, "Raising the limit changes it for every session.")
    view |> element(@object <> "-raise-limit", "Raise to 2 permanently") |> render_click()
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/approvals/ask/ask-h-20",
                    %{"decision" => "raise_limit", "digest" => "" <> _}}

    assert has_element?(view, "#toast-info-text", "Allowed, and raised the limit on annex.")

    # The next snapshot has it no more, and the bar goes with nothing else changed.
    Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["waiting"], []))
    Ontic.Attention.broadcast()
    assert eventually(fn -> not has_element?(view, "#delegations-bar") end, 5_000)
  end

  test "an older Ontic there names no starter and takes no raised limit", %{conn: conn} do
    older = fn snapshot ->
      snapshot
      |> Map.update!("capabilities", &Map.drop(&1, ["thread_tree", "raise_limit"]))
      |> Map.update!("agents", fn agents ->
        Enum.map(agents, &Map.delete(&1, "parent_thread_slug"))
      end)
    end

    annex!(older)
    {:ok, view, _html} = live(conn, @path)
    refute has_element?(view, "#delegations-bar")

    {:ok, view, _html} = live(conn, "/workers")
    view |> element("#worker-annex--bw-ev4-review") |> render_click()
    assert has_element?(view, @object <> "-allow-once")
    refute has_element?(view, @object <> "-raise-limit")
    refute has_element?(view, @object, "Raising the limit")
  end

  test "the worker's card says what it asks, and Review answers there", %{conn: conn} do
    annex!()
    {:ok, view, _html} = live(conn, "/workers")
    assert has_element?(view, "#worker-annex--bw-ev4-holds", "Wants two helpers")

    view |> element("#worker-annex--bw-ev4-review") |> render_click()
    view |> element(@object <> "-deny") |> render_click()
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/approvals/ask/ask-h-20", %{"decision" => "deny"}}
  end

  test "a machine out of reach shows the ask with no button", %{conn: conn} do
    annex!()
    Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline})
    {:ok, view, _html} = live(conn, "/workers")
    assert has_element?(view, "#worker-annex--bw-ev4-holds", "Wants two helpers")
    refute has_element?(view, "#worker-annex--bw-ev4-review")
  end
end
