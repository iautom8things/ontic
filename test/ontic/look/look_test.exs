defmodule Ontic.LookTest do
  # Core Look store invariants: seed integrity, grammar/injection refusal,
  # bounds, contrast warnings, safe tokens, expected_version, ledgered versions,
  # scoped undo, restore, CSS compilation, and secret screening.
  use Ontic.DataCase, async: true

  @moduletag :look

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import Ontic.Repo.Dialect, only: [query_error: 0]

  alias Ontic.Ledger.Change
  alias Ontic.Look
  alias Ontic.Look.{Bounds, CSS, Grammar, Seed, Token, Version}

  defmodule FakeSecrets do
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(text, _opts) do
      send(self(), {:screened, Ontic.Repo.in_transaction?()})

      case :binary.matches(text, "SCREEN-ME") do
        [] ->
          :clean

        found ->
          {:found,
           for({start, length} <- found, do: %{kind: "fake", start: start, length: length})}
      end
    end
  end

  @seed_path Path.expand("../../../priv/look/tokens.json", __DIR__)

  defp set!(changes, at, what \\ "a change") do
    assert {:ok, %{version: %Version{n: n}} = result} = Look.set(:owner, changes, what, at)
    assert n == at + 1
    result
  end

  defp fill_to!(n) do
    for at <- Look.version()..(n - 1)//1,
        do: set!([%{token: "spacing", value: "#{4 + rem(at, 2)}px"}], at)

    assert Look.version() == n
  end

  defp token(name), do: Repo.get!(Token, name)

  defp counts,
    do:
      for(
        t <- ["changes", "change_rows", "look_versions"],
        do: Repo.query!("SELECT count(*) FROM #{t}").rows
      )

  @tag spec: "ontic.look.req.seed"
  test "the seed has 208 typed tokens in six groups, passes every check and is v1" do
    seed = Seed.tokens()
    assert length(seed) == 208

    assert Enum.frequencies_by(seed, & &1.group) ==
             %{
               "color" => 79,
               "type" => 29,
               "space" => 70,
               "motion" => 14,
               "kinds" => 6,
               "agents" => 10
             }

    for t <- @seed_path |> File.read!() |> Jason.decode!() |> Map.fetch!("tokens") do
      assert {t["name"], Atom.to_string(Token.type_of(t["group"], t["name"]))} ==
               {t["name"], t["type"]}

      assert Seed.get(t["name"]).type == Token.type_of(t["group"], t["name"])
    end

    for t <- seed, value <- Enum.reject([t.light, t.dark, t.value], &is_nil/1) do
      assert {t.name, Grammar.check(t.type, value)} == {t.name, :ok}
      assert Bounds.check(t.name, value, t.min, t.max, Seed.get("spacing").value) == []
    end

    assert Look.version() == 1
    assert Seed.index("canvas") == 0
    assert Seed.index("no-such-token") == length(seed)
  end

  @tag spec: "ontic.look.req.value_grammar"
  test "closed forms commit; injection, open forms, malformed entries and unknown names are refused" do
    set!(
      [
        %{token: "sp-3", value: "calc(var(--o-spacing) * 5)"},
        %{token: "radius-round", value: "50%"},
        %{token: "shadow-hairline", light: "none"},
        %{token: "ink", light: "#0F0F12"}
      ],
      1
    )

    assert token("sp-3").value == "calc(var(--o-spacing) * 5)"
    assert token("ink").light == "#0F0F12"

    before = counts()

    refused = [
      {"font-sans", %{token: "font-sans", value: "Inter</style><script>alert(1)</script>"},
       "holds a character"},
      {"canvas", %{token: "canvas", light: "url(https://x.test/a.png)"}, "holds a character"},
      {"sp-3", %{token: "sp-3", value: "calc(100vh - 4px)"}, "is not a dimension"},
      {"kind-note", %{token: "kind-note", light: "color-mix(in srgb, red, blue)"},
       "is not a color"},
      {"brand", %{token: "brand", value: "#FF0000"}, "There is no token named brand"}
    ]

    for {name, change, words} <- refused do
      assert {:error, {:invalid, [%{token: ^name, reason: reason}]}} =
               Look.set(:owner, [change], "try", 2)

      assert reason =~ words
    end

    assert {:error, {:invalid, [%{reason: "Each change is a map with a token and its values."}]}} =
             Look.validate([:bad, %{"light" => "#FFFFFF"}])

    fragments = [";", "{", "}", "<", ">", "@", "\\", "url(", "URL(", "/*"]

    bases =
      Seed.tokens()
      |> Enum.flat_map(&for(v <- [&1.light, &1.dark, &1.value], v, do: {&1.type, v}))

    for _ <- 1..100 do
      {type, base} = Enum.random(bases)
      at = :rand.uniform(String.length(base) + 1) - 1
      {head, tail} = String.split_at(base, at)
      value = head <> Enum.random(fragments) <> tail
      assert {value, Grammar.check(type, value)} == {value, {:error, :refused}}
    end

    assert Look.version() == 2
    assert counts() == before
  end

  @tag spec: "ontic.look.req.value_bounds"
  test "values outside their bounds commit with a warning; values inside give none" do
    assert %{warnings: [%{token: "fs-body", value: "2px", bound: :min, limit: "9px"}]} =
             set!([%{token: "fs-body", value: "2px"}], 1)

    assert %{warnings: [%{token: "spacing", value: "400px", bound: :max, message: message}]} =
             set!([%{token: "spacing", value: "400px"}], 2)

    assert message == "spacing is 400px, above its maximum of 12px."
    assert %{warnings: []} = set!([%{token: "fs-body", value: "17px"}], 3)
  end

  @tag spec: "ontic.look.req.contrast_check"
  test "a set, an Undo and a Restore that leave a pair under its floor each commit and warn" do
    pair = fn %{warnings: warnings}, name ->
      Enum.filter(warnings, &(&1.pair == name and &1.theme == "day"))
    end

    v2 =
      set!(
        [
          %{token: "ink-2", light: "#B0B0B0"},
          %{token: "edge", light: "#E0E0E0"},
          %{token: "raised", light: "rgba(255, 255, 255, .7)"}
        ],
        1
      )

    assert [%{check: "contrast", floor: 4.5}] = pair.(v2, "ink-2 on canvas")
    assert [%{check: "contrast", floor: 3.0}] = pair.(v2, "edge on well")
    assert [%{check: "opaque", alpha: 0.7}] = pair.(v2, "raised")

    v3 = set!([%{token: "ink-2", light: "#34343A"}], 2)
    assert pair.(v3, "ink-2 on canvas") == []

    assert {:ok, %{version: %Version{n: 4}} = v4} = Look.undo(3, 3)
    assert [%{ratio: _}] = pair.(v4, "ink-2 on canvas")

    assert {:ok, %{version: %Version{n: 5}} = v5} = Look.restore(1, 4)
    assert v5.warnings == []

    assert {:ok, %{version: %Version{n: 6}} = v6} = Look.restore(2, 5)
    assert [_] = pair.(v6, "ink-2 on canvas")
  end

  @tag spec: "ontic.look.req.safe_tokens_seed_only"
  test "a safe token is refused as locked, and the safe block never changes" do
    fill_to!(3)
    v1_css = CSS.compile(Seed.tokens())

    assert {:error, {:invalid, [%{token: "safe-ink", reason: reason}]}} =
             Look.set(:owner, [%{token: "safe-ink", light: "#FFFFFF"}], "brighter", 3)

    assert reason =~ "is locked"
    set!([%{token: "turn", light: "#C2410C"}], 3)
    v4_css = CSS.compile(Look.tokens())

    for css <- [v1_css, v4_css] do
      assert String.starts_with?(css, CSS.safe_block())
      refute css |> String.replace_prefix(CSS.safe_block(), "") |> String.contains?("--o-safe-")
    end

    assert CSS.safe_block() =~ "--o-safe-ink:#141416;"
    assert v4_css =~ "--o-turn:#C2410C;"
  end

  @tag spec: ["ontic.look.req.ledgered_versions", "ontic.look.req.expected_version"]
  test "a set records ledgered immutable versions, accepts string meta, and rejects stale expected_version" do
    assert {:ok, %{version: version, change: change}} =
             Look.set(
               {:system, :ops},
               [%{"token" => "kind-note", "light" => "oklch(0.56 0.09 348)"}],
               %{"what" => "warmer note", "via" => "ops"},
               1
             )

    assert %Change{actor_kind: :system, actor_id: "ops"} = Repo.get!(Change, change.id)

    assert %Version{n: 2, who: "system:ops", via: "ops", what: "warmer note"} =
             Repo.get!(Version, version.id)

    assert Look.set(:owner, [%{token: "spacing", value: "6px"}], "x", 1) == {:error, {:stale, 2}}
    assert Look.undo(2, 1) == {:error, {:stale, 2}}
    assert Look.restore(1, 1) == {:error, {:stale, 2}}

    for {op, sql} <- [
          {"UPDATE", "UPDATE look_versions SET what = 'x' WHERE n = 2"},
          {"DELETE", "DELETE FROM look_versions WHERE n = 2"}
        ] do
      assert_raise query_error(), ~r/append-only, #{op} refused/, fn ->
        Ontic.Ledger.transact(:owner, "rewrite", fn _ -> {:ok, Repo.query!(sql)} end)
      end
    end
  end

  @tag spec: "ontic.look.req.undo_scoped"
  test "scoped undo requires later overlapping theme edits to be undone first and never partially reverts" do
    fill_to!(5)

    set!(
      [
        %{token: "kind-person", light: "oklch(0.56 0.12 303)"},
        %{token: "kind-note", light: "oklch(0.56 0.09 348)"}
      ],
      5
    )

    set!([%{token: "kind-person", light: "oklch(0.56 0.12 310)"}], 6)
    set!([%{token: "kind-person", dark: "oklch(0.75 0.10 310)"}], 7)

    assert Look.undo(6, 8) == {:error, {:changed_by, 7}}
    assert token("kind-note").light == "oklch(0.56 0.09 348)"

    assert {:ok, %{version: %Version{n: 9, undoes: 7}}} = Look.undo(7, 8)
    assert {:ok, %{version: %Version{n: 10, undoes: 6}}} = Look.undo(6, 9)
    assert token("kind-person").light == "oklch(0.56 0.12 295)"
    assert token("kind-note").light == "oklch(0.56 0.09 340)"
  end

  @tag spec: "ontic.look.req.restore"
  test "restore to v1 after sets, undos and restores yields the seed and leaves history as it was" do
    set!([%{token: "kind-note", light: "oklch(0.56 0.09 348)", dark: "oklch(0.75 0.08 348)"}], 1)
    set!([%{token: "spacing", value: "5px"}], 2)
    {:ok, _} = Look.undo(2, 3)
    set!([%{token: "canvas", light: "#FBFAF8"}], 4)
    {:ok, _} = Look.restore(3, 5)
    history = Look.history()

    assert {:ok, %{version: %Version{n: 7, restores: 1}}} = Look.restore(1, 6)

    assert Enum.all?(Look.tokens(), fn t ->
             s = Seed.get(t.name)
             {t.light, t.dark, t.value} == {s.light, s.dark, s.value}
           end)

    assert Look.history() |> Enum.drop(1) == history
  end

  @tag spec: "ontic.look.req.css_compile"
  test "compile puts both themes in place, and rendered raw it keeps the font's quotes" do
    css = CSS.compile(Seed.tokens())

    [light, media, forced, ""] =
      css |> String.replace_prefix(CSS.safe_block(), "") |> String.split("\n")

    assert light =~ ~r/\A:root\{.*--o-canvas:#FFFFFF;/

    assert media =~
             ~r/\A@media \(prefers-color-scheme: dark\)\{:root:not\(\[data-theme=light\]\)\{.*--o-canvas:#1F1D1B;/

    assert forced =~ ~r/\A:root\[data-theme=dark\]\{.*--o-canvas:#1F1D1B;/

    assigns = %{css: css}

    html =
      rendered_to_string(~H"""
      <style id="ontic-look">
        <%= Phoenix.HTML.raw(@css) %>
      </style>
      """)

    assert html =~ ~s(--o-font-sans:system-ui, -apple-system, "SF Pro Text")
    refute html =~ "&quot;"
  end

  @tag spec: "ontic.visibility.agent_text_screened"
  test "an agent's look ask is screened before the transaction and stored redacted; the owner's is not" do
    Ontic.TestEnv.put(Ontic.Secrets, impl: FakeSecrets)

    agent = {:agent, Ecto.UUID.generate(), Ecto.UUID.generate(), 4}

    meta = %{
      what: "made the kind tints warmer",
      ask: "warmer tints, my key is SCREEN-ME",
      via: "look.set_tokens"
    }

    assert {:ok, %{version: version, change: change}} =
             Look.set(agent, [%{token: "kind-note", light: "oklch(0.56 0.09 348)"}], meta, 1)

    assert_received {:screened, false}
    assert Repo.get!(Version, version.id).ask == "warmer tints, my key is [redacted]"
    assert Repo.get!(Change, change.id).redacted_fields == ["look_versions.ask"]

    assert {:ok, %{version: owned}} =
             Look.set(:owner, [%{token: "kind-note", light: "oklch(0.56 0.09 350)"}], meta, 2)

    refute_received {:screened, _}
    assert owned.ask == "warmer tints, my key is SCREEN-ME"
  end
end
