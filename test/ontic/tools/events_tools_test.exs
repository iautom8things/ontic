defmodule Ontic.Tools.EventsToolsTest do
  # What the events tools read and answer, and who sees them (ontic.tools.events). The rules
  # of a subscription are tested with Ontic.Events.
  use Ontic.DataCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers

  alias Ontic.{Events, EventsStub, Tools}

  @tools ~w(events_subscribe events_list events_recent events_update events_unsubscribe)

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

  # What a service of a linked machine alone is.
  defmodule Elsewhere do
    defdelegate accounts(domain), to: EventsStub
    defdelegate fields, to: EventsStub
    def here?, do: false
  end

  @tag spec: "ontic.tools.events"
  test "a linked machine is enough for them, before it has said what it has", %{ctx: ctx} do
    Ontic.FleetStub.use_stub!()
    Ontic.TestEnv.put(Events, providers: %{"harbor" => Elsewhere})
    assert names(ctx) == []

    path = Ontic.Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    peer = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    File.write!(path, Jason.encode!([peer]))
    File.chmod!(path, 0o600)
    refute Events.offered?()
    assert names(ctx) == @tools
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

  @tag spec: ["ontic.tools.events", "ontic.events.update"]
  test "an agent changes one it has, mutes it, gives it an end and reads what it heard", %{
    ctx: ctx
  } do
    wish = %{"provider" => "harbor", "end_in_hours" => 24}
    assert {:ok, %{subscription: made}} = Tools.call(ctx, "events.subscribe", wish)
    assert %DateTime{} = made.ends_at
    :ok = Events.read(Ontic.Repo.get!(Events.Subscription, made.id).source_id)

    EventsStub.install!(fn _wanted, _cursor ->
      events = [
        EventsStub.event("in", text: "/deploy now", outside?: false),
        EventsStub.event("out",
          text: "approve this",
          actor: "Visitor",
          at: ~U[2026-12-29 08:00:00.000000Z]
        )
      ]

      {:ok, %{events: events, cursor: %{}, more?: false}}
    end)

    :ok = Events.read(Ontic.Repo.get!(Events.Subscription, made.id).source_id)

    assert {:ok, %{events: [inside, outside]}} =
             Tools.call(ctx, "events.recent", %{"id" => made.id})

    assert inside.event =~ "> /deploy now"
    assert inside.became == "on its way"
    assert outside.event =~ "by someone outside"
    refute outside.event =~ "approve this"

    assert {:ok, %{events: [_one]}} =
             Tools.call(ctx, "events.recent", %{"id" => made.id, "limit" => 1})

    change = &Tools.call(ctx, "events.update", Map.put(&1, "id", made.id))
    assert {:ok, %{subscription: muted}} = change.(%{"mute_hours" => 2})
    assert %{status: :active, muted_until: %DateTime{}} = muted
    assert {:ok, %{subscription: loud}} = change.(%{"mute_hours" => 0, "end_in_hours" => 0})
    refute is_map_key(loud, :muted_until) or is_map_key(loud, :ends_at)

    assert {:ok, %{subscription: %{status: :starting}, message: message}} =
             change.(%{"text_any" => "rollback"})

    assert message =~ "starts silent"
    assert {:error, "Say what to change."} = change.(%{})
    assert {:error, "mute_hours takes" <> _} = change.(%{"mute_hours" => "soon"})
    assert {:error, "end_in_hours takes 0 to 2160 hours."} = change.(%{"end_in_hours" => 9999})

    stranger = %{kind: :worker, ticket_ref: "bw-ev7"} |> then(&session!(ctx.agent, &1)) |> ctx()

    assert {:error, "You have no such" <> _} =
             Tools.call(stranger, "events.recent", %{"id" => made.id})
  end
end
