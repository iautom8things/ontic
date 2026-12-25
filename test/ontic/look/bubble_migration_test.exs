Code.require_file(
  "../../../priv/repo/migrations/20261210082122_soften_light_bubble_tokens.exs",
  __DIR__
)

defmodule Ontic.Look.BubbleMigrationTest do
  # The migration that softens your messages by day: it moves a store's
  # bubble and on-bubble rows off the old seed's day values and leaves a
  # value anyone changed alone. It runs on the sandboxed repo, so nothing
  # it writes outlives the test.
  use Ontic.DataCase, async: true

  @moduletag :look

  alias Ontic.{Ledger, Repo}
  alias Ontic.Look.Seed
  alias Ontic.Repo.Migrations.SoftenLightBubbleTokens

  defp light(name) do
    %{rows: [[light]]} = Repo.query!("SELECT light FROM look_tokens WHERE name = $1", [name])
    light
  end

  defp put_light!(name, light) do
    {:ok, _} =
      Ledger.transact({:system, :test}, "a store from before", fn _change ->
        {:ok, Repo.query!("UPDATE look_tokens SET light = $1 WHERE name = $2", [light, name])}
      end)
  end

  defp migrate!, do: :ok = SoftenLightBubbleTokens.soften(Repo)

  # A Postgres migration, which no SQLite build runs.
  @tag skip: only(:postgres)
  @tag spec: "ontic.look.req.seed_moves"
  test "a store on the old seed's day bubble moves to the new seed, and a changed value stays" do
    assert Seed.get("bubble").light == "#ECEAE6"
    assert Seed.get("on-bubble").light == "#141416"

    put_light!("bubble", "#141416")
    put_light!("on-bubble", "#FAFAFA")
    dark = Seed.get("bubble").dark

    migrate!()

    assert light("bubble") == "#ECEAE6"
    assert light("on-bubble") == "#FAFAFA"

    %{rows: [[^dark]]} = Repo.query!("SELECT dark FROM look_tokens WHERE name = 'bubble'")

    %{rows: [[reason]]} =
      Repo.query!(
        "SELECT reason FROM changes WHERE actor_kind = 'system' AND actor_id = 'look_seed' ORDER BY at DESC LIMIT 1"
      )

    assert reason =~ "day color"
  end
end
