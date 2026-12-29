[migration] =
  Path.wildcard(
    Path.expand("../../../priv/repo/migrations/*_tighten_type_scale_tokens.exs", __DIR__)
  )

Code.require_file(migration)

defmodule Ontic.Look.ScaleTest do
  use Ontic.DataCase, async: true

  @moduletag :look

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.{Look, Repo}
  alias Ontic.Look.Seed
  alias Ontic.Repo.Migrations.TightenTypeScaleTokens
  alias OnticWeb.CoreComponents

  defp px(name), do: name |> Seed.get() |> Map.fetch!(:value) |> Float.parse() |> elem(0)

  defp scale,
    do:
      for(
        %{name: "fs-" <> _ = name} <- Seed.tokens(),
        name not in ~w(fs-prose fs-code fs-code-block),
        do: name
      )

  @tag spec: "ontic.look.req.type_scale"
  test "each scale step grows by >=10% and buttons read at fs-meta under fs-body titles" do
    assert scale() == ~w(fs-caption fs-meta fs-body fs-lead fs-title fs-large)

    for [small, large] <- Enum.chunk_every(scale(), 2, 1, :discard) do
      assert px(large) / px(small) >= 1.1
    end

    assert {px("fs-prose"), px("lh-prose")} == {17.0, 27.0}
    assert px("fs-meta") < px("fs-body")

    slot = [%{__slot__: :inner_block, inner_block: fn _, _ -> "Save" end}]

    for size <- ~w(xs sm md) do
      html = render_component(&CoreComponents.button/1, size: size, inner_block: slot)
      [class] = html |> LazyHTML.from_fragment() |> LazyHTML.attribute("class")
      assert "text-meta" in String.split(class)
      assert "font-medium" in String.split(class)
      assert "border-control-edge" in String.split(class)
    end
  end

  # A Postgres migration, which no SQLite build runs.
  @tag skip: only(:postgres)
  @tag spec: ["ontic.look.req.seed_moves", "ontic.look.req.restore"]
  test "an upgraded store keeps a changed size until it restores the current seed" do
    Repo.query!(
      "CREATE TEMP TABLE look_tokens (LIKE public.look_tokens INCLUDING ALL) ON COMMIT DROP"
    )

    Repo.query!("SET LOCAL search_path TO pg_temp, public")
    Repo.query!("INSERT INTO look_tokens SELECT * FROM public.look_tokens")
    Repo.query!("UPDATE look_tokens SET value = '13.5px' WHERE name = 'fs-meta'")
    Repo.query!("UPDATE look_tokens SET value = '19px' WHERE name = 'fs-lead'")

    Repo.query!("""
    INSERT INTO look_tokens (name, "group", sub, type, value, min, max)
    VALUES ('fs-body-sm', 'type', 'Sizes', 'dimension', '15px', '9px', '48px')
    ON CONFLICT (name) DO NOTHING
    """)

    v1 = Look.version()

    assert {:ok, %{version: changed}} =
             Look.set(:owner, [%{token: "fs-lead", value: "21px"}], "Larger lead", v1)

    :ok = TightenTypeScaleTokens.tighten(Repo)

    tokens = Map.new(Look.tokens(), &{&1.name, &1.value})
    assert tokens["fs-meta"] == "14px"
    assert tokens["fs-lead"] == "21px"
    refute Map.has_key?(tokens, "fs-body-sm")
    assert {_version, rows} = Look.snapshot()
    assert Enum.map(rows, & &1.name) == Seed.names()

    assert {:ok, %{version: _restored}} = Look.restore(1, changed.n)
    assert Enum.find(Look.tokens(), &(&1.name == "fs-lead")).value == "20px"
  end
end
