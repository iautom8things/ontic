defmodule Ontic.Tools.EventsToolsTest do
  # What the events tools read and answer, and who sees them (ontic.tools.events). The rules
  # of a subscription are tested with Ontic.Events.
  use Ontic.DataCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers

  alias Ontic.{Events, EventsStub, Tools}

  @tools ~w(events_subscribe events_list events_unsubscribe)

  setup :clean_secrets

  setup do
    s = seed!()

    EventsStub.install!(fn _wanted, _cursor ->
      {:ok, %{events: [], cursor: %{}, more?: false}}
    end)

    {:ok, seeded: s, ctx: s.pm |> session!() |> ctx()}
  end

  defp names(ctx), do: for(%{"name" => "events_" <> _ = name} <- Tools.list(ctx), do: name)

  @tag spec: "ontic.tools.events"
  test "whoever may set a watch has them, while there is a service", %{ctx: ctx} do
    assert "watches.*" in ctx.version.tools
    assert names(ctx) == @tools
    assert Enum.map(Tools.Events.tools(), &Tools.wire_name(&1.name)) == @tools

    bare = %{ctx | version: %{ctx.version | tools: ["status.waiting"]}}
    assert names(bare) == []

    Ontic.TestEnv.put(Events, [])
    assert names(ctx) == []
  end

  @tag spec: "ontic.tools.events"
  test "an agent finds a service, subscribes, looks and ends it", %{ctx: ctx} do
    assert {:ok, %{subscriptions: [], available: [login]}} = Tools.call(ctx, "events.list", %{})

    assert %{provider: "harbor", workspace: "northstar", login: "robin", filters: filters} = login
    assert "text_any" in filters

    wish = %{"provider" => "harbor", "text_any" => "deploy", "kinds" => ["message.created"]}

    assert {:ok, %{subscription: made, message: message}} =
             Tools.call(ctx, "events.subscribe", wish)

    assert made.filter == %{"text_any" => ["deploy"], "kinds" => ["message.created"]}
    assert made.status == :starting
    assert message =~ "What happened until now does not count"

    {:agent, id} = target = {:agent, ctx.session.agent_id}
    assert is_binary(id)
    {:ok, _paused} = Events.pause(target, made.id)
    assert {:ok, %{message: message}} = Tools.call(ctx, "events.subscribe", wish)
    assert message =~ "it is paused"

    assert {:ok, %{status: "ended"}} = Tools.call(ctx, "events.unsubscribe", %{"id" => made.id})
    assert {:ok, %{subscriptions: [ended]}} = Tools.call(ctx, "events.list", %{})
    assert %{status: :ended, ended_because: "unsubscribed"} = ended
  end

  @tag spec: "ontic.tools.events"
  test "a wish that cannot be read is refused with what to change", %{ctx: ctx, seeded: s} do
    refused = fn args ->
      assert {:error, why} = Tools.call(ctx, "events.subscribe", args)
      why
    end

    assert refused.(%{}) =~ "provider is required"
    assert refused.(%{"provider" => "nowhere"}) =~ "There is harbor"
    assert refused.(%{"provider" => "harbor", "kinds" => []}) =~ "not empty"
    assert refused.(%{"provider" => "harbor", "kinds" => [7]}) =~ "list of texts"

    helper = s.pm |> session!(%{kind: :helper}) |> ctx()
    assert {:error, why} = Tools.call(helper, "events.subscribe", %{"provider" => "harbor"})
    assert why =~ "inside another task"
  end
end
